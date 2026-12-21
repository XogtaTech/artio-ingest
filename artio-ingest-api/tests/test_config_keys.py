"""The catalogs file is read strictly, against docs/config-keys.json.

artio-run and artio-etl read the same file against the same lists, so a key
one of them accepts the others accept, and a misspelled one is refused by
all three with the entry and the key named.
"""
import importlib
import json
import pathlib

import pytest
from fastapi.testclient import TestClient

from artio_ingest_api import catalogs
from artio_ingest_api.catalogs import CatalogsFileError, CatalogStore, environment_catalogs

DOCS = pathlib.Path(__file__).resolve().parents[2] / "docs" / "config-keys.json"


def test_the_lists_are_the_documented_ones():
    doc = json.loads(DOCS.read_text())["catalogs"]
    assert sorted(catalogs.CATALOG_ENTRY_KEYS) == sorted(doc["entry_keys"])
    assert sorted(catalogs.CATALOG_ACCESS) == sorted(doc["access"])
    assert sorted(catalogs.CATALOG_EGRESS) == sorted(doc["egress"])
    assert list(doc["checked_properties"]) == [catalogs.REST_TLS_SKIP_VERIFY]
    assert sorted(doc["checked_properties"][catalogs.REST_TLS_SKIP_VERIFY]) == ["false", "true"]


def _file(tmp_path, monkeypatch, entry):
    base = {"kind": "rest", "warehouse": "s3://warehouse/", "access": "readwrite",
            "properties": {"uri": "https://catalog.internal:8181"}}
    base.update(entry)
    f = tmp_path / "catalogs.json"
    f.write_text(json.dumps({"bank-lake": base}))
    monkeypatch.setenv("ARTIO_CATALOGS_FILE", str(f))
    monkeypatch.setenv("ARTIO_STATE_DIR", str(tmp_path / "state"))


@pytest.mark.parametrize("entry, refused", [
    ({"egres": "permitted"}, "catalogs entry 'bank-lake': unknown key 'egres'"),
    ({"egress": "open"}, "egress 'open' (protected|permitted)"),
    ({"access": "write"}, "access 'write' (read|readwrite)"),
    ({"properties": {"uri": "https://c", "rest.tls.skip-verify": "yes"}}, "rest.tls.skip-verify is 'yes'"),
    ({"propertiesRef": {"rest.tls.skip-verify": "env:X"}}, "is a setting, not a secret"),
    ({"also": "dr-lake"}, "also is a list"),
    ({"properties": {"port": 8181}}, "properties is an object of strings"),
])
def test_a_wrong_key_or_value_is_refused_and_named(tmp_path, monkeypatch, entry, refused):
    _file(tmp_path, monkeypatch, entry)
    with pytest.raises(CatalogsFileError) as exc:
        environment_catalogs()
    assert refused in str(exc.value)


@pytest.mark.parametrize("entry", [
    {},
    {"egress": "permitted", "landing": "s3://w/landed", "also": [], "propertiesRef": {"credential": "env:C"}},
    {"properties": {"uri": "https://c", "rest.tls.skip-verify": "TRUE"}},
    {"properties": {"uri": "https://c", "rest.tls.skip-verify": "false"}},
])
def test_the_documented_keys_are_accepted(tmp_path, monkeypatch, entry):
    _file(tmp_path, monkeypatch, entry)
    assert "bank-lake" in environment_catalogs()


def test_an_unreadable_file_is_an_error_not_an_empty_environment(tmp_path, monkeypatch):
    monkeypatch.setenv("ARTIO_CATALOGS_FILE", str(tmp_path / "missing.json"))
    with pytest.raises(CatalogsFileError):
        environment_catalogs()
    (tmp_path / "bad.json").write_text("{not json")
    monkeypatch.setenv("ARTIO_CATALOGS_FILE", str(tmp_path / "bad.json"))
    with pytest.raises(CatalogsFileError):
        CatalogStore().all()


def test_the_api_says_what_is_wrong(tmp_path, monkeypatch):
    monkeypatch.setenv("ARTIO_AUTH", "none")
    monkeypatch.setenv("ARTIO_ACCEPT_UNAUTHENTICATED_NETWORK", "true")
    _file(tmp_path, monkeypatch, {})
    from artio_ingest_api import app as app_module
    importlib.reload(app_module)
    _file(tmp_path, monkeypatch, {"egres": "permitted"})
    r = TestClient(app_module.app).get("/v1/catalogs")
    assert r.status_code == 500
    assert "unknown key 'egres'" in r.json()["detail"]
