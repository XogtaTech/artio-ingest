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
  (`ldap3`) using ARTIO_LDAP_URL + ARTIO_LDAP_BIND_DN_TEMPLATE. The browser's
  own prompt supplies the dialog; no UI change needed.
- `oidc`: Authorization Code flow via Authlib against any standard issuer
  (Keycloak, Entra ID, Okta). /v1/auth/login redirects, /v1/auth/callback
  exchanges the code and sets a signed session cookie, /v1/auth/logout clears
  it.

Sessions in both modes are itsdangerous-signed cookies (ARTIO_SESSION_KEY_FILE) —
no server-side session store to operate, nothing to persist.

# What stays true regardless

Unauthenticated endpoints are exactly two: /v1/health (liveness probes must
not need credentials) and /v1/auth/* (obviously). Everything else requires a
valid session. CORS origins are already explicit — credential-bearing
requests only work from the configured origins, never from "*".
"""

from __future__ import annotations

import asyncio
import base64
import binascii
import os
import re
import ssl
import time
from urllib.parse import urlsplit

from fastapi import FastAPI, HTTPException, Request, Response
from fastapi.responses import RedirectResponse

from . import secretenv


class AuthError(HTTPException):
    def __init__(self, detail: str = "authentication required"):
        super().__init__(status_code=401, detail=detail,
                         headers={"WWW-Authenticate": "Basic"})


# ── roles ─────────────────────────────────────────────────────────────────────
#
# Two of them, because the deployment this exists for has two kinds of person.
# An administrator installs the tool, points it at a directory, and decides
# which databases, catalogs and git remote it may reach. Everybody else builds
# pipelines against what the administrator set up. The first group's decisions
# are configuration; the second group's work is content, and the difference is
# that a change to configuration changes where every future pipeline's data
# comes from and goes to.
#
# So the split is not "read versus write" — an author writes a great deal. It
# is "settings versus everything else".

ADMIN = "admin"
AUTHOR = "author"

ADMIN_GROUP_ENV = "ARTIO_ADMIN_GROUP"
OIDC_GROUPS_CLAIM_ENV = "ARTIO_OIDC_GROUPS_CLAIM"


def admin_group() -> str:
    return os.environ.get(ADMIN_GROUP_ENV, "").strip()


def _groups_claim() -> str:
    return os.environ.get(OIDC_GROUPS_CLAIM_ENV, "").strip() or "groups"


def normalise_group(value: str) -> str:
    """Compare group names the way directories actually write them.

    An LDAP group arrives as a distinguished name, and the same DN is written
    with and without spaces after the commas by different tools — AD's own
    consoles are not consistent about it. Case varies too: attribute types are
    case-insensitive by definition and values usually are in practice.

    So both sides are folded and the spacing around separators is removed
    before comparing. This is deliberately narrow: it does not attempt real DN
    parsing, escaping or attribute-order canonicalisation, because a check
    that silently accepted a nearly-matching DN would be worse than one that
    made an administrator paste the exact string.
    """
    return ",".join(part.strip() for part in value.strip().casefold().split(","))


def is_admin(groups) -> bool:
    """True when the caller holds the configured admin group.

    An unset ARTIO_ADMIN_GROUP means nobody is an administrator, not that
    everybody is. That is the whole decision this function encodes: the
    alternative — treating "no admin group configured" as "no restriction" —
    would mean an enterprise deployment that authenticates every user still
    lets each of them repoint the source database, which is the thing the
    role split exists to prevent. The refusal names the variable to set, so
    the cost of the strict reading is one line of configuration rather than a
    mystery.
    """
    wanted = admin_group()
    if not wanted:
        return False

    return normalise_group(wanted) in {normalise_group(g) for g in groups or ()}


def auth_mode() -> str:
    mode = os.environ.get("ARTIO_AUTH", "none").strip().lower()
    if mode not in ("none", "basic", "oidc"):
        raise RuntimeError(f"ARTIO_AUTH {mode!r} invalid (none|basic|oidc)")
    return mode


def _session_key() -> bytes:
    # Read from ARTIO_SESSION_KEY_FILE; the plain variable only under
    # ARTIO_ALLOW_ENV_SECRETS=1 (secretenv).
    try:
        key = (secretenv.get("ARTIO_SESSION_KEY") or "").encode()
    except secretenv.SecretError as exc:
        raise RuntimeError(str(exc)) from None
    if len(key) < 32:
        raise RuntimeError(
            "ARTIO_SESSION_KEY_FILE must name a file holding a key of >= 32 bytes "
            "whenever ARTIO_AUTH is enabled; sessions are signed with it")
    return key


# ── signed-cookie sessions ────────────────────────────────────────────────────

def _signer():
    # Imported lazily so `ARTIO_AUTH=none` deployments do not need
    # itsdangerous installed at all.
    from itsdangerous import BadSignature, TimestampSigner

    # The salt is what separates this cookie format from the one before it.
    #
    # Parsing cannot do that job. The role is a leading "0" or "1" and a great
    # many directory usernames are employee numbers, so an old cookie holding
    # the bare username "1234567" is byte-for-byte a new cookie holding
    # administrator "234567" — there is no inspection that tells them apart.
    # Signing the new format under a different salt makes every old cookie
    # fail verification instead, which is a login prompt rather than a
    # promotion.
    s = TimestampSigner(_session_key(), salt="artio.session.role")

    # The role is decided at sign-in and travels in the cookie, which is signed
    # and so cannot be edited by its holder. The alternative — re-reading group
    # membership from the directory on every request — would put an LDAP round
    # trip in front of each call, and a directory outage would demote every
    # administrator mid-session.
    #
    # The cost is that a change to ARTIO_ADMIN_GROUP, or to who is in it, takes
    # effect when the affected person next signs in rather than immediately.
    # Sessions expire after 12 hours, so that is the bound. Revoking someone's
    # access to the *directory* still locks them out at once; it is only the
    # role that lags.
    # The role is one leading character and the username is the rest, rather
    # than the two joined by a separator. A separator has to be a byte the
    # username cannot contain, and there is no such byte that is also legal in
    # a cookie: the obvious control characters are rejected outright by
    # http.cookies, and every printable candidate can appear in somebody's
    # directory name. A fixed-width prefix has nothing to escape and nothing
    # to disagree about.
    def sign(user: str, admin: bool) -> str:
        return s.sign(("1" if admin else "0") + user).decode()

    def verify(token: str):
        try:
            payload = s.unsign(token.encode(), max_age=12 * 3600).decode()
        except BadSignature:
            return None
        if payload[:1] not in ("0", "1"):
            # Every cookie that verifies under this salt was written by the
            # code above, so this is not reachable by an old cookie — those
            # fail the signature. It refuses anyway rather than guessing.
            return None

        return payload[1:], payload[0] == "1"

    return sign, verify


def issue_session(response: Response, user: str, admin: bool = False) -> None:
    sign, _ = _signer()
    response.set_cookie(
        "artio_session", sign(user, admin),
        httponly=True, samesite="lax",
        secure=os.environ.get("ARTIO_COOKIE_SECURE", "").lower() == "true",
    )


# ── slowing down a guesser ────────────────────────────────────────────────────
#
# Every Basic request performs a real LDAP bind, and nothing throttled them.
# Two things follow, and the second is usually the one that hurts.
#
# An attacker can spray passwords against the corporate directory through a
# data tool — the directory sees a normal-looking bind from a trusted service
# and the tool sees nothing worth logging. And an attacker who does not care
# about getting in can trip the directory's own lockout policy for every named
# user, which is a denial of service against the company rather than against
# this API.
#
# So failures are counted twice: per source address, which slows a spray from
# one place, and per username, which is what makes the lockout attack
# expensive — the second counter is the one an ingress cannot keep, because an
# ingress does not know which account was tried.
#
# Delay rather than refuse. A lockout here would be the same denial of service
# an attacker was reaching for, handed over voluntarily; a delay costs a
# guesser their throughput and costs somebody who mistyped their password
# about a second. The delay is capped for the same reason.

_FAILURES: dict[tuple[str, str], list[float]] = {}
_FAILURE_WINDOW = 300.0     # seconds a failure is remembered
_FREE_ATTEMPTS = 5          # before any delay: fat fingers are not an attack
_MAX_DELAY = 8.0            # seconds; a cap, because a lockout is the attack


def _prune(key: tuple[str, str], now: float) -> list[float]:
    recent = [t for t in _FAILURES.get(key, ()) if now - t < _FAILURE_WINDOW]
    if recent:
        _FAILURES[key] = recent
    else:
        _FAILURES.pop(key, None)

    return recent


def bind_delay(source: str, username: str, now: float | None = None) -> float:
    """How long to wait before attempting this bind."""
    now = time.monotonic() if now is None else now
    worst = 0
    for key in (("ip", source), ("user", username.casefold())):
        worst = max(worst, len(_prune(key, now)))
    if worst < _FREE_ATTEMPTS:
        return 0.0

    return min(_MAX_DELAY, 2.0 ** (worst - _FREE_ATTEMPTS))


def record_bind_failure(source: str, username: str, now: float | None = None) -> None:
    now = time.monotonic() if now is None else now
    for key in (("ip", source), ("user", username.casefold())):
        _FAILURES.setdefault(key, []).append(now)


def clear_bind_failures(source: str, username: str) -> None:
    """A correct password ends the penalty.

    Otherwise somebody who mistyped six times and then got it right would keep
    paying for it, and the counter would be a punishment rather than a brake.
    """
    _FAILURES.pop(("ip", source), None)
    _FAILURES.pop(("user", username.casefold()), None)


def acting_identity(request: Request) -> tuple[str, str]:
    """(who, how) for the provenance recorded on a contract.

    `who` is the authenticated subject; `how` is the mode that established it.

    Under ARTIO_AUTH=none there is no directory to ask and one person at the
    machine, so the local account is used and the mode is reported as "local".
    That distinction is the useful part: a provenance line established by a
    directory bind is evidence, and one taken from whoever is logged into a
    workstation is a convention. Recording which is which lets somebody
    looking for shared credentials tell them apart instead of trusting both
    equally.
    """
    user = (getattr(request.state, "user", "") or "").strip()
    if user:
        return user, auth_mode()
    try:
        import getpass

        return getpass.getuser(), "local"
    except Exception:  # noqa: BLE001 - no controlling terminal, odd containers
        return "", "local"


def current_principal(request: Request):
    """(user, is_admin) from the signed session cookie, or None."""
    _, verify = _signer()
    token = request.cookies.get("artio_session")

    return verify(token) if token else None


def current_user(request: Request) -> str | None:
    principal = current_principal(request)

    return principal[0] if principal else None


# ── basic → LDAP ──────────────────────────────────────────────────────────────

def _check_ldap(username: str, password: str):
    """Bind as the user and, on success, read the groups they belong to.

    Returns (authenticated, groups).

    The groups are read from the user's *own* entry over the connection they
    just authenticated on, which is why this stays consistent with the
    decision recorded below: no service account, no search-then-bind, no
    standing credential held by this tool. A user reading their own memberOf
    is using the access they already have.
    """
    # LDAP permits an unauthenticated bind with an empty password. Never
    # interpret that server response as proof of this user's identity.
    if not username or not password:
        return False, ()
    url = os.environ.get("ARTIO_LDAP_URL", "")
    template = os.environ.get("ARTIO_LDAP_BIND_DN_TEMPLATE", "")
    if not url or not template or "{username}" not in template:
        raise RuntimeError(
            "ARTIO_AUTH=basic needs ARTIO_LDAP_URL and "
            "ARTIO_LDAP_BIND_DN_TEMPLATE (containing {username})")
    try:
        import ldap3
        from ldap3.core.exceptions import LDAPException
        from ldap3.utils.dn import escape_rdn
    except ImportError as exc:  # pragma: no cover - environment guard
        raise RuntimeError("ARTIO_AUTH=basic needs the ldap3 package") from exc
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
        raise RuntimeError("ARTIO_LDAP_URL must be an ldap:// or ldaps:// host URL")
    bind_dn = template.format(username=escape_rdn(username))
    # A bind either succeeds or does not; there is no search-then-bind here,
    # on purpose. Search-then-bind needs a privileged service account, which
    # is a standing credential this tool does not want to hold.
    # ldap3 defaults to CERT_NONE even for LDAPS. Verify both the certificate
    # chain and hostname, using the system trust store or an explicit private
    # CA. ldap:// means mandatory StartTLS, never a cleartext fallback.
    tls = ldap3.Tls(validate=ssl.CERT_REQUIRED,
                    ca_certs_file=os.environ.get("ARTIO_LDAP_CA_CERTS") or None)
    server = ldap3.Server(endpoint.hostname, port=port,
                         use_ssl=endpoint.scheme == "ldaps", tls=tls,
                         connect_timeout=10, get_info=None)
    conn = ldap3.Connection(server, user=bind_dn, password=password,
                            receive_timeout=10, auto_bind=False,
                            auto_referrals=False)
    try:
        if endpoint.scheme == "ldap" and not conn.start_tls():
            return False, ()
        if not conn.bind():
            return False, ()

        return True, _ldap_groups(conn, bind_dn)
    except (LDAPException, OSError):
        # Directory exceptions can contain the bind DN or other sensitive
        # details. Fail authentication without returning or logging them.
        return False, ()
    finally:
        try:
            conn.unbind()
        except (LDAPException, OSError):
            pass



def _ldap_groups(conn, bind_dn: str):
    """The user's memberOf values, or nothing at all.

    A directory that does not populate memberOf — OpenLDAP without the
    overlay — or one whose access rules do not let a user read their own
    group membership returns nothing here, and nothing means "not an
    administrator". That is the safe direction: the failure mode of an
    unreadable directory is a user who cannot change settings, not one who
    unexpectedly can.

    Failures are swallowed for the same reason the bind's are. The user has
    already authenticated by this point, so a search that errors must not turn
    a successful login into a 500; it costs them the admin role and nothing
    else.
    """
    try:
        import ldap3
        ok = conn.search(bind_dn, "(objectClass=*)", search_scope=ldap3.BASE,
                         attributes=["memberOf"])
        if not ok or not conn.entries:
            return ()
        values = conn.entries[0].memberOf.values if "memberOf" in conn.entries[0] else ()

        return tuple(str(v) for v in values)
    except Exception:  # noqa: BLE001 - directories fail in provider-specific ways
        return ()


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

def _egress_transport():
    """An httpx transport that sends each request direct or through the
    proxy egressproxy names for its URL. httpx's own environment handling
    would proxy the always-direct hosts (loopback, metadata, the Kubernetes
    API) unless NO_PROXY named them."""
    import httpx

    from . import egressproxy

    class EgressTransport(httpx.AsyncBaseTransport):
        def __init__(self) -> None:
            self._transports: dict = {}

        def _for(self, proxy):
            t = self._transports.get(proxy)
            if t is None:
                t = httpx.AsyncHTTPTransport(proxy=proxy) if proxy else httpx.AsyncHTTPTransport()
                self._transports[proxy] = t
            return t

        async def handle_async_request(self, request):
            proxy = egressproxy.proxy_for(str(request.url))
            return await self._for(proxy).handle_async_request(request)

        async def aclose(self) -> None:
            # Shared by every client authlib opens and closes per call:
            # the pools live as long as the process.
            return None

    return EgressTransport()


class OIDC:
    """Authorization Code flow, configured entirely from the environment:

    ARTIO_OIDC_ISSUER      e.g. https://keycloak.example/realms/artio
    ARTIO_OIDC_CLIENT_ID
    ARTIO_OIDC_CLIENT_SECRET_FILE  (the plain variable only under ARTIO_ALLOW_ENV_SECRETS=1)
    ARTIO_OIDC_REDIRECT_URI  e.g. http://devbox:8081/v1/auth/callback
    """

    def __init__(self) -> None:
        self.issuer = os.environ["ARTIO_OIDC_ISSUER"].rstrip("/")
        self.client_id = os.environ["ARTIO_OIDC_CLIENT_ID"]
        secret = secretenv.get("ARTIO_OIDC_CLIENT_SECRET")
        if not secret:
            raise KeyError("ARTIO_OIDC_CLIENT_SECRET_FILE")
        self.client_secret = secret
        self.redirect_uri = os.environ["ARTIO_OIDC_REDIRECT_URI"]
        self._oauth = None

    def registry(self):
        if self._oauth is None:
            from authlib.integrations.starlette_client import OAuth
            oauth = OAuth()
            oauth.register(
                name="artio",
                server_metadata_url=f"{self.issuer}/.well-known/openid-configuration",
                client_id=self.client_id,
                client_secret=self.client_secret,
                # Groups usually need asking for. Keycloak wants a "groups"
                # client scope, Entra ID emits them only when the app
                # registration is configured to, and a provider that does not
                # know a scope may reject the whole request — so the scope
                # string is configurable rather than guessed at.
                client_kwargs={"scope": os.environ.get(
                    "ARTIO_OIDC_SCOPE", "openid profile email").strip()
                    or "openid profile email",
                    # Proxies as every other client here: egressproxy
                    # decides per request (always-direct hosts, NO_PROXY);
                    # httpx's own environment proxies would take precedence
                    # over the transport, so they are off.
                    "transport": _egress_transport(), "trust_env": False},
            )
            self._oauth = oauth
        return self._oauth

    async def authorize(self, request: Request):
        return await self.registry().artio.authorize_redirect(request, self.redirect_uri)

    async def authenticate(self, request: Request):
        """Returns (user, groups) from the token's claims."""
        # Provider errors may echo tokens, authorization codes, or client
        # secrets. They must not cross into an unauthenticated HTTP response.
        try:
            token = await self.registry().artio.authorize_access_token(request)
        except Exception:  # noqa: BLE001 - provider errors vary by issuer
            raise HTTPException(401, "sso exchange failed") from None
        userinfo = token.get("userinfo") or {}
        user = userinfo.get("email") or userinfo.get("preferred_username")
        if not user:
            raise HTTPException(401, "token carried no identity")
        claim = userinfo.get(_groups_claim())
        # Providers disagree about the shape: a list is usual, a single string
        # happens, and a space- or comma-separated string happens too. A claim
        # that is none of those yields no groups, which costs the admin role
        # and nothing else.
        if isinstance(claim, str):
            groups = tuple(part for part in re.split(r"[,\s]+", claim) if part)
        elif isinstance(claim, (list, tuple)):
            groups = tuple(str(g) for g in claim)
        else:
            groups = ()

        return user, groups


def _401(detail: str = "authentication required", mode: str = "basic") -> Response:
    from fastapi.responses import JSONResponse
    # X-ARTIO-AUTH tells a client WHY it was refused: basic means the browser
    # should prompt natively, oidc means the client should bounce to
    # /v1/auth/login rather than show an error.
    return JSONResponse({"detail": detail}, status_code=401,
                        headers={"WWW-Authenticate": "Basic",
                                 "X-ARTIO-AUTH": mode})



# ── which role a route needs ──────────────────────────────────────────────────
#
# Classified by route template and method, and classified *exhaustively*: a
# route that appears in neither set needs ADMIN. That default is the point.
# The failure this guards against is somebody adding an endpoint and not
# thinking about roles at all, and the two possible defaults fail in opposite
# directions — an unclassified route that anyone may call is a settings hole
# nobody notices, while an unclassified route only an administrator may call
# is an author saying "this button does not work". The second is a bug report;
# the first is an incident.
#
# test_authorization.py asserts the two sets together cover exactly what the
# application registers, so the default should never actually fire. It exists
# for the window between adding a route and running the tests.

# Changing these changes where every future pipeline reads from and writes to.
SETTINGS_ROUTES = frozenset({
    ("POST", "/v1/connections"),          # a new source database
    ("DELETE", "/v1/connections/{name}"),
    ("POST", "/v1/catalogs"),             # a new destination catalog
    ("DELETE", "/v1/catalogs/{name}"),
    ("PUT", "/v1/remote"),                # where published pipelines are committed
    ("DELETE", "/v1/remote"),
})

# Everything an author does, which is most of the product: discovering a
# source, classifying it, drafting a contract, checking data quality,
# publishing. Reading the settings is here too — an author has to choose a
# connection and a catalog to build a pipeline against, and cannot choose from
# a list they may not see. What they get is the names and shapes; the
# credentials behind them are references resolved at run time, never values
# this API returns.
AUTHORING_ROUTES = frozenset({
    ("GET", "/v1/connections"),
    ("GET", "/v1/connections/{name}/tables"),
    ("GET", "/v1/catalogs"),
    ("GET", "/v1/catalogs/{name}/browse"),
    ("GET", "/v1/remote"),
    ("GET", "/v1/drafts"),
    ("POST", "/v1/drafts/import"),
    ("GET", "/v1/drafts/{name}"),
    ("PUT", "/v1/drafts/{name}"),
    ("DELETE", "/v1/drafts/{name}"),
    ("GET", "/v1/drafts/{name}/contract"),
    ("GET", "/v1/drafts/{name}/mapping"),
    ("POST", "/v1/drafts/{name}/write"),
    ("POST", "/v1/drafts/{name}/publish"),
    ("POST", "/v1/drafts/{name}/acknowledge-downgrade"),
    # Onboarding a schema is authoring many pipelines at once: the same role.
    ("POST", "/v1/onboardings"),
    ("GET", "/v1/onboardings"),
    ("GET", "/v1/onboardings/{oid}"),
    ("DELETE", "/v1/onboardings/{oid}"),
    ("PUT", "/v1/onboardings/{oid}/tables/{table}"),
    ("POST", "/v1/onboardings/{oid}/generate"),
    # Handing confirmed pipelines to Orchestra and running them is part of
    # onboarding them; where Orchestra is stays a deployment setting (env).
    ("GET", "/v1/orchestra"),
    ("POST", "/v1/onboardings/{oid}/register"),
    ("POST", "/v1/onboardings/{oid}/run"),
    ("GET", "/v1/onboardings/{oid}/runs"),
    ("GET", "/v1/contracts/discover"),
    ("POST", "/v1/discoveries"),
    ("POST", "/v1/classifications"),
    ("GET", "/v1/dq/checks"),
    ("POST", "/v1/dq/suggest"),
    ("POST", "/v1/dq/validate"),
    ("GET", "/v1/flows"),
    ("GET", "/v1/source-kinds"),
    ("GET", "/v1/regions"),
    ("GET", "/v1/state"),
    ("GET", "/v1/licence"),
    ("GET", "/v1/fs/browse"),
    ("POST", "/v1/fs/choose-folder"),
    ("GET", "/v1/fs/choose-folder/{ticket}"),
    ("GET", "/v1/auth/me"),
    ("POST", "/v1/auth/logout"),
    # Operational and documentation surfaces. They already required
    # authentication; nothing about them is a setting.
    ("GET", "/metrics"),
    ("GET", "/docs"),
    ("GET", "/docs/oauth2-redirect"),
    ("GET", "/redoc"),
    ("GET", "/openapi.json"),
})

# Reachable without authenticating at all: probes, and the sign-in dance
# itself. A probe holds no credential and a login page cannot require one.
PUBLIC_PATHS = ("/v1/health", "/v1/live", "/v1/ready", "/v1/auth/login",
                "/v1/auth/callback")


def route_template(app, request: Request):
    """The registered path template this request matches, or None.

    Middleware runs before routing, so request.url.path is the concrete path —
    /v1/connections/warehouse, not /v1/connections/{name}. Asking the router
    which route matches is what turns one into the other, and matching on the
    template is what makes the tables above readable and checkable. Matching
    on the concrete path would mean regexes here and no way to assert that the
    classification covers the application.
    """
    for route in app.routes:
        matches = getattr(route, "matches", None)
        if matches is None:
            continue
        match, _ = matches(request.scope)
        if match.name != "NONE" and getattr(route, "path", None):
            return route.path

    return None


def required_role(app, request: Request) -> str:
    template = route_template(app, request)
    if template is None:
        # No route matched; this is a 404 the router is about to produce. Let
        # it, rather than answering 403 and telling an unauthenticated caller
        # which paths exist.
        return AUTHOR
    key = (request.method.upper(), template)
    if key in AUTHORING_ROUTES:
        return AUTHOR

    return ADMIN


# ── the loopback posture ──────────────────────────────────────────────────────

# The opt-out, named the way keyring names its equivalent
# (ARTIO_KEYRING_ACCEPT_UNREPLICATED_KEYS): a deployment may still choose to serve
# the network with no authentication — behind a mesh doing mTLS, say — but it
# has to say so in a string somebody can grep for, rather than by leaving a
# default alone.
_ACCEPT_NETWORK = "ARTIO_ACCEPT_UNAUTHENTICATED_NETWORK"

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
    """Install auth middleware per ARTIO_AUTH. Called from app.py at startup;
    installs nothing (and costs nothing) when ARTIO_AUTH is none."""
    mode = auth_mode()

    async def _authorized(request: Request, call_next, user: str, admin: bool):
        """Let an authenticated caller through, or refuse on role.

        The role is checked here, once, for every authenticated path into the
        application — a live session and a fresh Basic bind both arrive at
        this function. Putting it in one place is the same reasoning as the
        route table above: two copies of an authorization decision are two
        chances for them to disagree, and the one that disagrees quietly is
        always the permissive one.
        """
        request.state.user = user
        request.state.admin = admin
        if required_role(app, request) == ADMIN and not admin:
            wanted = admin_group()
            detail = (
                "changing settings requires membership of {!r}".format(wanted)
                if wanted else
                "changing settings requires membership of the admin group, and "
                "none is configured on this deployment. Set {} and restart".format(
                    ADMIN_GROUP_ENV)
            )

            return Response(detail, status_code=403,
                            headers={"X-ARTIO-ROLE": AUTHOR})

        return await call_next(request)

    @app.middleware("http")
    async def gate(request: Request, call_next):
        path = request.url.path
        # Hoisted above every mode, the default included: a probe cannot hold
        # a credential and cannot choose where it connects from, and health
        # was already exempt in the modes that authenticate.
        if path.startswith(PUBLIC_PATHS):
            return await call_next(request)
        if mode == "none":
            if _loopback(request) or _network_without_auth_accepted():
                # No directory to ask, and one person at the keyboard of the
                # machine the tool runs on. They installed it; they are the
                # administrator. Roles exist to divide a shared deployment,
                # and this mode is the un-shared one.
                request.state.user = ""
                request.state.admin = True
                return await call_next(request)
            # ARTIO_AUTH=none has always been described as the loopback
            # posture — in app.py's comment beside install(), and in the
            # security assessment's "do not expose ARTIO_AUTH=none as a shared
            # network service". Nothing enforced it, so the posture held only
            # for as long as everybody remembered it, and the way it stops
            # holding is a Dockerfile: a container binds 0.0.0.0 because that
            # is what a container does, and the default carries on meaning
            # "no authentication" while quietly ceasing to mean "loopback".
            #
            # What that serves is not a small thing. With no ARTIO_BROWSE_ROOTS
            # set, browse.roots() is the home directory and the working
            # directory, and this API lists and samples file contents inside
            # its roots. ~/.ssh, ~/.aws, ~/.kube and ~/.config/gcloud all live
            # under the first of those.
            #
            # So the rule is enforced where it was written down. A deployment
            # that wants to answer the network chooses an auth mode, which is
            # the decision the deployment note already asked for.
            return Response(
                "ARTIO_AUTH=none serves loopback only; this request came from "
                f"{_client_host(request) or 'an unknown address'}. Set ARTIO_AUTH "
                "to basic or oidc to serve the network, or "
                f"{_ACCEPT_NETWORK}=true to accept an unauthenticated one "
                "deliberately.",
                status_code=403, headers={"X-ARTIO-AUTH": mode})
        if (principal := current_principal(request)) is not None:
            user, admin = principal

            return await _authorized(request, call_next, user, admin)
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
                source = _client_host(request)
                delay = bind_delay(source, username)
                if delay:
                    # Before the bind, not after: the point is to slow what
                    # reaches the directory, and a delay applied afterwards
                    # would still have asked it the question.
                    await asyncio.sleep(delay)
                try:
                    ok, groups = _check_ldap(username, password)
                except RuntimeError as exc:
                    return Response(str(exc), status_code=500)
                if ok:
                    clear_bind_failures(source, username)
                    admin = is_admin(groups)
                    response = await _authorized(request, call_next, username, admin)
                    if response.status_code != 403:
                        issue_session(response, username, admin)
                    return response
                record_bind_failure(source, username)
                return _401("bad credentials", mode)
            return _401(mode=mode)
        return Response("authentication required; begin at /v1/auth/login",
                        status_code=401, headers={"X-ARTIO-AUTH": mode})

    @app.post("/v1/auth/logout", include_in_schema=False)
    def logout(request: Request, response: Response) -> dict:
        """End this session.

        The module docstring above has described this route since before it
        existed — "/v1/auth/logout clears it" — and it did not. So a session
        could not be ended: valid for twelve hours whatever happened to the
        person holding it.

        Roles made that sharper. The administrator flag is decided at sign-in
        and cached in the cookie, so removing somebody from the admin group
        left them an administrator until the cookie expired, with no way to
        cut it short.

        This ends one session. To end *every* session at once — the thing an
        incident actually needs — rotate ARTIO_SESSION_KEY and restart: every
        cookie then fails its signature. That is in docs/AUTHORIZATION.md
        rather than being an endpoint, because it is a deliberate act with a
        blast radius, not a button.
        """
        response.delete_cookie("artio_session")
        user = getattr(request.state, "user", "") or ""

        return {"signed_out": user, "auth_mode": mode}

    @app.get("/v1/auth/me", include_in_schema=False)
    def whoami(request: Request) -> dict:
        """Who the caller is and what they may do.

        The UI needs this to avoid showing settings a person cannot save. That
        is a courtesy, not a control: everything it describes is enforced by
        the gate above regardless of what any client believes, and a client
        that ignored this answer entirely would get the same 403s. A UI that
        hid the buttons without the server refusing the calls would be
        decoration.
        """
        return {
            "user": getattr(request.state, "user", "") or "",
            "admin": bool(getattr(request.state, "admin", False)),
            "auth_mode": mode,
            "admin_group_configured": bool(admin_group()),
        }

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
            response.set_cookie("artio_next", nxt, httponly=True,
                                samesite="lax", max_age=600)
            return response

        @app.get("/v1/auth/callback", include_in_schema=False)
        async def callback(request: Request):
            user, groups = await provider.authenticate(request)
            nxt = request.cookies.get("artio_next") or "/"
            if not nxt.startswith("/") or nxt.startswith("//"):
                nxt = "/"
            response = RedirectResponse(nxt, status_code=303)
            issue_session(response, user, is_admin(groups))
            return response
