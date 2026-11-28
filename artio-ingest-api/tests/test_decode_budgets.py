"""The three budgets measured against a 50M-record mainframe extract.

decode_workers divides the file, batch_rows sets the unit every later stage
works in, and vault_window sets how many values ride in one tokenize request —
which is one transaction at the vault, and so one synchronous replication round
trip.

They are here for the same reason shard_bytes is: a budget authored in the UI,
accepted by the API and then dropped on the way to the contract is worse than no
setting at all, because the author believes the host is protected and nothing
enforces it. These three are the ones with numbers behind them, so losing them
silently costs a run four times longer than it needed to be.
"""
from artio_ingest_api.contracts import Draft, render
from artio_ingest_api.app import DraftIn


def unload_draft(**kw):
    return Draft(
        name="card_txn",
        flow="direct-ingest",
        source_format="copybook",
        source_path="/data/cust.dat",
        copybook="/data/cust.cpy",
        code_page="cp037",
        encoding="ebcdic",
        fields=[{"name": "card_number", "type": "string", "nullable": False}],
        tokenization_columns=[
            {"name": "card_number", "class": "pci", "mode": "vault-token"},
        ],
        dest_table="raw.card_txn",
        catalog_provider="rest",
        catalog_uri="http://localhost:8181",
        load_mode="append",
        landed_prefix="file:///landed",
        **kw,
    )


def test_decode_budgets_reach_the_contract():
    doc = render(unload_draft(decode_workers=8, batch_rows=32768,
                              vault_window=25000))
    extract = doc["extract"]
    assert extract["decode_workers"] == 8
    assert extract["batch_rows"] == 32768
    assert extract["vault_window"] == 25000


def test_unset_decode_budgets_are_left_out():
    """Absent rather than zero, so the contract records choices somebody made
    and the engine's default stays one number in one place."""
    extract = render(unload_draft()).get("extract", {})
    assert "decode_workers" not in extract
    assert "batch_rows" not in extract
    assert "vault_window" not in extract


def test_they_compose_with_shard_bytes():
    """decode_workers and shard_bytes answer different questions — how many
    pieces are decoded at once, and how large a piece is — so a contract must be
    able to carry both. They were mutually exclusive at the CLI once, which
    forced a choice between the speed and the memory."""
    extract = render(unload_draft(decode_workers=8,
                                  shard_bytes=128 * 1024 * 1024))["extract"]
    assert extract["decode_workers"] == 8
    assert extract["shard_bytes"] == 128 * 1024 * 1024


def test_draft_input_preserves_decode_budgets():
    payload = DraftIn(**unload_draft(
        decode_workers=8, batch_rows=32768, vault_window=25000).to_dict())

    assert payload.decode_workers == 8
    assert payload.batch_rows == 32768
    assert payload.vault_window == 25000
