"""scd2 is not a load mode here, because it is not one in the engine.

artio-load has no scd2 mode. contract.go refuses `load.mode: scd2` at author
time rather than at the ingest step, and the Contract page stopped offering it.
The API was the one surface still accepting it: load_mode was a free string
passed straight through, so a draft saved with mode scd2 rendered a contract
that could only ever be refused.

The history block is a different thing and stays. The engine accepts
`load.scd2` on an upsert, defaults its columns and validates its column
references — dropping it would reintroduce the round-trip bug that rendering
it only under the mode of the same name caused.
"""
import pydantic
import pytest

from artio_ingest_api.app import DraftIn
from artio_ingest_api.contracts import Draft, import_contract, render, to_yaml


def upsert_draft(**over):
    base = dict(
        name="claims",
        flow="ingest-only",
        source_format="csv",
        source_path="/data/claims.csv",
        fields=[{"name": "claim_id", "type": "string", "nullable": True},
                {"name": "updated_at", "type": "timestamp", "nullable": True},
                {"name": "amount", "type": "double", "nullable": True}],
        dest_table="raw.claims",
        catalog_provider="rest",
        catalog_uri="http://localhost:8181",
        load_mode="upsert",
        load_keys=["claim_id"],
        landed_prefix="file:///landed",
    )
    base.update(over)
    return Draft(**base)


def test_scd2_is_not_an_accepted_mode():
    with pytest.raises(pydantic.ValidationError) as caught:
        DraftIn(name="claims", load_mode="scd2")
    assert caught.value.errors()[0]["loc"] == ("load_mode",)


@pytest.mark.parametrize("mode", ["append", "upsert"])
def test_the_modes_the_engine_implements_are_accepted(mode):
    assert DraftIn(name="claims", load_mode=mode).load_mode == mode


def test_an_upsert_still_carries_the_history_block():
    doc = render(upsert_draft(scd2_effective_from="updated_at",
                              scd2_track_columns=["amount"]))
    block = doc["destination"]["load"].get("scd2")
    assert block == {"effective_from": "updated_at",
                     "track_columns": ["amount"]}, (
        "the engine accepts load.scd2 on an upsert; dropping it here loses it "
        "silently on every save")


def test_the_history_block_survives_a_round_trip(tmp_path, monkeypatch):
    """Opening an upsert that keeps history has to give it back. Rendering the
    block only under the mode of the same name is exactly how it was lost
    before, and losing it on import loses it again on the next save."""
    monkeypatch.setenv("ARTIO_BROWSE_ROOTS", str(tmp_path))
    doc = render(upsert_draft(scd2_effective_from="updated_at",
                              scd2_track_columns=["amount"],
                              scd2_current_flag_column="IS_CURRENT"))
    path = tmp_path / "contract.yaml"
    path.write_text(to_yaml(doc))
    back, _notes = import_contract(str(path), name="round-trip")
    assert back.load_mode == "upsert"
    assert back.scd2_effective_from == "updated_at"
    assert back.scd2_track_columns == ["amount"]
    assert back.scd2_current_flag_column == "IS_CURRENT"


def test_an_append_does_not_emit_a_history_block():
    doc = render(upsert_draft(load_mode="append", load_keys=[],
                              scd2_effective_from="updated_at"))
    assert "scd2" not in doc["destination"]["load"]
