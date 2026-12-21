"""Artio's links to its own services are https.

A Vault, Custody, Keyring or Orchestra is reached over https, certificate and
host name verified. Plain http is refused, with one exception for development
on one host: http to a loopback address (127.0.0.0/8, ::1, localhost) when
ARTIO_ALLOW_LOOPBACK_HTTP=1 is set, warned every time it is used. The Go
components apply the same rule (endpoint.go in artio-secrets, artio-ship,
artio-run, artio-extract and artio-tokstage). Every call here that carries a
credential refuses redirects outright (secretref.opener); the Go clients
follow one only to the same scheme, host and port.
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


def check_artio_endpoint(name: str, url: str) -> None:
    """Raise ValueError unless url is https, or declared loopback http."""
    try:
        u = urllib.parse.urlsplit((url or "").strip())
        host = u.hostname or ""
    except ValueError:
        host, u = "", None
    if u is None or not host:
        raise ValueError(f"{name} is not a URL; give https://host[:port]")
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
