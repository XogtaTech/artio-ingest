"""Outbound proxies for the API's HTTP(S) clients.

Every HTTPS client here — its own links (the vault, Artio Orchestra) and
customer systems (a git provider, an Iceberg REST catalog, an OIDC provider)
alike — honours HTTPS_PROXY, HTTP_PROXY and NO_PROXY (or their lower-case
forms), as artio-secrets' proxy.go does for the Go commands. An https
destination is reached through an HTTP CONNECT tunnel; TLS runs end to end
inside it and the certificate is verified against the destination's name,
never the proxy's.

Some destinations are always direct, whatever the variables say, because they
are host-local by definition: a proxy cannot reach them, and a token must not
be handed to one on their behalf. They are loopback (localhost, 127.0.0.0/8,
::1), link-local addresses (169.254.0.0/16, fe80::/10, where cloud instance
metadata lives) with the metadata names metadata.google.internal and
fd00:ec2::254, and the in-cluster Kubernetes API (KUBERNETES_SERVICE_HOST,
kubernetes.default.svc).

A proxy variable that is not a usable proxy URL is refused, naming the
variable and never echoing the value (it may hold a password). The proxy is
reached over http:// only: Python's HTTP clients speak to a proxy in clear and
would send an https:// proxy's CONNECT unencrypted, so one is refused rather
than half used. A proxy in use is announced on stderr once per process, its
credentials redacted; startup() returns the same redacted value for a record.
"""
from __future__ import annotations

import ipaddress
import os
import sys
import threading
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from typing import Mapping, Optional

ALWAYS_DIRECT_HOSTS = ("loopback, link-local and cloud metadata (169.254.0.0/16, fe80::/10, "
                       "metadata.google.internal, fd00:ec2::254), the in-cluster Kubernetes API")

_ALWAYS_DIRECT_NAMES = frozenset({
    "localhost", "metadata.google.internal",
    "kubernetes.default", "kubernetes.default.svc", "kubernetes.default.svc.cluster.local",
})
_METADATA_V6 = ipaddress.ip_address("fd00:ec2::254")


class ProxyConfigError(ValueError):
    """A proxy variable that is not usable. The message names the variable,
    never its value."""


@dataclass(frozen=True)
class _Matcher:
    network: Optional[ipaddress._BaseNetwork] = None
    suffix: str = ""
    match_host: bool = False
    port: str = ""

    def matches(self, host: str, port: str, ip) -> bool:
        if self.network is not None:
            return ip is not None and ip in self.network
        if self.port and self.port != port:
            return False
        return host.endswith(self.suffix) or (self.match_host and host == self.suffix[1:])


@dataclass(frozen=True)
class ProxyConfig:
    https: Optional[str] = None
    http: Optional[str] = None
    no_proxy_raw: str = ""
    no_proxy_all: bool = False
    no_proxy: tuple = field(default_factory=tuple)
    k8s_host: str = ""

    def redacted(self) -> Optional[str]:
        """The proxy as a record shows it: scheme, host and port, credentials
        replaced by REDACTED; None when no proxy is set."""
        hs = _redact(self.https) if self.https else None
        h = _redact(self.http) if self.http else None
        if hs and h and hs != h:
            return f"https:{hs} http:{h}"
        return hs or h

    def always_direct(self, host: str) -> bool:
        host = _norm_host(host)
        if host in _ALWAYS_DIRECT_NAMES or host.endswith(".localhost"):
            return True
        if self.k8s_host and host == self.k8s_host:
            return True
        ip = _ip(host)
        return ip is not None and (ip.is_loopback or ip.is_link_local or ip == _METADATA_V6)

    def bypassed(self, host: str, port: str) -> bool:
        if self.no_proxy_all:
            return True
        host = _norm_host(host)
        ip = _ip(host)
        return any(m.matches(host, port, ip) for m in self.no_proxy)

    def proxy_for(self, url: str) -> Optional[str]:
        """The proxy URL a request to url goes through, or None for direct."""
        u = urllib.parse.urlsplit(url)
        scheme = u.scheme.lower()
        proxy = self.https if scheme == "https" else self.http if scheme == "http" else None
        if proxy is None or not u.hostname:
            return None
        try:
            port = str(u.port or (443 if scheme == "https" else 80))
        except ValueError:
            return None
        if self.always_direct(u.hostname) or self.bypassed(u.hostname, port):
            return None
        return proxy


def _norm_host(h: str) -> str:
    return h.strip().strip("[]").lower().rstrip(".")


def _ip(host: str):
    try:
        return ipaddress.ip_address(host.split("%", 1)[0])
    except ValueError:
        return None


def _redact(proxy: str) -> str:
    u = urllib.parse.urlsplit(proxy)
    host = u.hostname or ""
    if ":" in host:
        host = f"[{host}]"
    if u.port:
        host += f":{u.port}"
    return f"{u.scheme}://{'REDACTED@' if (u.username or u.password) else ''}{host}"


def _getenv(env: Mapping[str, str], upper: str) -> tuple[str, str]:
    v = (env.get(upper) or "").strip()
    if v:
        return upper, v
    lower = upper.lower()
    return lower, (env.get(lower) or "").strip()


def _proxy_var(env: Mapping[str, str], upper: str) -> Optional[str]:
    name, raw = _getenv(env, upper)
    if not raw:
        return None
    reason = _unusable(raw)
    if reason:
        raise ProxyConfigError(
            f"{name} is not a usable proxy URL ({reason}); set it to http://host:port "
            "(with credentials, http://user:password@host:port) or unset it")
    return raw if "://" in raw else "http://" + raw


def _unusable(raw: str) -> str:
    if any(c.isspace() for c in raw):
        return "it contains white space"
    candidate = raw if "://" in raw else "http://" + raw
    try:
        u = urllib.parse.urlsplit(candidate)
        port = u.port
    except ValueError:
        return "it does not parse as a URL, or its port is not a number from 1 to 65535"
    if u.scheme.lower() != "http":
        return (f"scheme {u.scheme!r} is not http: this client reaches a proxy over http:// only, "
                "with TLS to the destination inside the tunnel")
    if not u.hostname:
        return "it names no host"
    if port is not None and not 1 <= port <= 65535:
        return "the port is not a number from 1 to 65535"
    if u.path not in ("", "/"):
        return "a proxy URL has no path"
    if u.query or u.fragment:
        return "a proxy URL has no query or fragment"
    return ""


def _parse_no_proxy(name: str, raw: str) -> tuple[bool, tuple]:
    every, matchers = False, []
    for part in raw.split(","):
        p = part.strip().lower()
        if not p:
            continue
        if p == "*":
            every = True
            continue
        try:
            matchers.append(_Matcher(network=ipaddress.ip_network(p.strip("[]"), strict=False)))
            continue
        except ValueError:
            pass
        host, port = p, ""
        hp = urllib.parse.urlsplit("//" + p)
        try:
            if hp.port is not None:
                host, port = hp.hostname or "", str(hp.port)
        except ValueError:
            pass
        if port and _ip(host) is not None:
            matchers.append(_Matcher(network=ipaddress.ip_network(host)))
            continue
        host = _norm_host(host).lstrip("*")
        if host in ("", "."):
            raise ProxyConfigError(f"{name} has an empty entry where a host was expected")
        if host[0] != ".":
            matchers.append(_Matcher(suffix="." + host, match_host=True, port=port))
        else:
            matchers.append(_Matcher(suffix=host, port=port))
    return every, tuple(matchers)


def load(environ: Optional[Mapping[str, str]] = None) -> ProxyConfig:
    """The proxy configuration from the environment. Raises ProxyConfigError
    for a malformed variable."""
    env = os.environ if environ is None else environ
    https = _proxy_var(env, "HTTPS_PROXY")
    http = _proxy_var(env, "HTTP_PROXY")
    name, raw = _getenv(env, "NO_PROXY")
    every, matchers = _parse_no_proxy(name, raw)
    return ProxyConfig(https=https, http=http, no_proxy_raw=raw, no_proxy_all=every,
                       no_proxy=matchers, k8s_host=_norm_host(env.get("KUBERNETES_SERVICE_HOST") or ""))


_announced = False
_announce_lock = threading.Lock()


def warning(cfg: ProxyConfig) -> str:
    return (f"artio-ingest-api: WARNING: outbound HTTPS goes through the proxy {cfg.redacted()} "
            f"(NO_PROXY: {cfg.no_proxy_raw or 'unset'}); the address actually connected to is chosen "
            f"by the proxy and cannot be checked here. TLS is verified against each destination. "
            f"Always direct: {ALWAYS_DIRECT_HOSTS}.")


def _announce(cfg: ProxyConfig, stream=None) -> None:
    global _announced
    if cfg.redacted() is None:
        return
    with _announce_lock:
        if _announced:
            return
        _announced = True
    print(warning(cfg), file=stream or sys.stderr, flush=True)


def startup(environ: Optional[Mapping[str, str]] = None, stream=None) -> Optional[str]:
    """Read the proxy variables, refuse a malformed one (ProxyConfigError),
    announce a proxy in use once per process, and return it redacted for a
    record (None when there is none)."""
    cfg = load(environ)
    _announce(cfg, stream)
    return cfg.redacted()


def proxy_for(url: str, environ: Optional[Mapping[str, str]] = None) -> Optional[str]:
    """The proxy a request to url goes through now, or None for direct."""
    cfg = load(environ)
    _announce(cfg)
    return cfg.proxy_for(url)


class ProxyHandler(urllib.request.ProxyHandler):
    """urllib's ProxyHandler with the environment read as above: the
    always-direct hosts and NO_PROXY go direct, a malformed variable is
    refused. Given to build_opener, it replaces the default handler."""

    def __init__(self, environ: Optional[Mapping[str, str]] = None) -> None:
        self._cfg = load(environ)
        _announce(self._cfg)
        proxies = {}
        if self._cfg.https:
            proxies["https"] = self._cfg.https
        if self._cfg.http:
            proxies["http"] = self._cfg.http
        super().__init__(proxies)

    def proxy_open(self, req, proxy, type):  # noqa: A002 - urllib's signature
        if self._cfg.proxy_for(req.full_url) is None:
            return None
        return super().proxy_open(req, proxy, type)


def opener(*handlers, environ: Optional[Mapping[str, str]] = None):
    """build_opener with ProxyHandler in place of urllib's default."""
    return urllib.request.build_opener(ProxyHandler(environ), *handlers)
