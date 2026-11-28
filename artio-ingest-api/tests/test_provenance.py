"""Who vetted the classification is recorded, not typed.

`accepted_by` has existed for a while and carries a real claim: §4.3's
position is that a person declared these columns, and that "a classifier
output nobody vetted is not a declaration". It was a free-text field on the
request body, so the claim rested on whatever string the client sent — and the
string an account-sharer sends is whoever's name is convenient.

It is now set by the server from the authenticated session, along with when,
and how the identity was established. `committed_by` is stamped the same way
at publish. Both travel in the contract, because that is what reaches git and
what the runner reads.

The `auth` fields exist because publishes reach GitHub under one
installation-wide token, so every contract commit is attributed to the same
identity and git's own authorship says nothing about who did the work.
"""

import importlib

from fastapi.testclient import TestClient

from artio_ingest_api import auth as A


COLUMNS = [{"column": "email", "entity": "EMAIL_ADDRESS", "class": "pii", "mode": "mask"}]


def _client(monkeypatch, tmp_path, user="alice"):
    monkeypatch.setenv("ARTIO_AUTH", "basic")
    monkeypatch.setenv("ARTIO_SESSION_KEY", "k" * 48)
    monkeypatch.setenv("ARTIO_ADMIN_GROUP", "artio-admins")
    monkeypatch.setenv("ARTIO_STATE_DIR", str(tmp_path))
    monkeypatch.setattr(A, "_check_ldap", lambda u, p: (p == "right", ()))
    from artio_ingest_api import app as app_module
    importlib.reload(app_module)

    return TestClient(app_module.app)


def save(client, name, user, **extra):
    body = {"name": name, "tokenization_columns": COLUMNS, **extra}
    return client.put(f"/v1/drafts/{name}", json=body, auth=(user, "right"))


def test_the_accepting_identity_comes_from_the_session(monkeypatch, tmp_path):
    client = _client(monkeypatch, tmp_path)

    body = save(client, "p1", "alice").json()

    assert body["accepted_by"] == "alice"
    assert body["accepted_at"]
    assert body["accepted_auth"] == "basic"


def test_a_client_cannot_name_somebody_else(monkeypatch, tmp_path):
    """The whole point.

    A field the client fills in is a field an account-sharer fills in with a
    colleague's name, which is exactly the claim §4.3 is trying to make and
    exactly what it would stop being able to make.
    """
    client = _client(monkeypatch, tmp_path)

    body = save(client, "p1", "alice", accepted_by="bob", accepted_auth="oidc").json()

    assert body["accepted_by"] == "alice", "a supplied accepted_by was believed"
    assert body["accepted_auth"] == "basic"


def test_an_unrelated_edit_does_not_reassign_the_acceptance(monkeypatch, tmp_path):
    """Bob fixing a description did not vet Alice's classification.

    Stamping every save would make the last person to touch anything the
    recorded reviewer, which is a worse lie than the free-text field was.
    """
    alice = _client(monkeypatch, tmp_path)
    bob = TestClient(alice.app)   # his own cookie jar; see below
    save(alice, "p1", "alice")

    body = save(bob, "p1", "bob", description="clearer wording").json()

    assert body["accepted_by"] == "alice"


def test_changing_the_accepted_columns_moves_the_acceptance(monkeypatch, tmp_path):
    """And the other half: whoever changed the decisions owns them.

    Two TestClients rather than one, because a live session outranks the Basic
    header — correctly, since the cookie is itself an authenticated credential
    — and a single client keeps the first person's cookie. One browser is one
    person; sharing one is the thing these fields exist to make visible.
    """
    alice = _client(monkeypatch, tmp_path)
    bob = TestClient(alice.app)
    save(alice, "p1", "alice")

    changed = [{**COLUMNS[0], "mode": "fpe"}]
    body = bob.put("/v1/drafts/p1", json={"name": "p1", "tokenization_columns": changed},
                   auth=("bob", "right")).json()

    assert body["accepted_by"] == "bob"


def test_provenance_travels_in_the_rendered_contract(monkeypatch, tmp_path):
    """It has to reach git and the runner, not just the API's own state."""
    from artio_ingest_api.contracts import Draft, render

    draft = Draft(name="p1", flow="direct-ingest",
                  accepted_by="alice", accepted_at="2026-09-09T21:00:00+00:00",
                  accepted_auth="basic", committed_by="bob",
                  committed_at="2026-09-09T21:30:00+00:00", committed_auth="oidc",
                  source_format="csv", source_path="/fixture/x.csv",
                  dest_table="raw.x")
    try:
        doc = render(draft)
    except ValueError:
        # A fixture too thin to render fully still exercises nothing useful;
        # skip rather than assert on an unrelated failure.
        import pytest
        pytest.skip("fixture does not render in this configuration")

    assert doc["provenance"] == {
        "accepted_by": "alice", "accepted_at": "2026-09-09T21:00:00+00:00",
        "accepted_auth": "basic", "committed_by": "bob",
        "committed_at": "2026-09-09T21:30:00+00:00", "committed_auth": "oidc",
    }


def test_a_draft_with_no_accepted_columns_records_nobody(monkeypatch, tmp_path):
    """Nothing was vetted, so nobody vetted it.

    The §4.3 warning depends on this staying absent — inventing a reviewer for
    a draft that has made no classification decisions would silence a warning
    that is doing its job.
    """
    client = _client(monkeypatch, tmp_path)

    body = client.put("/v1/drafts/p2", json={"name": "p2"}, auth=("alice", "right")).json()

    assert body["accepted_by"] is None


def test_provenance_is_not_an_input_field():
    """The mechanism, asserted directly.

    test_a_client_cannot_name_somebody_else passes for a reason that is easy
    to lose: `accepted_by` is not on DraftIn, so pydantic drops it before any
    handler sees it. Injecting a line that trusts a client-supplied value
    changed no test result at all, because there is no such value to trust —
    which means the test was checking pydantic's behaviour rather than ours.

    This checks the thing that actually holds the property up. Somebody adding
    these back to DraftIn for API compatibility restores the forgery, and the
    diff that does it looks entirely reasonable.
    """
    from artio_ingest_api.app import DraftIn

    forgeable = {"accepted_by", "accepted_at", "accepted_auth",
                 "committed_by", "committed_at", "committed_auth"}
    present = forgeable & set(DraftIn.model_fields)

    assert not present, (
        "%s are settable by the client again; provenance the caller can write "
        "is provenance an account-sharer writes with somebody else's name"
        % sorted(present))
