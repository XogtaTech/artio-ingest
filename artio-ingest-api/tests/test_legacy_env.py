import importlib
import os

import artio_ingest_api


def test_snook_variable_is_copied_to_artio(monkeypatch):
    monkeypatch.setenv("SNOOK_LEGACY_PROBE", "old")
    monkeypatch.delenv("ARTIO_LEGACY_PROBE", raising=False)
    importlib.reload(artio_ingest_api)
    assert os.environ["ARTIO_LEGACY_PROBE"] == "old"
    monkeypatch.delenv("ARTIO_LEGACY_PROBE")


def test_artio_variable_wins(monkeypatch):
    monkeypatch.setenv("SNOOK_LEGACY_PROBE", "old")
    monkeypatch.setenv("ARTIO_LEGACY_PROBE", "new")
    importlib.reload(artio_ingest_api)
    assert os.environ["ARTIO_LEGACY_PROBE"] == "new"
