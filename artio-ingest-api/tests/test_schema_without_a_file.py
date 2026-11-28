"""A copybook is a schema on its own.

Names, types and positions are all in the copybook; the data file only adds
example values. Requiring both meant a source already fully described could not
be read at all — Read schema sat disabled with a copybook in hand and said
nothing about why.
"""
import pytest

from artio_ingest_api import sourceref


def resolve(**spec):
    return sourceref.resolve({"source_format": "copybook", **spec}, None)


def test_a_copybook_without_a_file_resolves():
    ref = resolve(copybook="/data/cust.cpy")
    assert ref.copybook == "/data/cust.cpy"
    assert not ref.path


def test_a_layout_without_a_file_resolves():
    ref = sourceref.resolve(
        {"source_format": "fixed",
         "layout": [{"name": "id", "start": 1, "end": 10}]}, None)
    assert ref.layout


def test_a_file_kind_with_no_description_is_still_refused():
    """Parquet carries its schema inside the file, so without one there is
    nothing to read and saying so is the only honest answer."""
    with pytest.raises(sourceref.SourceError) as e:
        sourceref.resolve({"source_format": "parquet"}, None)
    assert "names no file" in str(e.value)


def test_a_copybook_source_still_wants_its_copybook():
    with pytest.raises(sourceref.SourceError):
        sourceref.resolve({"source_format": "copybook"}, None)
