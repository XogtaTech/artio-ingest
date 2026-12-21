"""Artio's links to its own services are https.

A Vault, Custody, Keyring or Orchestra is reached over https, certificate and
host name verified. Plain http is refused, with one exception for development
on one host: http to a loopback address (127.0.0.0/8, ::1, localhost) when
ARTIO_ALLOW_LOOPBACK_HTTP=1 is set, warned every time it is used. The Go
components apply the same rule (endpoint.go in artio-secrets, artio-ship,
artio-run, artio-extract and artio-tokstage). Every call here that carries a
credential refuses redirects outright (secretref.opener); the Go clients
follow one only to the same scheme, host and port.

The address itself is held to scheme://host[:port][/path]: user info is
refused (a credential is never put in a URL, and user info can hide the
host), so are a query and a fragment, and so is a host no Artio service lives
at -- a link-local or cloud-metadata address, or a number a resolver may read
as one (2852039166 is 169.254.169.254). No error echoes the URL's user info
or query.
"""
from __future__ import annotations

import ipaddress
import logging
import os
import urllib.parse

ALLOW_LOOPBACK_HTTP_ENV = "ARTIO_ALLOW_LOOPBACK_HTTP"

_log = logging.getLogger("artio_ingest_api.endpoints")


def _allow_loopback_http() -> bool:
    return os.environ.get(ALLOW_LOOPBACK_HTTP_ENV, "").strip().lower() in ("1", "true")


def _is_loopback(host: str) -> bool:
    if host.lower() == "localhost":
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


_METADATA_IPS = (ipaddress.ip_address("fd00:ec2::254"), ipaddress.ip_address("fd00:ec2::23"))


def _not_an_artio_host(host: str) -> str:
    """Why host cannot be an Artio service, or "" when it can."""
    h = host.lower().rstrip(".")
    if h in ("metadata.google.internal", "metadata"):
        return "a cloud metadata service"
    try:
        ip = ipaddress.ip_address(h.split("%", 1)[0])
    except ValueError:
        ip = None
    if ip is not None:
        if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
            ip = ip.ipv4_mapped
        if ip.is_link_local:
            return "a link-local address (where cloud instance metadata lives)"
        if ip in _METADATA_IPS:
            return "a cloud metadata address"
        return ""
    # Not an address Python parses, but one inet_aton would: a last label that
    # is all digits, or 0x-prefixed (2852039166, 0xa9fea9fe, 0251.0376.0251.0376).
    last = h.rsplit(".", 1)[-1]
    if last.startswith("0x") or (last and last.isdigit()):
        return "a number some resolvers read as an IP address"
    return ""


def check_artio_endpoint(name: str, url: str) -> None:
    """Raise ValueError unless url is https, or declared loopback http."""
    raw = (url or "").strip()
    try:
        u = urllib.parse.urlsplit(raw)
        host = u.hostname or ""
    except ValueError:
        host, u = "", None
    if u is None or not host or not u.netloc:
        raise ValueError(f"{name} is not a URL; give https://host[:port]")
    if "@" in u.netloc:
        raise ValueError(
            f"{name} carries user info in the URL; a credential is never put in a URL, "
            "and user info can hide the real host; give https://host[:port]")
    if u.query or "?" in raw:
        raise ValueError(f"{name} has a query; an Artio endpoint is https://host[:port][/path]")
    if u.fragment or "#" in raw:
        raise ValueError(f"{name} has a fragment; an Artio endpoint is https://host[:port][/path]")
    why = _not_an_artio_host(host)
    if why:
        raise ValueError(f"{name} points at {host}, {why}: no Artio service lives there")
    scheme = u.scheme.lower()
    if scheme == "https":
        return
    if scheme == "http":
        if not _is_loopback(host):
            raise ValueError(
                f"{name} is http:// to {host}: Artio's services are reached over https only, "
                "certificate and host name verified; use https")
        if not _allow_loopback_http():
            raise ValueError(
                f"{name} is http:// to the loopback address {host}: plain http is refused unless "
                f"{ALLOW_LOOPBACK_HTTP_ENV}=1 is set, for development on one host; use https")
        _log.warning("%s is plain http to %s (%s=1): traffic to it is unencrypted. "
                     "Development on one host only.", name, u.netloc, ALLOW_LOOPBACK_HTTP_ENV)
        return
    raise ValueError(f"{name} has scheme {u.scheme!r}; use https")
