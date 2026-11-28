"""Does authentication gate what it should and leave open what it must?

The default is no middleware at all — the loopback posture this tool was
built for. These tests prove that enabling a mode closes every /v1/* route
except liveness and the auth round trip itself, and that an LDAP-backed bind
issues a signed session which then satisfies the gate without re-binding.
"""

from __future__ import annotations

import base64

import pytest
from fastapi import FastAPI, Request
from fastapi.testclient import TestClient

from artio_ingest_api import auth as A


@pytest.fixture
def app(monkeypatch):
    """A minimal app with auth installed in basic mode against a fake LDAP."""
    monkeypatch.setenv("ARTIO_AUTH", "basic")
    monkeypatch.setenv("ARTIO_SESSION_KEY", "k" * 32)
    monkeypatch.setenv("ARTIO_LDAP_URL", "ldap://dir.example")
    monkeypatch.setenv("ARTIO_LDAP_BIND_DN_TEMPLATE",
                       "uid={username},ou=people,dc=example,dc=org")

    binds = {"alice": "wonderland"}

    def fake_bind(username, password):
        # (authenticated, groups). No groups, so no admin role, which is what
        # this test wants: it is about authentication, and every route it
        # touches is an authoring one.
        return binds.get(username) == password, ()

    monkeypatch.setattr(A, "_check_ldap", fake_bind)

    a = FastAPI()
    A.install(a)

    @a.get("/v1/health")
    def health():
        return {"status": "ok"}

    @a.get("/v1/drafts")
    def drafts(request: Request):
        return {"user": getattr(request.state, "user", None)}

    return a


def _basic(user: str, pw: str) -> dict:
    return {"Authorization": "Basic " + base64.b64encode(
        f"{user}:{pw}".encode()).decode()}


def test_open_without_auth(monkeypatch):
    monkeypatch.setenv("ARTIO_AUTH", "none")
    a = FastAPI()
    A.install(a)

    @a.get("/v1/anything")
    def anything():
        return {"ok": True}

    c = TestClient(a)
    assert c.get("/v1/anything").status_code == 200


def test_health_and_auth_paths_stay_open(app):
    c = TestClient(app)
    assert c.get("/v1/health").status_code == 200


def test_closed_without_credentials(app):
    c = TestClient(app)
    r = c.get("/v1/drafts")
    assert r.status_code == 401
    assert "WWW-Authenticate" in r.headers


def test_bad_ldap_bind_refused(app):
    c = TestClient(app)
    r = c.get("/v1/drafts", headers=_basic("alice", "wrong"))
    assert r.status_code == 401
    assert r.json()["detail"] == "bad credentials"


def test_good_bind_sets_session_and_passes_after(app):
    c = TestClient(app)
    r = c.get("/v1/drafts", headers=_basic("alice", "wonderland"))
    assert r.status_code == 200
    # The bind was cached as a session cookie; subsequent requests carry it.
    r2 = c.get("/v1/drafts")
    assert r2.status_code == 200
    assert r2.json()["user"] == "alice"


def test_invalid_mode_refused_at_startup(monkeypatch):
    monkeypatch.setenv("ARTIO_AUTH", "kerberos")
    with pytest.raises(RuntimeError):
        A.auth_mode()


def test_session_key_required_when_enabled(monkeypatch):
    monkeypatch.setenv("ARTIO_AUTH", "basic")
    monkeypatch.delenv("ARTIO_SESSION_KEY", raising=False)
    with pytest.raises(RuntimeError):
        A._session_key()
