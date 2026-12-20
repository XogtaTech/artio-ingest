"""Isolated authentication attack regressions; only synthetic credentials."""

import asyncio
from datetime import datetime, timedelta, timezone
import socket
import ssl
import threading
from types import SimpleNamespace

import ldap3
import pytest
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import NameOID
from fastapi import HTTPException
from pyasn1.codec.ber.decoder import decode
from pyasn1.codec.ber.encoder import encode
from ldap3.protocol.rfc4511 import LDAPMessage

from artio_ingest_api import auth as A


@pytest.fixture
def ldap_config(monkeypatch):
    monkeypatch.setenv("ARTIO_LDAP_URL", "ldaps://localhost")
    monkeypatch.setenv("ARTIO_LDAP_BIND_DN_TEMPLATE", "uid={username},dc=example")
    monkeypatch.delenv("ARTIO_LDAP_CA_CERTS", raising=False)


@pytest.mark.parametrize("trust,hostname,expected", [
    (False, "localhost", False),
    (True, "localhost", True),
    (True, "wrong-host.example", False),
])
def test_real_ldap_tls_boundary(tmp_path, monkeypatch, ldap_config, trust, hostname, expected):
    """A rogue TLS directory must not see the bind; a trusted one must work."""
    # nosemgrep: python.cryptography.security.insufficient-rsa-key-size.insufficient-rsa-key-size -- test-only: throwaway key for the self-signed LDAP server certificate in test_real_ldap_tls_boundary
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, hostname)])
    now = datetime.now(timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
            .public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - timedelta(minutes=1))
            .not_valid_after(now + timedelta(days=1))
            .add_extension(x509.SubjectAlternativeName([x509.DNSName(hostname)]), critical=False)
            .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
            .sign(key, hashes.SHA256()))
    cert_path, key_path = tmp_path / "cert.pem", tmp_path / "key.pem"
    cert_path.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    key_path.write_bytes(key.private_bytes(serialization.Encoding.PEM,
                        serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert_path, key_path)
    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    listener.settimeout(3)
    monkeypatch.setenv("ARTIO_LDAP_URL", f"ldaps://localhost:{listener.getsockname()[1]}")
    if trust:
        monkeypatch.setenv("ARTIO_LDAP_CA_CERTS", str(cert_path))
    received = []

    def directory():
        try:
            raw, _ = listener.accept()
            with raw:
                raw.settimeout(3)
                with context.wrap_socket(raw, server_side=True) as channel:
                    data = channel.recv(65536)
                    if not data:
                        return
                    received.append(data)
                    request, _ = decode(data, asn1Spec=LDAPMessage())
                    response = LDAPMessage()
                    response["messageID"] = request["messageID"]
                    result = response["protocolOp"]["bindResponse"]
                    result["resultCode"] = 0
                    result["matchedDN"] = ""
                    result["diagnosticMessage"] = ""
                    channel.sendall(encode(response))
        except (ssl.SSLError, OSError):
            pass  # a rejected handshake is the expected attack outcome
        finally:
            listener.close()

    worker = threading.Thread(target=directory, daemon=True)
    worker.start()
    try:
        assert A._check_ldap("alice", "synthetic-ldap-password")[0] is expected
    finally:
        worker.join(timeout=4)
    assert not worker.is_alive()
    assert bool(received) is expected


def test_starttls_failure_never_binds(monkeypatch, ldap_config):
    monkeypatch.setenv("ARTIO_LDAP_URL", "ldap://directory.example")
    calls = []

    class Directory:
        def __init__(self, *args, **kwargs):
            pass
        def start_tls(self):
            calls.append("tls")
            return False
        def bind(self):
            calls.append("bind")
            return True
        def unbind(self):
            calls.append("unbind")

    monkeypatch.setattr(ldap3, "Connection", Directory)
    assert A._check_ldap("alice", "synthetic-password")[0] is False
    assert "tls" in calls and "bind" not in calls


def test_ldap_escapes_identity_and_disables_referrals(monkeypatch, ldap_config):
    seen = {}

    class Directory:
        def __init__(self, server, **kwargs):
            seen.update(kwargs)
            assert server.tls.validate == ssl.CERT_REQUIRED
        def bind(self):
            return True
        def unbind(self):
            seen["closed"] = True

    monkeypatch.setattr(ldap3, "Connection", Directory)
    assert A._check_ldap("alice,ou=admins", "synthetic-password")[0] is True
    assert seen["user"] == r"uid=alice\,ou\=admins,dc=example"
    assert seen["auto_referrals"] is False
    assert seen["closed"] is True


@pytest.mark.parametrize("username,password", [("alice", ""), ("", "pw")])
def test_empty_credentials_never_contact_directory(monkeypatch, ldap_config, username, password):
    def forbidden(*args, **kwargs):
        pytest.fail("empty credentials reached LDAP")
    monkeypatch.setattr(ldap3, "Connection", forbidden)
    assert A._check_ldap(username, password)[0] is False


def test_oidc_provider_error_does_not_disclose_tokens():
    async def exchange(request):
        raise RuntimeError("access_token=synthetic-token client_secret=synthetic-secret")
    provider = object.__new__(A.OIDC)
    provider._oauth = SimpleNamespace(artio=SimpleNamespace(authorize_access_token=exchange))
    with pytest.raises(HTTPException) as caught:
        asyncio.run(provider.authenticate(None))
    assert caught.value.status_code == 401
    assert "synthetic" not in caught.value.detail


def test_the_gate_actually_refuses_an_unauthenticated_request(monkeypatch):
    """Authentication that is installed but not reached is not authentication.

    The LDAP tests above check the bind in detail — the TLS boundary, the
    escaping, the empty-password case. None of them asks the question an
    attacker asks first, which is whether an unauthenticated GET to a route that
    returns data comes back with data.

    That question mattered here. auth.py carried two definitions of install(),
    the first of which had no body beyond reading the mode. Python keeps the
    last, so the real middleware won and the gate worked — but a reorder, or a
    merge that resolved the other way, would have made authentication a silent
    no-op with nothing failing to say so. The stub is gone; this is what keeps
    it gone.
    """
    import importlib
    import os

    monkeypatch.setenv("ARTIO_AUTH", "basic")
    monkeypatch.setenv("ARTIO_SESSION_KEY", "k" * 48)
    from fastapi.testclient import TestClient

    from artio_ingest_api import app as app_module
    importlib.reload(app_module)
    client = TestClient(app_module.app)

    # A route that reads the filesystem or a source must not answer.
    for path in ("/v1/connections", "/v1/catalogs"):
        response = client.get(path)
        assert response.status_code == 401, (
            f"{path} answered {response.status_code} without credentials")

    # Health stays open, or a load balancer cannot see the service.
    assert client.get("/v1/health").status_code == 200


def test_no_auth_symbol_is_defined_twice():
    """A shadowed definition in this module fails open and says nothing.

    Checked mechanically rather than by eye: the failure mode is that the wrong
    one wins, and by then the module imports cleanly and every other test
    passes.
    """
    import ast
    import pathlib

    src = pathlib.Path(__file__).resolve().parents[1] / "src" / "artio_ingest_api" / "auth.py"
    tree = ast.parse(src.read_text())
    names = [n.name for n in tree.body
             if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef))]
    duplicates = {n for n in names if names.count(n) > 1}
    assert not duplicates, f"defined more than once in auth.py: {sorted(duplicates)}"
