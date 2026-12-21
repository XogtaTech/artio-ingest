"""Artio's own services are reached over https.

Plain http is refused to a remote host always, and to a loopback address
unless ARTIO_ALLOW_LOOPBACK_HTTP=1 asks for it (development on one host).
"""
import pytest

from artio_ingest_api import orchestra, secretref
from artio_ingest_api.endpoints import check_artio_endpoint


@pytest.mark.parametrize("url, allow, refused", [
    ("https://vault.internal:8200", "", None),
    ("https://127.0.0.1:8200", "", None),
    ("http://vault.internal:8200", "1", "https only"),
    ("http://10.0.0.5:8200", "1", "https only"),
    ("http://127.0.0.1.attacker.example:8200", "1", "https only"),
    ("http://127.0.0.1:8200", "", "ARTIO_ALLOW_LOOPBACK_HTTP=1"),
    ("http://localhost:8200", "", "ARTIO_ALLOW_LOOPBACK_HTTP=1"),
    ("http://127.0.0.1:8200", "1", None),
    ("http://[::1]:8200", "true", None),
    ("http://localhost:8200", "1", None),
    ("ftp://vault.internal", "1", "scheme 'ftp'"),
    ("vault.internal:8200", "1", "not a URL"),
    ("", "1", "not a URL"),
])
def test_the_rule(monkeypatch, url, allow, refused):
    monkeypatch.setenv("ARTIO_ALLOW_LOOPBACK_HTTP", allow)
    if refused is None:
        check_artio_endpoint("VAULT_ADDR", url)
    else:
        with pytest.raises(ValueError) as exc:
            check_artio_endpoint("VAULT_ADDR", url)
        assert refused in str(exc.value)


# The same strict cases as the Go copies' endpoint_strict_test.go (pentest
# B-08: some copies accepted user info, a query or a metadata address).
@pytest.mark.parametrize("url, why", [
    ("https://user:pass@vault.internal:8200", "user info"),
    ("https://vault.internal@evil.example", "user info"),
    ("http://user@127.0.0.1:8200", "user info"),
    ("https://vault.internal:8200/?token=x", "query"),
    ("https://vault.internal:8200/v1?", "query"),
    ("https://vault.internal:8200/#x", "fragment"),
    ("https://169.254.169.254/latest", "link-local"),
    ("https://[fe80::1]:8200", "link-local"),
    ("https://[::ffff:169.254.169.254]", "link-local"),
    ("https://[fd00:ec2::254]", "metadata"),
    ("https://[fd00:ec2::23]", "metadata"),
    ("https://metadata.google.internal/computeMetadata", "metadata"),
    ("https://METADATA.GOOGLE.INTERNAL.", "metadata"),
    ("https://2852039166", "number"),
    ("https://0xa9fea9fe", "number"),
    ("https://0251.0376.0251.0376", "number"),
    ("https:vault.internal", "not a URL"),
])
def test_the_address_is_strict(monkeypatch, url, why):
    monkeypatch.setenv("ARTIO_ALLOW_LOOPBACK_HTTP", "1")
    with pytest.raises(ValueError) as exc:
        check_artio_endpoint("VAULT_ADDR", url)
    assert why in str(exc.value)
    assert "pass" not in str(exc.value) and "token=x" not in str(exc.value)


@pytest.mark.parametrize("url", [
    "https://vault.internal:8200",
    "https://vault.internal:8200/",
    "https://custody.example.com/api",
    "https://10.0.0.5:8443",
    "https://[2001:db8::1]:8200",
    "http://127.0.0.1:8200",
    "http://localhost:8200",
])
def test_ordinary_addresses_still_pass(monkeypatch, url):
    monkeypatch.setenv("ARTIO_ALLOW_LOOPBACK_HTTP", "1")
    check_artio_endpoint("VAULT_ADDR", url)


def test_vault_addr_over_remote_http_is_refused_before_any_request(monkeypatch):
    monkeypatch.setenv("ARTIO_ALLOW_LOOPBACK_HTTP", "1")
    monkeypatch.setenv("VAULT_ADDR", "http://vault.internal:8200")
    monkeypatch.setattr(secretref, "_vault_token", lambda *a, **k: pytest.fail("a request was made"))
    with pytest.raises(ValueError, match="https only"):
        secretref._vault(secretref.Ref(scheme="vault", path="secret/x", key="k", raw="vault:secret/x#k"))


def test_orchestra_over_remote_http_is_refused_before_any_request(monkeypatch):
    monkeypatch.setenv("ARTIO_ALLOW_LOOPBACK_HTTP", "1")
    monkeypatch.setattr(orchestra, "opener", lambda *a, **k: pytest.fail("a request was made"))
    cfg = {"url": "http://orchestra.internal:8080", "project": "p"}
    with pytest.raises(orchestra.OrchestraError, match="ARTIO_ORCHESTRA_URL is http:// to orchestra.internal"):
        orchestra._call(cfg, "GET", "/jobs")


def test_the_custody_readiness_probe_keeps_the_rule(monkeypatch):
    from artio_ingest_api import app as app_module
    monkeypatch.setenv("ARTIO_ALLOW_LOOPBACK_HTTP", "1")
    monkeypatch.setenv("ARTIO_VAULT_URI", "http://custody.internal:8443")
    with pytest.raises(ValueError, match="https only"):
        app_module._vault_answers()
