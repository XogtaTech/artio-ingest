"""Authentication for the authoring API.

The API was deliberately built without auth: a single-authoring tool bound to
loopback on the machine of whoever is doing the authoring. That remains the
default and the recommended posture. This module exists because "shared dev
server" is also a real posture, and an enterprise that runs it that way wants
the credentials it already runs — LDAP for people, OIDC for everything else —
rather than a hand-rolled login page.

# What each mode does

- `none` (default): exactly as before. No middleware installed.
- `basic`: HTTP Basic. The supplied username/password is bound against LDAP
  (`ldap3`) using SNOOK_LDAP_URL + SNOOK_LDAP_BIND_DN_TEMPLATE. The browser's
  own prompt supplies the dialog; no UI change needed.
- `oidc`: Authorization Code flow via Authlib against any standard issuer
  (Keycloak, Entra ID, Okta). /v1/auth/login redirects, /v1/auth/callback
  exchanges the code and sets a signed session cookie, /v1/auth/logout clears
  it.

Sessions in both modes are itsdangerous-signed cookies (SNOOK_SESSION_KEY) —
no server-side session store to operate, nothing to persist.

# What stays true regardless

Unauthenticated endpoints are exactly two: /v1/health (liveness probes must
not need credentials) and /v1/auth/* (obviously). Everything else requires a
valid session. CORS origins are already explicit — credential-bearing
requests only work from the configured origins, never from "*".
"""

from __future__ import annotations

import base64
import binascii
import os
import ssl
from urllib.parse import urlsplit

from fastapi import FastAPI, HTTPException, Request, Response
from fastapi.responses import RedirectResponse


class AuthError(HTTPException):
    def __init__(self, detail: str = "authentication required"):
        super().__init__(status_code=401, detail=detail,
                         headers={"WWW-Authenticate": "Basic"})


def auth_mode() -> str:
    mode = os.environ.get("SNOOK_AUTH", "none").strip().lower()
    if mode not in ("none", "basic", "oidc"):
        raise RuntimeError(f"SNOOK_AUTH {mode!r} invalid (none|basic|oidc)")
    return mode


def _session_key() -> bytes:
    key = os.environ.get("SNOOK_SESSION_KEY", "").encode()
    if len(key) < 32:
        raise RuntimeError(
            "SNOOK_SESSION_KEY must be set (>= 32 bytes) whenever SNOOK_AUTH "
            "is enabled; sessions are signed with it")
    return key


# ── signed-cookie sessions ────────────────────────────────────────────────────

def _signer():
    # Imported lazily so `SNOOK_AUTH=none` deployments do not need
    # itsdangerous installed at all.
    from itsdangerous import BadSignature, TimestampSigner

    s = TimestampSigner(_session_key())

    def sign(user: str) -> str:
        return s.sign(user.encode()).decode()

    def verify(token: str) -> str | None:
        try:
            return s.unsign(token.encode(), max_age=12 * 3600).decode()
        except BadSignature:
            return None

    return sign, verify


def issue_session(response: Response, user: str) -> None:
    sign, _ = _signer()
    response.set_cookie(
        "snook_session", sign(user),
        httponly=True, samesite="lax",
        secure=os.environ.get("SNOOK_COOKIE_SECURE", "").lower() == "true",
    )


def current_user(request: Request) -> str | None:
    _, verify = _signer()
    token = request.cookies.get("snook_session")
    return verify(token) if token else None


# ── basic → LDAP ──────────────────────────────────────────────────────────────

def _check_ldap(username: str, password: str) -> bool:
    # LDAP permits an unauthenticated bind with an empty password. Never
    # interpret that server response as proof of this user's identity.
    if not username or not password:
        return False
    url = os.environ.get("SNOOK_LDAP_URL", "")
    template = os.environ.get("SNOOK_LDAP_BIND_DN_TEMPLATE", "")
    if not url or not template or "{username}" not in template:
        raise RuntimeError(
            "SNOOK_AUTH=basic needs SNOOK_LDAP_URL and "
            "SNOOK_LDAP_BIND_DN_TEMPLATE (containing {username})")
    try:
        import ldap3
        from ldap3.core.exceptions import LDAPException
        from ldap3.utils.dn import escape_rdn
    except ImportError as exc:  # pragma: no cover - environment guard
        raise RuntimeError("SNOOK_AUTH=basic needs the ldap3 package") from exc
    try:
        endpoint = urlsplit(url)
        valid = (endpoint.scheme in ("ldap", "ldaps") and endpoint.hostname
                 and not endpoint.username and not endpoint.password
                 and endpoint.path in ("", "/") and not endpoint.query
                 and not endpoint.fragment)
        port = endpoint.port
    except ValueError:
        valid = False
    if not valid:
        raise RuntimeError("SNOOK_LDAP_URL must be an ldap:// or ldaps:// host URL")
    bind_dn = template.format(username=escape_rdn(username))
    # A bind either succeeds or does not; there is no search-then-bind here,
    # on purpose. Search-then-bind needs a privileged service account, which
    # is a standing credential this tool does not want to hold.
    # ldap3 defaults to CERT_NONE even for LDAPS. Verify both the certificate
    # chain and hostname, using the system trust store or an explicit private
    # CA. ldap:// means mandatory StartTLS, never a cleartext fallback.
    tls = ldap3.Tls(validate=ssl.CERT_REQUIRED,
                    ca_certs_file=os.environ.get("SNOOK_LDAP_CA_CERTS") or None)
    server = ldap3.Server(endpoint.hostname, port=port,
                         use_ssl=endpoint.scheme == "ldaps", tls=tls,
                         connect_timeout=10, get_info=None)
    conn = ldap3.Connection(server, user=bind_dn, password=password,
                            receive_timeout=10, auto_bind=False,
                            auto_referrals=False)
    try:
        if endpoint.scheme == "ldap" and not conn.start_tls():
            return False
        return conn.bind()
    except (LDAPException, OSError):
        # Directory exceptions can contain the bind DN or other sensitive
        # details. Fail authentication without returning or logging them.
        return False
    finally:
        try:
            conn.unbind()
        except (LDAPException, OSError):
            pass


def require_user(request: Request) -> str:
    """Return the authenticated principal or raise 401."""
    user = current_user(request)
    if user:
        return user
    header = request.headers.get("Authorization", "")
    if header.startswith("Basic "):
        try:
            raw = base64.b64decode(header[6:].strip()).decode()
            username, _, password = raw.partition(":")
        except (binascii.Error, UnicodeDecodeError):
            raise AuthError("malformed credentials")
        if not _check_ldap(username, password):
            raise AuthError("bad credentials")
        return username
    raise AuthError()


# ── oidc ──────────────────────────────────────────────────────────────────────

class OIDC:
    """Authorization Code flow, configured entirely from the environment:

    SNOOK_OIDC_ISSUER      e.g. https://keycloak.example/realms/snook
    SNOOK_OIDC_CLIENT_ID
    SNOOK_OIDC_CLIENT_SECRET
    SNOOK_OIDC_REDIRECT_URI  e.g. http://devbox:8081/v1/auth/callback
    """

    def __init__(self) -> None:
        self.issuer = os.environ["SNOOK_OIDC_ISSUER"].rstrip("/")
        self.client_id = os.environ["SNOOK_OIDC_CLIENT_ID"]
        self.client_secret = os.environ["SNOOK_OIDC_CLIENT_SECRET"]
        self.redirect_uri = os.environ["SNOOK_OIDC_REDIRECT_URI"]
        self._oauth = None

    def registry(self):
        if self._oauth is None:
            from authlib.integrations.starlette_client import OAuth
            oauth = OAuth()
            oauth.register(
                name="snook",
                server_metadata_url=f"{self.issuer}/.well-known/openid-configuration",
                client_id=self.client_id,
                client_secret=self.client_secret,
                client_kwargs={"scope": "openid profile email"},
            )
            self._oauth = oauth
        return self._oauth

    async def authorize(self, request: Request):
        return await self.registry().snook.authorize_redirect(request, self.redirect_uri)

    async def authenticate(self, request: Request) -> str:
        # Provider errors may echo tokens, authorization codes, or client
        # secrets. They must not cross into an unauthenticated HTTP response.
        try:
            token = await self.registry().snook.authorize_access_token(request)
        except Exception:  # noqa: BLE001 - provider errors vary by issuer
            raise HTTPException(401, "sso exchange failed") from None
        userinfo = token.get("userinfo") or {}
        user = userinfo.get("email") or userinfo.get("preferred_username")
        if not user:
            raise HTTPException(401, "token carried no identity")
        return user


def _401(detail: str = "authentication required", mode: str = "basic") -> Response:
    from fastapi.responses import JSONResponse
    # X-SNOOK-AUTH tells a client WHY it was refused: basic means the browser
    # should prompt natively, oidc means the client should bounce to
    # /v1/auth/login rather than show an error.
    return JSONResponse({"detail": detail}, status_code=401,
                        headers={"WWW-Authenticate": "Basic",
                                 "X-SNOOK-AUTH": mode})


# ── the loopback posture ──────────────────────────────────────────────────────

# The opt-out, named the way keyring names its equivalent
# (KEYRING_ACCEPT_UNREPLICATED_KEYS): a deployment may still choose to serve
# the network with no authentication — behind a mesh doing mTLS, say — but it
# has to say so in a string somebody can grep for, rather than by leaving a
# default alone.
_ACCEPT_NETWORK = "SNOOK_ACCEPT_UNAUTHENTICATED_NETWORK"

_LOOPBACK = frozenset({"127.0.0.1", "::1", "localhost", "::ffff:127.0.0.1"})


def _network_without_auth_accepted() -> bool:
    return os.environ.get(_ACCEPT_NETWORK, "").strip().lower() == "true"


def _client_host(request: Request) -> str:
    return request.client.host if request.client else ""


def _loopback(request: Request) -> bool:
    """True when the peer is this machine.

    Read from the connection, never from a header. X-Forwarded-For is written
    by whoever is talking, so a check that trusted it would be satisfied by
    the very request it exists to refuse.
    """
    return _client_host(request) in _LOOPBACK


def install(app: FastAPI) -> None:
    """Install auth middleware per SNOOK_AUTH. Called from app.py at startup;
    installs nothing (and costs nothing) when SNOOK_AUTH is none."""
    mode = auth_mode()

    @app.middleware("http")
    async def gate(request: Request, call_next):
        path = request.url.path
        # Hoisted above every mode, the default included: a probe cannot hold
        # a credential and cannot choose where it connects from, and health
        # was already exempt in the modes that authenticate.
        if path.startswith(("/v1/health", "/v1/live", "/v1/ready", "/v1/auth/")):
            return await call_next(request)
        if mode == "none":
            if _loopback(request) or _network_without_auth_accepted():
                return await call_next(request)
            # SNOOK_AUTH=none has always been described as the loopback
            # posture — in app.py's comment beside install(), and in the
            # security assessment's "do not expose SNOOK_AUTH=none as a shared
            # network service". Nothing enforced it, so the posture held only
            # for as long as everybody remembered it, and the way it stops
            # holding is a Dockerfile: a container binds 0.0.0.0 because that
            # is what a container does, and the default carries on meaning
            # "no authentication" while quietly ceasing to mean "loopback".
            #
            # What that serves is not a small thing. With no SNOOK_BROWSE_ROOTS
            # set, browse.roots() is the home directory and the working
            # directory, and this API lists and samples file contents inside
            # its roots. ~/.ssh, ~/.aws, ~/.kube and ~/.config/gcloud all live
            # under the first of those.
            #
            # So the rule is enforced where it was written down. A deployment
            # that wants to answer the network chooses an auth mode, which is
            # the decision the deployment note already asked for.
            return Response(
                "SNOOK_AUTH=none serves loopback only; this request came from "
                f"{_client_host(request) or 'an unknown address'}. Set SNOOK_AUTH "
                "to basic or oidc to serve the network, or "
                f"{_ACCEPT_NETWORK}=true to accept an unauthenticated one "
                "deliberately.",
                status_code=403, headers={"X-SNOOK-AUTH": mode})
        if (user := current_user(request)) is not None:
            request.state.user = user
            return await call_next(request)
        if mode == "basic":
            # Bind against the directory; on success the bind is cached as a
            # signed session so the browser is not prompted on every request.
            header = request.headers.get("Authorization", "")
            if header.startswith("Basic "):
                try:
                    raw = base64.b64decode(header[6:].strip()).decode()
                    username, _, password = raw.partition(":")
                except (binascii.Error, UnicodeDecodeError):
                    return _401("malformed credentials", mode)
                try:
                    ok = _check_ldap(username, password)
                except RuntimeError as exc:
                    return Response(str(exc), status_code=500)
                if ok:
                    request.state.user = username
                    response = await call_next(request)
                    issue_session(response, username)
                    return response
                return _401("bad credentials", mode)
            return _401(mode=mode)
        return Response("authentication required; begin at /v1/auth/login",
                        status_code=401, headers={"X-SNOOK-AUTH": mode})

    if mode == "oidc":
        # Authlib's Starlette client carries OAuth state through
        # request.session, which requires Starlette's SessionMiddleware. The
        # signing key is ours; no server-side store is involved.
        from starlette.middleware.sessions import SessionMiddleware
        app.add_middleware(SessionMiddleware, secret_key=_session_key().decode())
        provider = OIDC()

        def _safe_next(request: Request) -> str:
            """Where to land after sign-in. Relative paths only: an absolute
            or protocol-relative value would turn the callback into an open
            redirect, which is exactly the kind of door a login page must
            not be."""
            nxt = request.query_params.get("next") or "/"
            if not nxt.startswith("/") or nxt.startswith("//"):
                return "/"
            return nxt

        @app.get("/v1/auth/login", include_in_schema=False)
        async def login(request: Request):
            nxt = _safe_next(request)
            response = await provider.authorize(request)
            # Carried over the round trip through the provider as a cookie:
            # the OAuth state parameter belongs to authlib, and a query
            # parameter echoed back by the provider is attacker-shaped input.
            response.set_cookie("snook_next", nxt, httponly=True,
                                samesite="lax", max_age=600)
            return response

        @app.get("/v1/auth/callback", include_in_schema=False)
        async def callback(request: Request):
            user = await provider.authenticate(request)
            nxt = request.cookies.get("snook_next") or "/"
            if not nxt.startswith("/") or nxt.startswith("//"):
                nxt = "/"
            response = RedirectResponse(nxt, status_code=303)
            issue_session(response, user)
            return response
