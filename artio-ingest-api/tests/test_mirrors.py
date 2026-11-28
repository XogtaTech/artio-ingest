"""Writing the same output to more than one place.

A mirror the author typed and the contract dropped is a DR copy that exists on
the screen and nowhere else — which is the failure the whole option is meant to
prevent, arriving one layer earlier.
"""
from artio_ingest_api.contracts import Draft, import_contract, render, to_yaml
from tests.test_decode_budgets import unload_draft

MIRRORS = ["gs://dr/customer", "file:///mnt/vault/customer"]


def test_mirrors_reach_the_contract():
    dest = render(unload_draft(mirrors=MIRRORS))["destination"]
    assert dest["mirrors"] == MIRRORS


def test_no_mirrors_renders_no_key():
    assert "mirrors" not in render(unload_draft())["destination"]


def test_blank_entries_are_dropped():
    """An empty row left behind in the editor is not a destination."""
    dest = render(unload_draft(mirrors=["gs://dr/customer", "", "   "]))["destination"]
    assert dest["mirrors"] == ["gs://dr/customer"]


def test_a_draft_carries_the_field():
    assert Draft(name="x", mirrors=MIRRORS).mirrors == MIRRORS


def test_mirrors_survive_a_round_trip(tmp_path, monkeypatch):
    """Opening a contract has to give back what was written, or editing an
    imported pipeline silently drops its second copy.

    The browse boundary is widened to the temp directory deliberately, the way
    a deployment would widen it: importing reads through the same confinement
    as browsing, and pytest's tmp_path is outside the default roots.
    """
    monkeypatch.setenv("ARTIO_BROWSE_ROOTS", str(tmp_path))
    path = tmp_path / "contract.yaml"
    path.write_text(to_yaml(render(unload_draft(mirrors=MIRRORS))))
    draft, _notes = import_contract(str(path), name="round-trip")
    assert draft.mirrors == MIRRORS
