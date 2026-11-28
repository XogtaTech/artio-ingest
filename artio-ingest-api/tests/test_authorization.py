"""Settings belong to the admin group; everyone else builds pipelines.

The enterprise shape this exists for: an administrator installs the API and
UI, points them at a directory, and decides which databases, catalogs and git
remote the tool may reach. Everybody else authenticates against the same
directory and builds pipelines against what the administrator set up.

Authentication alone does not express that. Before this, every authenticated
user could repoint the source database, because `request.state.user` was a
username and there were no roles at all — a directory told the API who you
were and nothing asked what you were allowed to do.

Admin membership comes from directory groups: memberOf read from the user's
own LDAP entry over the connection they authenticated on, or a claim in an
OIDC token. ARTIO_ADMIN_GROUP names the group.
"""

import importlib

import pytest
from fastapi.testclient import TestClient

from artio_ingest_api import auth as A


ADMIN_GROUP = "CN=artio-admins,OU=Groups,DC=corp,DC=example"


def _client(monkeypatch, *, groups=(), admin_group=ADMIN_GROUP, mode="basic"):
    monkeypatch.setenv("ARTIO_AUTH", mode)
    monkeypatch.setenv("ARTIO_SESSION_KEY", "k" * 48)
    if admin_group is None:
        monkeypatch.delenv("ARTIO_ADMIN_GROUP", raising=False)
    else:
        monkeypatch.setenv("ARTIO_ADMIN_GROUP", admin_group)
    monkeypatch.setattr(A, "_check_ldap", lambda u, p: (p == "right", tuple(groups)))

    from artio_ingest_api import app as app_module
    importlib.reload(app_module)

    return TestClient(app_module.app)


def as_user(client, username="alice"):
    return client, (username, "right")


SETTINGS_WRITE = ("POST", "/v1/connections")
AUTHORING_READ = ("GET", "/v1/drafts")


def call(client, method, path, auth=("alice", "right")):
    return client.request(method, path, auth=auth, json={})


# ── the split ─────────────────────────────────────────────────────────────────

def test_a_member_of_the_admin_group_may_change_settings(monkeypatch):
    client = _client(monkeypatch, groups=[ADMIN_GROUP])

    assert call(client, *SETTINGS_WRITE).status_code != 403


def test_someone_outside_the_admin_group_may_not(monkeypatch):
    client = _client(monkeypatch, groups=["CN=everyone,OU=Groups,DC=corp,DC=example"])

    response = call(client, *SETTINGS_WRITE)

    assert response.status_code == 403
    assert "artio-admins" in response.text


def test_someone_outside_the_admin_group_may_still_author(monkeypatch):
    """The positive half, and the whole point of the feature.

    A role split that refused non-admins everything would pass the test above
    and leave the product usable by one person. Authors must be able to do the
    work: list what exists, draft, and publish.
    """
    client = _client(monkeypatch, groups=["CN=everyone,OU=Groups,DC=corp,DC=example"])

    for method, path in (
        ("GET", "/v1/drafts"),
        ("GET", "/v1/connections"),   # choosing a source needs seeing the list
        ("GET", "/v1/catalogs"),
        ("GET", "/v1/remote"),        # knowing where a publish commits to
        ("GET", "/v1/flows"),
        ("GET", "/v1/state"),
    ):
        assert call(client, method, path).status_code != 403, (
            "%s %s was refused to an author" % (method, path))


def test_publishing_a_pipeline_is_an_author_action(monkeypatch):
    """"Generate and commit pipelines" is the sentence this implements.

    Publishing writes to the configured git remote. Choosing *which* remote is
    a setting; committing to it is the job.
    """
    client = _client(monkeypatch, groups=["CN=everyone,OU=Groups,DC=corp,DC=example"])

    assert A.required_role.__module__  # sanity: the helper exists
    assert ("POST", "/v1/drafts/{name}/publish") in A.AUTHORING_ROUTES
    assert ("PUT", "/v1/remote") in A.SETTINGS_ROUTES


# ── fail-closed ───────────────────────────────────────────────────────────────

def test_with_no_admin_group_configured_nobody_may_change_settings(monkeypatch):
    """An unset variable means nobody is an administrator, not everybody.

    This is the branch a well-meaning change alters first — "if no admin group
    is set, do not restrict anything, so development is not annoying" — and it
    is the branch that decides whether an enterprise deployment that forgot
    one line of configuration restricts settings or does not.
    """
    client = _client(monkeypatch, groups=[ADMIN_GROUP], admin_group=None)

    response = call(client, *SETTINGS_WRITE)

    assert response.status_code == 403
    assert "ARTIO_ADMIN_GROUP" in response.text, (
        "the refusal must name the variable, or it is unactionable")


def test_a_directory_that_returns_no_groups_grants_no_admin(monkeypatch):
    """OpenLDAP without the memberOf overlay, or an ACL that hides it.

    The safe direction is a user who cannot change settings, never one who
    unexpectedly can.
    """
    client = _client(monkeypatch, groups=[])

    assert call(client, *SETTINGS_WRITE).status_code == 403


# ── the session ───────────────────────────────────────────────────────────────

def test_the_role_is_in_the_signed_cookie_and_cannot_be_edited(monkeypatch):
    monkeypatch.setenv("ARTIO_SESSION_KEY", "k" * 48)
    sign, verify = A._signer()

    token = sign("alice", True)
    assert verify(token) == ("alice", True)

    # Flip the role character and the signature no longer matches.
    tampered = ("0" + token[1:]) if token[0] == "1" else ("1" + token[1:])
    assert verify(tampered) is None


def test_a_session_from_before_roles_is_rejected_not_reinterpreted(monkeypatch):
    """The subtle one.

    Old cookies carried a bare username. The role now lives in a leading "0"
    or "1", so reading an unprefixed payload as a username would promote every
    employee-number username beginning with 1: the session for "1234567" would
    become an administrator called "234567". Rejecting it costs a login.
    """
    monkeypatch.setenv("ARTIO_SESSION_KEY", "k" * 48)
    from itsdangerous import TimestampSigner

    legacy = TimestampSigner(A._session_key()).sign(b"1234567").decode()
    _, verify = A._signer()

    assert verify(legacy) is None


def test_a_username_starting_with_a_digit_survives_a_round_trip(monkeypatch):
    """And the ordinary case that motivated it still works."""
    monkeypatch.setenv("ARTIO_SESSION_KEY", "k" * 48)
    sign, verify = A._signer()

    assert verify(sign("1234567", False)) == ("1234567", False)
    assert verify(sign("0987654", True)) == ("0987654", True)


# ── group matching ────────────────────────────────────────────────────────────

@pytest.mark.parametrize("held", [
    ADMIN_GROUP,
    ADMIN_GROUP.lower(),
    "CN=artio-admins, OU=Groups, DC=corp, DC=example",   # spaces after commas
    "  " + ADMIN_GROUP + "  ",
])
def test_a_dn_matches_however_the_directory_spaced_it(monkeypatch, held):
    monkeypatch.setenv("ARTIO_ADMIN_GROUP", ADMIN_GROUP)

    assert A.is_admin([held])


@pytest.mark.parametrize("held", [
    "CN=artio-admin,OU=Groups,DC=corp,DC=example",       # singular
    "CN=artio-admins,OU=Other,DC=corp,DC=example",
    "artio-admins",
])
def test_a_nearly_matching_dn_does_not_match(monkeypatch, held):
    monkeypatch.setenv("ARTIO_ADMIN_GROUP", ADMIN_GROUP)

    assert not A.is_admin([held])


# ── the classification cannot rot ─────────────────────────────────────────────

def test_every_route_is_classified(monkeypatch):
    """Read out of the application, so a route added later is covered.

    The tables in auth.py are the authorization policy, and a policy that has
    to be kept in step with the router by hand drifts the first time somebody
    is in a hurry. An unclassified route defaults to admin, which fails in the
    direction of a bug report rather than an incident — but it should never
    happen, and this is what says so.
    """
    client = _client(monkeypatch, groups=[ADMIN_GROUP])
    app = client.app

    registered = set()
    for route in app.routes:
        methods = getattr(route, "methods", None)
        path = getattr(route, "path", None)
        if not methods or not path:
            continue
        for method in methods - {"HEAD", "OPTIONS"}:
            registered.add((method, path))

    classified = A.SETTINGS_ROUTES | A.AUTHORING_ROUTES
    public = {(m, p) for (m, p) in registered
              if p.startswith(A.PUBLIC_PATHS)}

    unclassified = registered - classified - public
    assert not unclassified, (
        "these routes are in neither SETTINGS_ROUTES nor AUTHORING_ROUTES and "
        "so default to admin-only: %s" % sorted(unclassified))

    stale = classified - registered
    assert not stale, (
        "these are classified but no longer registered, so the policy is "
        "describing an application that no longer exists: %s" % sorted(stale))


def test_settings_and_authoring_do_not_overlap():
    """Two answers for one route is one answer too many."""
    assert not (A.SETTINGS_ROUTES & A.AUTHORING_ROUTES)


def test_every_settings_route_actually_refuses_an_author(monkeypatch):
    """Not a table read back to itself: each one is called and must refuse."""
    client = _client(monkeypatch, groups=["CN=everyone,OU=Groups,DC=corp,DC=example"])

    for method, path in sorted(A.SETTINGS_ROUTES):
        concrete = path.replace("{name}", "anything")
        response = call(client, method, concrete)
        assert response.status_code == 403, (
            "%s %s answered %d to an author" % (method, concrete, response.status_code))


# ── the local posture is unchanged ────────────────────────────────────────────

def test_the_single_user_loopback_mode_still_administers_itself(monkeypatch):
    """ARTIO_AUTH=none is one person at their own machine.

    There is no directory to ask and nobody to be separated from. Roles divide
    a shared deployment; this is the un-shared one, and requiring an admin
    group here would lock the local user out of their own installation.
    """
    monkeypatch.setenv("ARTIO_AUTH", "none")
    monkeypatch.setenv("ARTIO_ACCEPT_UNAUTHENTICATED_NETWORK", "true")
    from artio_ingest_api import app as app_module
    importlib.reload(app_module)
    client = TestClient(app_module.app)

    assert client.get("/v1/auth/me").json()["admin"] is True


def test_whoami_reports_the_role_for_the_ui(monkeypatch):
    client = _client(monkeypatch, groups=[ADMIN_GROUP])

    body = client.get("/v1/auth/me", auth=("alice", "right")).json()

    assert body["user"] == "alice"
    assert body["admin"] is True
    assert body["admin_group_configured"] is True


def test_an_unclassified_route_requires_admin(monkeypatch):
    """The default that test_every_route_is_classified stops from ever firing.

    Those two tests are a pair and neither is sufficient alone. The other one
    asserts the tables cover the application, so in a healthy tree the default
    is unreachable and nothing exercises it — flipping it from admin to author
    changed no test result at all until this existed. But the default is
    exactly what protects the window between somebody adding a route and
    somebody running the tests, and in that window the two possible defaults
    fail in opposite directions: an unclassified route anyone may call is a
    settings hole nobody notices, an unclassified route only an administrator
    may call is a button that does not work.

    So this builds a route the tables have never heard of and asks what it
    needs, which is the only way to see the default at all.
    """
    from fastapi import FastAPI
    from starlette.requests import Request

    app = FastAPI()

    @app.post("/v1/a-route-invented-after-the-policy-was-written")
    def invented() -> dict:
        return {}

    scope = {
        "type": "http",
        "method": "POST",
        "path": "/v1/a-route-invented-after-the-policy-was-written",
        "root_path": "",
        "headers": [],
        "query_string": b"",
    }

    assert A.required_role(app, Request(scope)) == A.ADMIN


def test_a_path_matching_no_route_is_left_to_the_router(monkeypatch):
    """A 404 stays a 404.

    Answering 403 for a path that does not exist would tell an unauthenticated
    caller which paths do, one probe at a time.
    """
    from fastapi import FastAPI
    from starlette.requests import Request

    app = FastAPI()
    scope = {
        "type": "http", "method": "GET", "path": "/v1/nothing-here",
        "root_path": "", "headers": [], "query_string": b"",
    }

    assert A.required_role(app, Request(scope)) == A.AUTHOR
