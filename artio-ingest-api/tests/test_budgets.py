"""The two budgets an operator sets on a run that tokenizes.

shard_bytes is the memory budget and tokenize_workers is the CPU budget, and
both exist because the job runs on the source system rather than on a cluster.
A budget that is authored in the UI, accepted by the API and then dropped on the
way to the contract is worse than no setting at all: the author believes the
host is protected and nothing enforces it.
"""
from artio_ingest_api.contracts import Draft, render


def sql_draft(**kw):
    return Draft(
        name="claims",
        flow="direct-ingest",
        source_format="csv",
        source_path="/data/claims.csv",
        fields=[{"name": "ssn", "type": "string", "nullable": True}],
        tokenization_columns=[{"name": "ssn", "class": "pii", "mode": "fpe"}],
        dest_table="raw.claims",
        catalog_provider="rest",
        catalog_uri="http://localhost:8181",
        load_mode="append",
        landed_prefix="file:///landed",
        **kw,
    )


def test_budgets_reach_the_contract():
    doc = render(sql_draft(tokenize_workers=6, shard_bytes=64 * 1024 * 1024,
                           vault_concurrency=8))
    extract = doc["extract"]
    assert extract["tokenize_workers"] == 6
    assert extract["shard_bytes"] == 64 * 1024 * 1024
    assert extract["vault_concurrency"] == 8


def test_unset_budgets_are_left_out():
    """Absent rather than zero, so the contract records choices somebody made
    and the engine's default stays one number in one place."""
    extract = render(sql_draft()).get("extract", {})
    assert "tokenize_workers" not in extract
    assert "shard_bytes" not in extract
    assert "vault_concurrency" not in extract
