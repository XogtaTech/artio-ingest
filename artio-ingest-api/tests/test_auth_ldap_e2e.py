"""End-to-end auth against a real LDAP directory.

The unit tests in test_auth.py prove the gating logic against a fake bind.
This one proves the real thing: a running slapd, a real network bind, a real
wrong-password rejection, and a session that outlives the credentials.

Gated on LDAP_TEST_URL so the default suite stays hermetic. Use a directory
with a certificate matching its hostname and trusted by the system or by
ARTIO_LDAP_CA_CERTS. ldap:// requires StartTLS; plaintext fallback is refused.
After provisioning the test identity in that directory:

        LDAP_TEST_URL=ldaps://localhost:6360 \
        ARTIO_LDAP_CA_CERTS=/path/to/test-ca.pem \
    LDAP_TEST_BIND=uid=alice,ou=people,dc=artio,dc=test \\
    LDAP_TEST_PASSWORD=wonderland PYTHONPATH=src pytest tests/test_auth_ldap_e2e.py -v
"""

from __future__ import annotations

import base64
import os

import pytest
from fastapi import FastAPI, Request
from fastapi.testclient import TestClient

from artio_ingest_api import auth as A

URL = os.environ.get("LDAP_TEST_URL", "")
BIND = os.environ.get("LDAP_TEST_BIND", "uid=alice,ou=people,dc=artio,dc=test")
PASSWORD = os.environ.get("LDAP_TEST_PASSWORD", "wonderland")

pytestmark = pytest.mark.skipif(not URL, reason="LDAP_TEST_URL not set")


@pytest.fixture
def app(monkeypatch):
    monkeypatch.setenv("ARTIO_AUTH", "basic")
    monkeypatch.setenv("ARTIO_SESSION_KEY", "k" * 32)
    monkeypatch.setenv("ARTIO_LDAP_URL", URL)
    # The direct-bind template is the whole design: no service account.
    template = BIND.replace("uid=alice,", "uid={username},")
    monkeypatch.setenv("ARTIO_LDAP_BIND_DN_TEMPLATE", template)
    a = FastAPI()
    A.install(a)

    @a.get("/v1/drafts")
    def drafts(request: Request):
        return {"user": getattr(request.state, "user", None)}

    return a


def _basic(user: str, pw: str) -> dict:
    return {"Authorization": "Basic " + base64.b64encode(
        f"{user}:{pw}".encode()).decode()}


def test_real_bind_accepts_right_password(app):
    c = TestClient(app)
    r = c.get("/v1/drafts", headers=_basic("alice", PASSWORD))
    assert r.status_code == 200, r.text
    assert r.json()["user"] == "alice"


def test_real_bind_rejects_wrong_password(app):
    c = TestClient(app)
    r = c.get("/v1/drafts", headers=_basic("alice", "not-the-password"))
    assert r.status_code == 401
    assert r.json()["detail"] == "bad credentials"


def test_real_bind_rejects_unknown_user(app):
    c = TestClient(app)
    r = c.get("/v1/drafts", headers=_basic("nobody", PASSWORD))
    assert r.status_code == 401


def test_session_survives_after_credentials_gone(app):
    """The point of the signed cookie: the directory was consulted once."""
    c = TestClient(app)
    r = c.get("/v1/drafts", headers=_basic("alice", PASSWORD))
    assert r.status_code == 200
    # No Authorization header at all now — only the cookie from the first call.
    assert "Authorization" not in c.headers
    r2 = c.get("/v1/drafts")
    assert r2.status_code == 200
    assert r2.json()["user"] == "alice"
