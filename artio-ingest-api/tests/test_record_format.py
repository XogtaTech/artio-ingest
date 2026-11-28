"""Framing is not encoding.

An EBCDIC file may be fixed, RDW or BDW. There was no field for framing, so
every contract decoded as fixed — and a variable-length file read as fixed does
not fail, it produces a table of plausible rubbish.
"""
from artio_ingest_api.contracts import Draft, render
from artio_ingest_api import sourceref
from tests.test_decode_budgets import unload_draft


def test_framing_reaches_the_contract():
    source = render(unload_draft(record_format="rdw"))["source"]
    assert source["record_format"] == "rdw"
    assert source["encoding"] == "ebcdic"


def test_unset_framing_is_not_rendered():
    source = render(unload_draft())["source"]
    assert "record_format" not in source


def test_a_draft_carries_the_field():
    assert Draft(name="x", record_format="bdw").record_format == "bdw"


def test_the_sample_path_carries_the_framing():
    """A preview that decodes differently from the run is a preview of nothing."""
    conn = sourceref.as_connection(
        sourceref.resolve(
            {"source_format": "copybook", "source_path": "/data/cust.dat",
             "copybook": "/data/cust.cpy", "encoding": "ebcdic",
             "record_format": "bdw"},
            None),
        None)
    assert conn.record_format == "bdw"
