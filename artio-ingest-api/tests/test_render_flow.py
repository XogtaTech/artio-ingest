"""Rendering a contract must not change the draft it renders.

Generating a contract is a read. It used to assign the corrected flow back onto
the draft, so pressing "Generate and validate" rewrote what the author had
saved — permanently, and with nothing to show it had happened.
"""
from artio_ingest_api.contracts import Draft, flows_for, render


def file_draft(flow, fmt="csv", path="/data/claims.csv"):
    return Draft(
        name="claims",
        flow=flow,
        source_format=fmt,
        source_path=path,
        fields=[{"name": "claim_id", "type": "string", "nullable": True}],
        dest_table="raw.claims",
        catalog_provider="rest",
        catalog_uri="http://localhost:8181",
        load_mode="append",
        landed_prefix="file:///landed",
    )


def test_render_leaves_the_draft_alone():
    draft = file_draft("ingest-only")
    doc = render(draft)
    assert draft.flow == "ingest-only", "render rewrote the author's draft"
    assert doc["run"]["flow"] != "ingest-only", (
        "a CSV cannot be committed as it stands, so the document should differ")


def test_render_is_repeatable():
    draft = file_draft("ingest-only")
    first = render(draft)
    second = render(draft)
    assert first == second
    assert draft.flow == "ingest-only"


def test_direct_ingest_leads_every_source_kind():
    """One flow. The platform writes Parquet at the destination prefix and
    commits it by reference, whatever produced the bytes."""
    for kind in ("postgres", "db2", "csv", "jsonl", "avro", "parquet", "copybook"):
        assert flows_for(kind)[0] == "direct-ingest", kind


def test_a_convertible_file_corrects_to_direct_ingest():
    for fmt in ("csv", "jsonl", "avro"):
        doc = render(file_draft("transfer-ingest", fmt, f"/data/claims.{fmt}"))
        assert doc["run"]["flow"] == "direct-ingest", fmt


def test_a_parquet_file_keeps_a_flow_that_suits_it():
    """Already in the target format, and both of these are valid for it."""
    for chosen in ("ingest-only", "direct-ingest"):
        draft = file_draft(chosen, "parquet", "/landed/claims.parquet")
        assert render(draft)["run"]["flow"] == chosen
