"""Description and the delimited-file options, from draft to contract.

Both were gaps found by walking the UI against a generic ingestion flow: there
was nowhere to say what a pipeline is for, and no way to read a file whose first
line is data.
"""
from artio_ingest_api.contracts import Draft, render


def csv_draft(**kw):
    return Draft(
        name="claims",
        flow="direct-ingest",
        source_format="csv",
        source_path="/data/claims.csv",
        fields=[{"name": "c1", "type": "string", "nullable": True}],
        dest_table="raw.claims",
        catalog_provider="rest",
        catalog_uri="http://localhost:8181",
        load_mode="append",
        landed_prefix="file:///landed",
        **kw,
    )


def test_description_reaches_the_contract():
    """Lineage reads the manifest, and the manifest reads the contract. A
    description that stops at the authoring tool helps nobody downstream."""
    doc = render(csv_draft(description="Nightly claims feed from the AS/400."))
    assert doc["description"] == "Nightly claims feed from the AS/400."


def test_blank_description_is_omitted():
    for value in (None, "", "   "):
        doc = render(csv_draft(description=value))
        assert "description" not in doc, f"blank description {value!r} was emitted"


def test_headerless_and_delimiter_reach_the_source_block():
    doc = render(csv_draft(source_no_header=True, source_delimiter="|"))
    assert doc["source"]["no_header"] is True
    assert doc["source"]["delimiter"] == "|"


def test_defaults_leave_the_source_block_alone():
    """A file with a header and commas is the ordinary case and should render
    the same contract it always did."""
    source = render(csv_draft())["source"]
    assert "no_header" not in source
    assert "delimiter" not in source


def test_options_are_not_emitted_for_formats_that_have_no_delimiter():
    """A Parquet file carries its own schema. Recording a delimiter for one
    would put a setting in the contract that nothing reads."""
    d = csv_draft(source_no_header=True, source_delimiter="|")
    d.source_format = "parquet"
    d.source_path = "/data/claims.parquet"
    source = render(d)["source"]
    assert "no_header" not in source
    assert "delimiter" not in source


def test_schema_evolution_reaches_the_destination_block():
    dest = render(csv_draft(schema_evolution="add"))["destination"]
    assert dest["schema_evolution"] == "add"


def test_evolution_off_is_omitted():
    """Absent means the loader refuses, which is its own default. Emitting
    "none" would put a second statement of the same rule in the contract."""
    assert "schema_evolution" not in render(csv_draft())["destination"]
