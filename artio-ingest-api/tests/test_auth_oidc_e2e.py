"""SSO end-to-end: a real Authorization Code round trip over real HTTP.

The unit tests stub the provider. This one runs a minimal but *genuine* OIDC
issuer — discovery document, authorization endpoint, token endpoint, JWKS,
RS256-signed id_tokens — as a live local server, and walks the full flow a
browser would walk:

    401 with X-ARTIO-AUTH: oidc
      -> /v1/auth/login?next=...
        -> issuer /authorize (302 back with code + state)
          -> /v1/auth/callback (exchanges the code at the token endpoint)
            -> 303 to next, session cookie set
              -> /v1/drafts returns the identity from the id_token

Nothing here is mocked: authlib's client does real discovery, a real code
exchange with real client authentication, and real JWT signature validation.

Gated on OIDC_E2E=true so the default suite stays hermetic and port-free.
"""

from __future__ import annotations

import base64
import json
import os
import threading
import time

import pytest
from fastapi import FastAPI, Request
from fastapi.testclient import TestClient

from artio_ingest_api import auth as A

pytestmark = pytest.mark.skipif(
    os.environ.get("OIDC_E2E") != "true", reason="OIDC_E2E not set")

CLIENT_ID = "artio-dev"
CLIENT_SECRET = "dev-secret"
SUBJECT = "alice@artio.test"


class StubIssuer:
    """A minimal OIDC provider. Not production anything — just honest enough
    that passing through it means the client side is right."""

    def __init__(self) -> None:
        from authlib.jose import jwt
        from cryptography.hazmat.primitives.asymmetric import rsa
        self._jwt = jwt
        # One key for everything: the JWKS must publish exactly the key the
        # id_tokens are signed with, or every validation fails as
        # bad_signature.
        # nosemgrep: python.cryptography.security.insufficient-rsa-key-size.insufficient-rsa-key-size -- test-only: throwaway signing key of the in-process fake OIDC IdP whose JWKS this test publishes
        self.key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        self.kid = "test-key-1"
        self.jwks = {"keys": [{
            "kty": "RSA", "kid": self.kid, "use": "sig", "alg": "RS256",
            **_public_jwk(self.key.public_key()),
        }]}
        self.codes: dict[str, str | None] = {}

    def sign_id_token(self, iss: str, aud: str, nonce: str | None) -> str:
        now = int(time.time())
        claims = {"iss": iss, "sub": SUBJECT, "aud": aud, "iat": now,
                  "exp": now + 300, "email": SUBJECT}
        if nonce:
            claims["nonce"] = nonce
        header = {"alg": "RS256", "kid": self.kid}
        return self._jwt.encode(header, claims, _private_pem(self)).decode()


def _private_pem(issuer) -> bytes:
    from cryptography.hazmat.primitives import serialization
    return issuer.key.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption())


def _public_jwk(pub) -> dict:
    from cryptography.hazmat.primitives.asymmetric import ec  # noqa: F401
    nums = pub.public_numbers()
    import base64 as b64

    def b64u(i: int, length: int) -> str:
        return b64.urlsafe_b64encode(i.to_bytes(length, "big")).rstrip(b"=").decode()

    n = nums.n.to_bytes((nums.n.bit_length() + 7) // 8, "big")
    e = nums.e.to_bytes((nums.e.bit_length() + 7) // 8, "big")
    return {"n": b64u(int.from_bytes(n, "big"), len(n)), "e": b64u(int.from_bytes(e, "big"), len(e))}


def test_sso_round_trip(monkeypatch):
    import httpx
    from fastapi import FastAPI as ServerApp
    from fastapi.responses import JSONResponse, RedirectResponse
    import uvicorn

    issuer = StubIssuer()
    server = ServerApp()
    base = "http://localhost:0"

    @server.get("/.well-known/openid-configuration")
    def discovery():
        return JSONResponse({
            "issuer": ISSUER_BASE,
            "authorization_endpoint": f"{ISSUER_BASE}/authorize",
            "token_endpoint": f"{ISSUER_BASE}/token",
            "jwks_uri": f"{ISSUER_BASE}/jwks.json",
            "id_token_signing_alg_values_supported": ["RS256"],
        })

    @server.get("/authorize")
    def authorize(request: Request):
        params = request.query_params
        code = "code-" + str(int(time.time() * 1000))
        issuer.codes[code] = params.get("nonce")
        url = (f"{params['redirect_uri']}?code={code}&state={params.get('state', '')}")
        return RedirectResponse(url, status_code=302)

    @server.post("/token")
    async def token(request: Request):
        # Client authentication arrives as HTTP Basic per RFC 6749 §2.3.1 —
        # authlib's default. Asserting on form fields here would silently
        # teach the wrong protocol.
        import base64 as b64
        header = request.headers.get("Authorization", "")
        assert header.startswith("Basic "), "token endpoint expects Basic client auth"
        cid, _, csec = b64.b64decode(header[6:]).decode().partition(":")
        assert cid == CLIENT_ID and csec == CLIENT_SECRET
        form = await request.form()
        code = str(form["code"])
        assert code in issuer.codes, "unknown or replayed code"
        id_token = issuer.sign_id_token(ISSUER_BASE, CLIENT_ID, issuer.codes.pop(code))
        return JSONResponse({"access_token": "at", "id_token": id_token,
                             "token_type": "Bearer"})

    @server.get("/jwks.json")
    def jwks():
        return JSONResponse(issuer.jwks)

    config = uvicorn.Config(server, host="127.0.0.1", port=0, log_level="error")
    uv = uvicorn.Server(config)
    thread = threading.Thread(target=uv.run, daemon=True)
    thread.start()
    deadline = time.time() + 10
    while not uv.started and time.time() < deadline:
        time.sleep(0.05)
    assert uv.started, "stub issuer did not start"
    port = uv.servers[0].sockets[0].getsockname()[1]
    globals()["ISSUER_BASE"] = f"http://127.0.0.1:{port}"

    monkeypatch.setenv("ARTIO_AUTH", "oidc")
    monkeypatch.setenv("ARTIO_SESSION_KEY", "k" * 32)
    monkeypatch.setenv("ARTIO_OIDC_ISSUER", ISSUER_BASE)
    monkeypatch.setenv("ARTIO_OIDC_CLIENT_ID", CLIENT_ID)
    monkeypatch.setenv("ARTIO_OIDC_CLIENT_SECRET", CLIENT_SECRET)
    # TestClient's own origin: the provider sends the browser here, and the
    # client intercepts it like a local loopback would.
    monkeypatch.setenv("ARTIO_OIDC_REDIRECT_URI", "http://testserver/v1/auth/callback")

    app = FastAPI()
    A.install(app)

    @app.get("/v1/drafts")
    def drafts(request: Request):
        return {"user": getattr(request.state, "user", None)}

    client = TestClient(app)

    # 1. Unauthenticated: refused, and marked as an SSO redirect instruction.
    r = client.get("/v1/drafts")
    assert r.status_code == 401
    assert r.headers["X-ARTIO-AUTH"] == "oidc"

    try:
        # 2. Begin sign-in. TestClient's transport routes EVERY request
        # through the app — including absolute URLs to other hosts — so the
        # provider hop is driven with a separate real httpx client instead,
        # which is what a browser would do anyway.
        r = client.get("/v1/auth/login?next=/v1/drafts", follow_redirects=False)
        assert r.status_code == 302, r.text
        import httpx
        provider_response = httpx.get(r.headers["location"], follow_redirects=False)
        assert provider_response.status_code == 302
        callback_url = provider_response.headers["location"]
        assert callback_url.startswith("/v1/auth/callback?code=") or \
            "code=" in callback_url

        # 3. Callback exchanges the code at the token endpoint (real HTTP),
        #    sets the session, and lands on next.
        r = client.get(callback_url, follow_redirects=False)
        assert r.status_code == 303, r.text
        assert r.headers["location"] == "/v1/drafts"

        # 4. Signed in: the identity came from the id_token the issuer signed.
        r = client.get("/v1/drafts")
        assert r.status_code == 200, r.text
        assert r.json()["user"] == SUBJECT
    finally:
        uv.should_exit = True
        thread.join(timeout=5)
