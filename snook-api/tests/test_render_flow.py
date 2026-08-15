"""Rendering a contract must not change the draft it renders.

Generating a contract is a read. It used to assign the corrected flow back onto
the draft, so pressing "Generate and validate" rewrote what the author had
saved — permanently, and with nothing to show it had happened.
"""
from snook_api.contracts import Draft, flows_for, render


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


def test_a_convertible_file_is_never_corrected_to_direct_ingest():
    """direct-ingest is refused for every file source by the engine.

    Offering it as the correction produced a contract that could not validate,
    and blamed a flow the author had never chosen.
    """
    for fmt in ("csv", "jsonl", "avro"):
        allowed = flows_for(fmt)
        assert "direct-ingest" not in allowed, fmt
        assert allowed[0] == "extract-ingest", fmt
        doc = render(file_draft("ingest-only", fmt, f"/data/claims.{fmt}"))
        assert doc["run"]["flow"] == "extract-ingest", fmt


def test_a_parquet_file_keeps_ingest_only():
    """Already in the target format, so there is nothing to correct."""
    draft = file_draft("ingest-only", "parquet", "/landed/claims.parquet")
    assert render(draft)["run"]["flow"] == "ingest-only"


def test_a_connected_source_still_prefers_direct_ingest():
    """Only file sources changed. A database still corrects to direct-ingest,
    which is valid for it: one write straight to the destination."""
    allowed = flows_for("postgres")
    assert allowed[0] == "direct-ingest"
