"""A contract names its catalog; the environment says where it is.

A deployment's catalogs file (ARTIO_CATALOGS_FILE, the file artio-etl and
artio-run read) defines catalogs by name. A draft that picks one renders as
`destination.catalog: <name>` and nothing else about the lake, so the same
contract lands on a laptop or in three clouds by which file the environment
holds. Catalogs this tool registers itself still render as before.
"""
import json

import pytest

from artio_ingest_api.catalogs import Catalog, CatalogStore, entry_props
from artio_ingest_api.contracts import Draft, import_contract, render, to_yaml


@pytest.fixture
def lake(tmp_path, monkeypatch):
    monkeypatch.setenv("ARTIO_STATE_DIR", str(tmp_path / "state"))
    monkeypatch.setenv("ARTIO_BROWSE_ROOTS", str(tmp_path))
    monkeypatch.setenv("LAKE_ENDPOINT", "http://localhost:19000")
    f = tmp_path / "local.json"
    f.write_text(json.dumps({"bank-lake": {
        "kind": "rest", "warehouse": "s3://warehouse/", "access": "readwrite",
        "properties": {"uri": "http://localhost:8182", "s3.path-style-access": "true"},
        "propertiesRef": {"s3.endpoint": "env:LAKE_ENDPOINT"},
    }}))
    monkeypatch.setenv("ARTIO_CATALOGS_FILE", str(f))
    return tmp_path


def draft(**over):
    base = dict(name="claims", flow="ingest-only", source_format="csv",
                source_path="/data/claims.csv",
                fields=[{"name": "claim_id", "type": "string", "nullable": True}],
                dest_table="raw.claims", load_mode="append")
    base.update(over)
    return Draft(**base)


def test_the_environments_catalogs_are_listed_as_its_own(lake):
    cats = {c.name: c for c in CatalogStore().all()}
    c = cats["bank-lake"]
    assert c.source == "environment" and c.provider == "rest"
    assert c.uri == "http://localhost:8182"
    assert c.landed_prefix == "s3://warehouse/landed"
    assert c.to_dict()["credential"] == "resolved"


def test_a_contract_names_the_environments_catalog_and_nothing_else(lake):
    dest = render(draft(catalog="bank-lake",
                        # what an older draft carried, which must not leak back
                        catalog_uri="http://elsewhere", landed_prefix="s3://old/landed"))["destination"]
    assert dest["catalog"] == "bank-lake"
    for key in ("landed_prefix", "mirrors", "catalogs_also"):
        assert key not in dest, f"{key} is the environment's, not the contract's"


def test_the_name_survives_a_round_trip(lake):
    path = lake / "contract.yaml"
    path.write_text(to_yaml(render(draft(catalog="bank-lake"))))
    back, _notes = import_contract(str(path), name="round-trip")
    assert back.catalog == "bank-lake"
    assert render(back)["destination"]["catalog"] == "bank-lake"


def test_further_lakes_are_the_environments_to_name(lake):
    with pytest.raises(ValueError, match="catalogs file's 'also'"):
        render(draft(catalog="bank-lake", mirrors=["gs://elsewhere/claims"]))


def test_the_environments_catalogs_are_not_edited_here(lake):
    store = CatalogStore()
    with pytest.raises(ValueError, match="the environment's"):
        store.put(Catalog(name="bank-lake", uri="http://x"))
    with pytest.raises(ValueError, match="the environment's"):
        store.delete("bank-lake")


def test_browsing_hands_the_loader_the_entrys_properties(lake):
    props = json.loads(entry_props(CatalogStore().get("bank-lake")))
    assert props == {"s3.path-style-access": "true", "s3.endpoint": "http://localhost:19000",
                     "warehouse": "s3://warehouse/"}


def test_a_registered_catalog_still_renders_inline(lake, monkeypatch):
    monkeypatch.delenv("ARTIO_CATALOGS_FILE")
    CatalogStore().put(Catalog(name="legacy", uri="http://localhost:8181", landed_prefix="file:///landed"))
    dest = render(draft(catalog="legacy"))["destination"]
    assert dest["catalog"] == {"provider": "rest", "uri": "http://localhost:8181"}
    assert dest["landed_prefix"] == "file:///landed"
