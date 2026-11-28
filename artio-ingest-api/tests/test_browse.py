"""Does the picker list what it should, navigate, and refuse to walk out?

The boundary tests carry the weight here. A directory-listing endpoint with no
boundary is a file-disclosure API, and "it only binds localhost" is not a
control — it is a deployment detail that outlives nobody's memory.
"""

from __future__ import annotations

import pathlib
import tempfile

import pytest

from artio_ingest_api import browse as B


@pytest.fixture
def jail(monkeypatch):
    d = pathlib.Path(tempfile.mkdtemp()).resolve()
    monkeypatch.setenv("ARTIO_BROWSE_ROOTS", str(d))
    return d


def test_lists_dirs_and_yaml_only(jail):
    (jail / "sub").mkdir()
    (jail / "c.yaml").write_text("name: x\nsource: {kind: files, path: /a}\n")
    (jail / "notes.txt").write_text("ignored")
    r = B.browse(str(jail))
    assert [d["name"] for d in r["dirs"]] == ["sub"]
    assert [f["name"] for f in r["files"]] == ["c.yaml"]


def test_annotates_a_contract(jail):
    (jail / "c.yaml").write_text(
        "name: customers\nsource: {kind: unload, table: T}\n"
        "run: {flow: extract-ingest}\ndestination: {table: db.customers}\n"
        "tokenization: {columns: [{name: card}, {name: sin}]}\n")
    f = B.browse(str(jail))["files"][0]
    assert f["contract"]["name"] == "customers"
    assert f["contract"]["flow"] == "extract-ingest"
    assert f["contract"]["table"] == "db.customers"
    assert f["contract"]["tokenized_columns"] == 2


def test_non_contract_yaml_is_listed_but_unannotated(jail):
    # Shown rather than hidden: a file that is not where someone expected it to
    # be is exactly what they go looking for when a load fails.
    (jail / "compose.yaml").write_text("services:\n  db:\n    image: postgres\n")
    assert B.browse(str(jail))["files"][0]["contract"] is None


def test_malformed_yaml_does_not_break_the_listing(jail):
    (jail / "bad.yaml").write_text("name: [unclosed\n")
    (jail / "ok.yaml").write_text("name: x\nsource: {}\n")
    assert len(B.browse(str(jail))["files"]) == 2


def test_refuses_outside_the_root(jail):
    with pytest.raises(B.BrowseError, match="outside the browsable roots"):
        B.browse("/etc")


def test_refuses_traversal_out_of_the_root(jail):
    with pytest.raises(B.BrowseError):
        B.browse(str(jail / ".." / ".." / ".."))


def test_symlink_out_of_the_root_is_judged_by_where_it_lands(jail):
    outside = pathlib.Path(tempfile.mkdtemp()).resolve()
    (jail / "escape").symlink_to(outside)
    with pytest.raises(B.BrowseError, match="outside"):
        B.browse(str(jail / "escape"))


def test_parent_is_null_at_the_root(jail):
    assert B.browse(str(jail))["parent"] is None


def test_parent_navigates_back_within_the_root(jail):
    (jail / "a" / "b").mkdir(parents=True)
    assert B.browse(str(jail / "a" / "b"))["parent"] == str(jail / "a")


def test_noisy_dirs_are_skipped(jail):
    for n in (".git", "node_modules", "keep"):
        (jail / n).mkdir()
    assert [d["name"] for d in B.browse(str(jail))["dirs"]] == ["keep"]


def test_a_file_path_is_rejected_not_listed(jail):
    (jail / "c.yaml").write_text("name: x\nsource: {}\n")
    with pytest.raises(B.BrowseError, match="not a directory"):
        B.browse(str(jail / "c.yaml"))


def test_defaults_to_the_first_root(jail):
    assert B.browse()["path"] == str(jail)
