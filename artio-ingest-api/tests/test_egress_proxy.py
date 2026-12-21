"""Outbound proxies (egressproxy): HTTPS_PROXY/NO_PROXY honoured by every HTTP
client in the API, host-local destinations always direct, TLS verified
against the destination through the tunnel, a malformed variable refused
naming the variable only, and one redacted warning per process."""
from __future__ import annotations

import asyncio
import datetime
import http.server
import io
import os
import socket
import ssl
import subprocess
import sys
import threading
import urllib.error
from pathlib import Path

import pytest
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID

from artio_ingest_api import auth, egressproxy, secretref

SRC = Path(__file__).resolve().parent.parent / "src"


@pytest.fixture(autouse=True)
def _clean_env(monkeypatch):
    for v in ("HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy",
              "KUBERNETES_SERVICE_HOST"):
        monkeypatch.delenv(v, raising=False)
    monkeypatch.setattr(egressproxy, "_announced", False)


# ── the rules ────────────────────────────────────────────────────────────────

@pytest.mark.parametrize("value", [
    "ftp://proxy.example:3128",
    "https://proxy.example:3128",        # Python clients speak to a proxy in clear
    "socks5://proxy.example:1080",
    "http://user:s3cret@proxy.example:notaport",
    "http://proxy.example:99999",
    "http://proxy.example:3128/path",
    "http://proxy.example:3128/?q=1",
    "http://:3128",
    "http://proxy .example:3128",
])
def test_a_malformed_proxy_is_refused_naming_the_variable_only(value):
    with pytest.raises(egressproxy.ProxyConfigError) as e:
        egressproxy.load({"HTTPS_PROXY": value})
    assert "HTTPS_PROXY" in str(e.value)
    assert "s3cret" not in str(e.value) and value not in str(e.value)


def test_a_malformed_no_proxy_is_refused():
    with pytest.raises(egressproxy.ProxyConfigError, match="no_proxy"):
        egressproxy.load({"HTTPS_PROXY": "http://p:3128", "no_proxy": "corp.example,."})


def test_lower_case_and_bare_host_port_are_read():
    assert egressproxy.load({"https_proxy": "proxy.example:3128"}).https == "http://proxy.example:3128"


@pytest.mark.parametrize("url", [
    "https://localhost:8200/v1/x", "https://127.0.0.1/", "https://127.9.9.9/", "https://[::1]:443/",
    "https://vault.localhost/", "http://169.254.169.254/latest/meta-data/",
    "http://metadata.google.internal/computeMetadata/v1/", "http://[fd00:ec2::254]/",
    "https://[fe80::1]/", "https://kubernetes.default.svc/api", "https://10.96.0.1:443/api",
])
def test_host_local_destinations_are_always_direct(url):
    env = {"HTTPS_PROXY": "http://proxy.example:3128", "HTTP_PROXY": "http://proxy.example:3128",
           "KUBERNETES_SERVICE_HOST": "10.96.0.1"}
    assert egressproxy.proxy_for(url, env) is None


def test_no_proxy_is_honoured_like_the_go_helper():
    env = {"HTTPS_PROXY": "http://proxy.example:3128",
           "NO_PROXY": "corp.example,.only-sub.example,10.0.0.0/8,192.0.2.7,api.example:8443"}
    direct = ["https://corp.example/", "https://git.corp.example/", "https://a.only-sub.example/",
              "https://10.1.2.3/", "https://192.0.2.7/", "https://api.example:8443/"]
    proxied = ["https://only-sub.example/", "https://notcorp.example/", "https://api.example/",
               "https://192.0.2.8/", "https://github.example/"]
    for u in direct:
        assert egressproxy.proxy_for(u, env) is None, u
    for u in proxied:
        assert egressproxy.proxy_for(u, env) == "http://proxy.example:3128", u
    assert egressproxy.proxy_for("https://anything.example/", {**env, "NO_PROXY": "*"}) is None
    # HTTPS_PROXY is for https; plain http needs HTTP_PROXY.
    assert egressproxy.proxy_for("http://github.example/", env) is None


def test_the_proxy_is_warned_once_redacted_and_recorded():
    env = {"HTTPS_PROXY": "http://user:s3cret@proxy.example:3128", "NO_PROXY": "corp.example"}
    out = io.StringIO()
    assert egressproxy.startup(env, out) == "http://REDACTED@proxy.example:3128"
    assert egressproxy.startup(env, out) == "http://REDACTED@proxy.example:3128"
    text = out.getvalue()
    assert text.count("WARNING") == 1 and "s3cret" not in text and "user" not in text
    assert "proxy.example:3128" in text and "corp.example" in text and "chosen by the proxy" in text
    assert egressproxy.startup({}, out) is None


# ── through a real tunnel ────────────────────────────────────────────────────

def _cert(tmp: Path, name: str):
    """A CA and a server certificate for name, as files; returns (ca, cert, key)."""
    now = datetime.datetime.now(datetime.timezone.utc)
    ca_key = ec.generate_private_key(ec.SECP384R1())
    ca_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "test CA")])
    ca = (x509.CertificateBuilder().subject_name(ca_name).issuer_name(ca_name)
          .public_key(ca_key.public_key()).serial_number(x509.random_serial_number())
          .not_valid_before(now - datetime.timedelta(minutes=5)).not_valid_after(now + datetime.timedelta(days=1))
          .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
          .add_extension(x509.KeyUsage(digital_signature=True, key_cert_sign=True, crl_sign=True,
                                       content_commitment=False, key_encipherment=False, data_encipherment=False,
                                       key_agreement=False, encipher_only=False, decipher_only=False), critical=True)
          .add_extension(x509.SubjectKeyIdentifier.from_public_key(ca_key.public_key()), critical=False)
          .sign(ca_key, hashes.SHA256()))
    key = ec.generate_private_key(ec.SECP384R1())
    cert = (x509.CertificateBuilder().subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, name)]))
            .issuer_name(ca_name).public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - datetime.timedelta(minutes=5)).not_valid_after(now + datetime.timedelta(days=1))
            .add_extension(x509.SubjectAlternativeName([x509.DNSName(name)]), critical=False)
            .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(ca_key.public_key()), critical=False)
            .sign(ca_key, hashes.SHA256()))
    paths = tmp / "ca.pem", tmp / "cert.pem", tmp / "key.pem"
    paths[0].write_bytes(ca.public_bytes(serialization.Encoding.PEM))
    paths[1].write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    paths[2].write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                           serialization.NoEncryption()))
    return paths


class _Hello(http.server.BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802
        body = b'{"ok": true}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


def _serve(server):
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


@pytest.fixture
def tls_origin(tmp_path):
    """An HTTPS origin on loopback whose certificate names dest.test."""
    ca, cert, key = _cert(tmp_path, "dest.test")
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Hello)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    _serve(srv)
    yield srv.server_address[1], ca
    srv.shutdown()


@pytest.fixture
def proxy(tls_origin):
    """A CONNECT proxy on loopback that tunnels every destination to the
    origin, and answers a plain-HTTP absolute-form request itself; records
    each request line and Proxy-Authorization."""
    origin_port = tls_origin[0]
    seen = []

    def handle(conn):
        with conn:
            data = b""
            while b"\r\n\r\n" not in data:
                chunk = conn.recv(4096)
                if not chunk:
                    return
                data += chunk
            head = data.split(b"\r\n\r\n", 1)[0].decode()
            seen.append(head)
            if not head.startswith("CONNECT "):
                conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\nvia proxy\r\n")
                return
            up = socket.create_connection(("127.0.0.1", origin_port))
            conn.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")

            def pipe(a, b):
                try:
                    while (chunk := a.recv(65536)):
                        b.sendall(chunk)
                except OSError:
                    pass
                finally:
                    for s in (a, b):
                        try:
                            s.shutdown(socket.SHUT_RDWR)
                        except OSError:
                            pass

            t = threading.Thread(target=pipe, args=(up, conn), daemon=True)
            t.start()
            pipe(conn, up)
            t.join(5)
            up.close()

    lsock = socket.socket()
    lsock.bind(("127.0.0.1", 0))
    lsock.listen(16)

    def accept():
        while True:
            try:
                c, _ = lsock.accept()
            except OSError:
                return
            threading.Thread(target=handle, args=(c,), daemon=True).start()

    threading.Thread(target=accept, daemon=True).start()
    yield lsock.getsockname()[1], seen
    lsock.close()


def test_a_credential_carrying_call_goes_through_the_proxy_with_tls_to_the_destination(monkeypatch, proxy, tls_origin):
    port, seen = proxy
    _, ca = tls_origin
    monkeypatch.setenv("HTTPS_PROXY", f"http://user:pw@127.0.0.1:{port}")
    ctx = ssl.create_default_context(cafile=str(ca))
    with secretref.opener(context=ctx).open("https://dest.test/v1/x", timeout=10) as r:
        assert r.status == 200 and r.read() == b'{"ok": true}'
    assert seen and seen[0].startswith("CONNECT dest.test:443 ")
    assert "Proxy-Authorization: Basic " in seen[0]


def test_the_certificate_is_checked_against_the_destination_not_the_proxy(monkeypatch, proxy, tls_origin):
    port, seen = proxy
    _, ca = tls_origin
    monkeypatch.setenv("HTTPS_PROXY", f"http://127.0.0.1:{port}")
    ctx = ssl.create_default_context(cafile=str(ca))
    # The origin's certificate names dest.test; asked for another.test, the
    # tunnel reaches the same origin and the handshake must fail.
    with pytest.raises(urllib.error.URLError) as e:
        secretref.opener(context=ctx).open("https://another.test/v1/x", timeout=10)
    assert isinstance(e.value.reason, ssl.SSLCertVerificationError)
    assert seen and seen[0].startswith("CONNECT another.test:443 ")


def test_loopback_is_direct_even_with_a_proxy_set(monkeypatch):
    srv = _serve(http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Hello))
    try:
        dead = socket.socket()
        dead.bind(("127.0.0.1", 0))
        dead_port = dead.getsockname()[1]
        dead.close()  # nothing listens: a proxied request would fail
        monkeypatch.setenv("HTTP_PROXY", f"http://127.0.0.1:{dead_port}")
        monkeypatch.setenv("HTTPS_PROXY", f"http://127.0.0.1:{dead_port}")
        with secretref.opener().open(f"http://127.0.0.1:{srv.server_address[1]}/", timeout=10) as r:
            assert r.status == 200
    finally:
        srv.shutdown()


def test_the_oidc_client_transport_follows_the_same_rules(monkeypatch, proxy):
    port, seen = proxy
    srv = _serve(http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Hello))
    monkeypatch.setenv("HTTP_PROXY", f"http://127.0.0.1:{port}")
    import httpx

    async def go():
        async with httpx.AsyncClient(transport=auth._egress_transport(), trust_env=False) as c:
            a = await c.get("http://idp.test/.well-known/openid-configuration")
            b = await c.get(f"http://localhost:{srv.server_address[1]}/")
        return a, b

    try:
        a, b = asyncio.run(go())
    finally:
        srv.shutdown()
    assert a.text.strip() == "via proxy" and seen[-1].startswith("GET http://idp.test/.well-known/")
    assert b.json() == {"ok": True}  # localhost: direct, never the proxy
    assert len(seen) == 1


def test_the_api_refuses_to_start_with_a_malformed_proxy():
    env = {k: v for k, v in os.environ.items() if "proxy" not in k.lower()}
    env.update(PYTHONPATH=str(SRC), HTTPS_PROXY="http://user:s3cret@proxy.example:bad")
    r = subprocess.run([sys.executable, "-c", "import artio_ingest_api.app"], env=env,
                       capture_output=True, text=True, timeout=120)
    assert r.returncode != 0
    assert "HTTPS_PROXY is not a usable proxy URL" in r.stderr and "s3cret" not in r.stderr


def test_health_reports_the_proxy():
    from fastapi.testclient import TestClient

    from artio_ingest_api import app as appmod
    assert TestClient(appmod.app).get("/v1/health").json()["proxy"] == appmod.EGRESS_PROXY
