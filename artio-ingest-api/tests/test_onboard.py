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


def test_rowversion_beats_everything():
    d = O.propose_delta(FIELDS + [{"name": "RV", "type": "timestamp"}], {"rowversion": ["RV"]})
    assert d["proposed"] == "RV"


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
