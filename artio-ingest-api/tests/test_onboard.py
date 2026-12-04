"""Onboarding a schema: what is proposed from what, and what a review may do.

The proposals are the claim the feature makes — "know your data and the rest
is generated" — so each rule is pinned here: keys only from the catalog, a
delta only from a column that says a row changed, and the load following from
the two. Then the review: an edit after a confirmation takes it away, a table
cannot be confirmed into a contract artio-run would refuse, and the draft a
confirmed table becomes is the one the Classify screen would have produced.
"""

import pytest

from artio_ingest_api import onboard as O
from artio_ingest_api.app import DraftIn


FIELDS = [
    {"name": "CUSTOMER_ID", "type": "number", "nullable": False},
    {"name": "EMAIL", "type": "varchar2", "nullable": True},
    {"name": "DOB", "type": "date", "nullable": True},
    {"name": "CREATED_AT", "type": "timestamp(6)", "nullable": False},
    {"name": "UPDATED_TS", "type": "timestamp(6)", "nullable": False},
]


def test_primary_key_is_proposed():
    k = O.propose_keys({"primary_key": ["CUSTOMER_ID"], "unique": [["EMAIL"]]}, {})
    assert k["proposed"] == ["CUSTOMER_ID"] and k["basis"] == "primary key"
    assert k["alternatives"] == [["EMAIL"]]


def test_unique_not_null_stands_in_for_a_missing_primary_key():
    k = O.propose_keys({"primary_key": [], "unique": [["A", "B"]]}, {"A": False, "B": False})
    assert k["proposed"] == ["A", "B"]


def test_nullable_unique_is_offered_not_proposed():
    k = O.propose_keys({"primary_key": [], "unique": [["EMAIL"]]}, {"EMAIL": True})
    assert k["proposed"] == [] and k["alternatives"] == [["EMAIL"]]


def test_unreadable_catalog_is_unknown_not_none():
    assert O.propose_keys(None, {})["basis"] == "unknown"


def test_delta_prefers_a_last_changed_time_over_created_and_dob():
    d = O.propose_delta(FIELDS, {"identity": []})
    assert d["proposed"] == "UPDATED_TS"
    names = [c["column"] for c in d["candidates"]]
    assert names[:2] == ["UPDATED_TS", "CREATED_AT"]
    # A date of birth is a time column, listed last and never proposed.
    assert names[-1] == "DOB"


def test_rowversion_is_listed_but_never_proposed_and_blocks_if_chosen():
    # Its value is binary; a watermark is bound as text or a timestamp, so a
    # pipeline on it would fail on its first incremental run.
    d = O.propose_delta(FIELDS + [{"name": "RV", "type": "timestamp"}], {"rowversion": ["RV"]})
    assert d["proposed"] == "UPDATED_TS"
    assert any(c["column"] == "RV" and c.get("rowversion") for c in d["candidates"])
    t = O.propose_table("S.T", FIELDS + [{"name": "RV", "type": "timestamp"}], [],
                        {"primary_key": ["CUSTOMER_ID"], "rowversion": ["RV"]}, {}, 10, [])
    O.apply_review(t, ["CUSTOMER_ID"], "RV", "upsert", None)
    assert any("rowversion" in b for b in O.blocking(t))


def test_created_time_alone_is_not_proposed():
    d = O.propose_delta([f for f in FIELDS if f["name"] != "UPDATED_TS"], {})
    assert d["proposed"] is None and d["candidates"][0]["column"] == "CREATED_AT"


def test_a_name_without_a_time_type_is_not_a_candidate():
    d = O.propose_delta([{"name": "LAST_UPDATED_BY", "type": "varchar"}], {})
    assert d["candidates"] == []


@pytest.mark.parametrize("keys,delta,mode", [
    (["ID"], "UPDATED_TS", "upsert"),
    (["ID"], None, "snapshot"),
    ([], "CREATED_AT", "append"),
    ([], None, "snapshot"),
])
def test_load_follows_keys_and_delta(keys, delta, mode):
    assert O.propose_load(keys, delta) == mode


CLASSIFIED = [
    {"column": "EMAIL", "class": "pii", "mode": "pseudonymize", "basis": "both"},
    {"column": "DOB", "class": "pii", "mode": "encrypt", "basis": "values"},
    {"column": "CREATED_AT", "class": None, "mode": None},
]


def _table(keys=None):
    return O.propose_table(
        "KYC.CUSTOMER", FIELDS, CLASSIFIED,
        {"primary_key": ["CUSTOMER_ID"], "unique": []} if keys is None else keys,
        {"name_prefix": "kyc-", "namespace": "raw", "subject_type": "customer",
         "catalog": "bank-lake"}, 200, [])


def test_proposed_table_shape():
    t = _table()
    assert t["name"] == "kyc-customer" and t["dest_table"] == "raw.customer"
    assert t["decision"]["load_mode"] == "upsert"
    cols = {c["name"]: c for c in t["decision"]["columns"]}
    assert set(cols) == {"EMAIL", "DOB"}
    assert cols["DOB"]["subject_column"] == "CUSTOMER_ID"
    assert cols["EMAIL"]["tweak_scope"] == "dataset"
    assert O.blocking(t) == []


def test_encrypt_without_a_single_key_blocks_until_one_is_named():
    t = _table(keys={"primary_key": [], "unique": []})
    assert t["decision"]["load_mode"] == "append"  # UPDATED_TS, no key
    assert any("subject column" in b for b in O.blocking(t))
    O.apply_review(t, ["CUSTOMER_ID"], "UPDATED_TS", None, None)
    assert t["decision"]["load_mode"] == "upsert"
    assert O.blocking(t) == []


def test_upsert_without_keys_cannot_be_confirmed():
    t = _table()
    O.apply_review(t, [], "UPDATED_TS", "upsert", None)
    assert "an upsert needs keys" in O.blocking(t)


def test_unknown_column_is_refused():
    with pytest.raises(ValueError):
        O.apply_review(_table(), ["NOPE"], None, None, None)


def test_an_edit_after_confirming_takes_the_confirmation_away():
    t = _table()
    t["status"], t["confirmed_by"] = "confirmed", "ana"
    O.apply_review(t, ["CUSTOMER_ID"], "UPDATED_TS", "upsert", None)  # no change
    assert t["status"] == "confirmed"
    O.apply_review(t, ["CUSTOMER_ID"], None, None, None)  # delta dropped
    assert t["status"] == "proposed" and t["confirmed_by"] is None
    assert t["decision"]["load_mode"] == "snapshot"


def test_draft_for_upsert_and_snapshot():
    t = _table()
    d = DraftIn(**O.draft_fields(t, {"catalog": "bank-lake", "landed_prefix": "s3://w/landed"}, "kyc"))
    assert d.load_mode == "upsert" and d.load_keys == ["CUSTOMER_ID"]
    assert d.watermark_column == "UPDATED_TS" and d.landed_prefix == "s3://w/landed/customer/"
    O.apply_review(t, ["CUSTOMER_ID"], None, None, None)
    d = DraftIn(**O.draft_fields(t, {}, "kyc"))
    assert d.load_mode == "snapshot" and d.partition_by == "business_date"
    assert d.watermark_column is None and d.load_keys == []
    assert d.added_columns[0]["value"] == "${run.business_date}"


def test_store_round_trip(tmp_path):
    s = O.OnboardingStore(tmp_path / "ob")
    ob = O.Onboarding(id=O.new_id(), connection="c", schema="S", regions=[], defaults={},
                      created_at=O._now(), tables=[_table()])
    s.put(ob)
    s.update_table(ob.id, "KYC.CUSTOMER", lambda t: t.update(status="confirmed"))
    assert s.get(ob.id).tables[0]["status"] == "confirmed"
    assert s.get("../etc/passwd") is None
    assert [o.id for o in s.all()] == [ob.id]
    assert s.delete(ob.id) and s.get(ob.id) is None


def test_delta_column_cannot_be_protected():
    t = _table()
    cols = t["decision"]["columns"] + [{"name": "UPDATED_TS", "class": "pii", "mode": "fpe",
                                        "tweak_scope": "column"}]
    O.apply_review(t, ["CUSTOMER_ID"], "UPDATED_TS", "upsert", cols)
    assert any("delta column" in b for b in O.blocking(t))


def test_merge_key_must_keep_equal_values_equal():
    t = _table()
    cols = t["decision"]["columns"] + [{"name": "CUSTOMER_ID", "class": "pii", "mode": "mask",
                                        "mask_keep_last": 4}]
    O.apply_review(t, ["CUSTOMER_ID"], "UPDATED_TS", "upsert", cols)
    assert any("merge key" in b for b in O.blocking(t))
    cols[-1] = {"name": "CUSTOMER_ID", "class": "pii", "mode": "pseudonymize", "tweak_scope": "dataset"}
    O.apply_review(t, ["CUSTOMER_ID"], "UPDATED_TS", "upsert", cols)
    assert not any("merge key" in b for b in O.blocking(t))


def test_unlicensed_card_number_becomes_fpe_and_needs_acknowledging():
    cols = O.default_decisions([{"column": "PAN", "class": "pci", "mode": "vault-token"}], ["ID"], "x")
    assert cols[0]["mode"] == "fpe" and cols[0]["tweak_scope"] == "column"
    assert O.default_decisions([{"column": "PAN", "class": "pci", "mode": "vault-token"}],
                               ["ID"], "x", licensed=True)[0]["mode"] == "vault-token"
    t = O.propose_table("S.CARDS", [{"name": "ID", "type": "int", "nullable": False},
                                    {"name": "PAN", "type": "text"}],
                        [{"column": "PAN", "class": "pci", "mode": "vault-token"}],
                        {"primary_key": ["ID"]}, {}, 10, [])
    assert any("PCI" in b for b in O.blocking(t))
    O.acknowledge(t, ["PAN"], "ana")
    assert O.blocking(t) == []
    # Changing the mode takes the acknowledgement with it.
    pan = dict(t["decision"]["columns"][0], mode="mask")
    O.apply_review(t, ["ID"], None, None, [pan])
    assert "acknowledged_by" not in t["decision"]["columns"][0]


def test_vault_token_on_values_that_are_not_bare_card_numbers_blocks():
    rows = [{"PAN": "4111 1111 1111 0001", "OK": "4111111111110001"}]
    assert O.not_card_numbers(rows, ["PAN", "OK"]) == ["PAN"]
    t = O.propose_table("S.CARDS", [{"name": "ID", "type": "int", "nullable": False},
                                    {"name": "PAN", "type": "text"}],
                        [{"column": "PAN", "class": "pci", "mode": "vault-token"}],
                        {"primary_key": ["ID"]}, {}, 1, [], licensed=True, rows=rows)
    assert any("13-19 bare digits" in b for b in O.blocking(t))
    assert "4111" not in str(t)  # the values themselves are never kept


def test_catalog_not_null_overrides_the_drivers_nullable_flag():
    fields = [{"name": "updated_at", "type": "timestamp", "nullable": True},
              {"name": "email", "type": "text", "nullable": True}]
    d = O.propose_delta(fields, {"not_null": ["updated_at"]})
    assert "nullable" not in d["candidates"][0]["basis"]
    k = O.propose_keys({"primary_key": [], "unique": [["email"]]},
                       O.column_nullability(fields, {"not_null": ["email"]}))
    assert k["proposed"] == ["email"]


def test_text_timestamps_in_iso_form_can_be_the_delta():
    fields = [{"name": "updated_ts", "type": "VARCHAR(19)"}, {"name": "dob", "type": "varchar"},
              {"name": "note_ts", "type": "varchar"}]
    rows = [{"updated_ts": "2026-09-01 10:00:00", "dob": "03/12/1980", "note_ts": "2026-09-01"},
            {"updated_ts": "2026-09-02 11:30:00", "dob": "04/01/1990", "note_ts": "soon"}]
    iso = O.iso_text_columns(rows, fields)
    assert iso == {"updated_ts"}
    d = O.propose_delta(fields, {}, iso)
    assert d["proposed"] == "updated_ts" and "ISO" in d["basis"]
    assert O.propose_delta(fields, {}, set())["proposed"] is None


def test_an_acknowledgement_cannot_be_sent_in_by_the_client():
    t = O.propose_table("S.CARDS", [{"name": "ID", "type": "int", "nullable": False},
                                    {"name": "PAN", "type": "text"}],
                        [{"column": "PAN", "class": "pci", "mode": "vault-token"}],
                        {"primary_key": ["ID"]}, {}, 10, [])
    forged = dict(t["decision"]["columns"][0], downgraded_from="vault-token",
                  downgrade_reason="x", descoping="x", acknowledged_by="cfo",
                  acknowledged_at="2026-01-01T00:00:00Z")
    O.apply_review(t, ["ID"], None, None, [forged])
    assert "acknowledged_by" not in t["decision"]["columns"][0]
    assert any("PCI" in b for b in O.blocking(t))
    # A real acknowledgement survives the same column being sent back, and
    # keeps its own author whatever the client claims.
    O.acknowledge(t, ["PAN"], "ana")
    O.apply_review(t, ["ID"], None, None, [forged])
    assert t["decision"]["columns"][0]["acknowledged_by"] == "ana"
    assert O.blocking(t) == []


def test_iso_text_in_mixed_forms_is_not_a_watermark():
    fields = [{"name": "U", "type": "text"}]
    same = [{"U": "2026-12-28T01:00:00"}, {"U": "2026-12-28T23:00:00"}]
    mixed = [{"U": "2026-12-28 23:00:00"}, {"U": "2026-12-28T01:00:00"}]
    assert O.iso_text_columns(same, fields) == {"U"}
    assert O.iso_text_columns(mixed, fields) == set()


@pytest.mark.parametrize("prefix", ["../../tmp/x-", "a/b-", "Kyc-", "a b-", "-x"])
def test_a_prefix_outside_the_name_alphabet_is_refused(prefix):
    with pytest.raises(ValueError):
        O.draft_name(prefix, "KYC.CUSTOMER")


def test_a_restart_fails_what_was_left_proposing(tmp_path):
    s = O.OnboardingStore(tmp_path / "ob")
    ob = O.Onboarding(id=O.new_id(), connection="c", schema="S", regions=[], defaults={},
                      created_at=O._now(), status="proposing",
                      tables=[_table(), {"table": "KYC.OTHER", "status": "proposing",
                                         "name": "other", "dest_table": "raw.other"}])
    s.put(ob)
    assert s.recover_interrupted() == 1
    got = s.get(ob.id)
    assert got.status == "failed" and "restart" in got.detail
    assert [t["status"] for t in got.tables] == ["proposed", "failed"]
    assert s.recover_interrupted() == 0


# ── through the API ──────────────────────────────────────────────────────────

class _Drafts(dict):
    def get(self, name):
        return dict.get(self, name)

    def put(self, d):
        self[d.name] = d


@pytest.fixture
def api(tmp_path, monkeypatch):
    from fastapi.testclient import TestClient
    from artio_ingest_api import app as A
    monkeypatch.setattr(A, "ONBOARDINGS", O.OnboardingStore(tmp_path / "ob"))
    monkeypatch.setattr(A, "DRAFTS", _Drafts())
    return A, TestClient(A.app)


def _confirmed(A, *names):
    tables = []
    for n in names:
        t = O.propose_table(n, FIELDS, CLASSIFIED, {"primary_key": ["CUSTOMER_ID"], "unique": []},
                            {"namespace": "raw", "subject_type": "customer",
                             "catalog": "bank-lake"}, 10, [])
        t["status"] = "confirmed"
        tables.append(t)
    ob = O.Onboarding(id=O.new_id(), connection="c", schema="S", regions=[],
                      defaults={"namespace": "raw", "catalog": "bank-lake",
                                "subject_type": "customer"},
                      created_at=O._now(), status="ready", tables=tables)
    A.ONBOARDINGS.put(ob)
    return ob


def test_one_table_that_will_not_render_does_not_stop_the_rest(api, monkeypatch):
    from fastapi import HTTPException
    A, client = api
    ob = _confirmed(A, "S.A", "S.B", "S.C")

    def render(name):
        if name == "b":
            raise HTTPException(400, "render refused b")
        return {"validation": {"ok": True}, "warnings": []}
    monkeypatch.setattr(A, "render_contract", render)
    r = client.post(f"/v1/onboardings/{ob.id}/generate", json={})
    assert r.status_code == 200, r.text
    by = {x["table"]: x for x in r.json()["results"]}
    assert by["S.A"]["ok"] and by["S.C"]["ok"] and not by["S.B"]["ok"]
    status = {t["table"]: t["status"] for t in A.ONBOARDINGS.get(ob.id).tables}
    assert status == {"S.A": "generated", "S.B": "confirmed", "S.C": "generated"}


def test_a_table_reopened_while_generating_is_not_marked_generated(api, monkeypatch):
    A, client = api
    ob = _confirmed(A, "S.A")

    def render(name):
        # A reviewer's edit lands between the read and the mark.
        A.ONBOARDINGS.update_table(ob.id, "S.A", lambda t: t.update(status="proposed"))
        return {"validation": {"ok": True}, "warnings": []}
    monkeypatch.setattr(A, "render_contract", render)
    client.post(f"/v1/onboardings/{ob.id}/generate", json={})
    assert A.ONBOARDINGS.get(ob.id).tables[0]["status"] == "proposed"


def test_a_prefix_that_is_not_a_name_is_refused_at_the_door(api):
    _, client = api
    r = client.post("/v1/onboardings", json={"connection": "c", "schema": "S",
                                              "name_prefix": "../../tmp/x-"})
    assert r.status_code == 422
