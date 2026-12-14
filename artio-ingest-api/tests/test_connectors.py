"""Sources read through a connector (artio-connect), authored like a database.

The catalogue comes from artio-extract (connect -kinds); here it is stood in,
so these tests hold whatever engine binary is installed.
"""
import pytest

from artio_ingest_api import contracts, sourceref, sources, store
from artio_ingest_api.contracts import Draft, render
from artio_ingest_api.sources import Connection


@pytest.fixture(autouse=True)
def hana(monkeypatch):
    monkeypatch.setattr(sourceref, "_connectors",
                        {"hana": {"kind": "hana", "describe": "SAP HANA", "listable": True, "keys": True}})


class _Store:
    def __init__(self, conns):
        self.conns = {c.name: c for c in conns}

    def get(self, name):
        return self.conns.get(name)


def _conn():
    return Connection(name="erp", kind="hana", dsn_ref="vault:secret/data/hana#password",
                      options={"host": "hana:39041", "user": "ARTIO"})


def test_a_connector_is_a_database_shaped_kind():
    assert sourceref.is_connector("hana") and sourceref.is_database("hana")
    assert contracts.source_kind("hana") == "hana"
    kinds = {k["kind"]: k for k in sourceref.describe_kinds()}
    assert kinds["hana"]["connector"] and kinds["hana"]["connection_fields"] == ["options", "dsn_ref"]
    assert store.credential_state(_conn()) != "not-required"


def test_render_names_the_connector_with_options_and_no_watermark(monkeypatch):
    monkeypatch.setattr(contracts, "_STORE", _Store([_conn()]))
    doc = render(Draft(name="erp_bkpf", flow="direct-ingest", connection="erp", source_table="SAPABAP1.BKPF",
                       fields=[{"name": "BELNR", "type": "string", "nullable": False}],
                       dest_table="raw.bkpf", catalog_provider="rest", catalog_uri="http://localhost:8181",
                       load_mode="upsert", load_keys=["BELNR"], watermark_column="BELNR",
                       landed_prefix="file:///landed"))
    assert doc["source"] == {"kind": "hana", "dsn_ref": "vault:secret/data/hana#password",
                             "table": "SAPABAP1.BKPF", "options": {"host": "hana:39041", "user": "ARTIO"}}
    assert "watermark_column" not in doc.get("extract", {})


def test_the_engine_is_asked_through_connect(monkeypatch):
    monkeypatch.setattr(sources, "_extract_binary", lambda: "artio-extract")
    cmd = sources._extract_cmd(_conn(), "-list-tables", target=False)
    assert cmd == ["artio-extract", "connect", "-kind", "hana", "-list-tables",
                   "-options", '{"host": "hana:39041", "user": "ARTIO"}']
    c = _conn()
    c.table = "EMR.PATIENT"
    assert sources._extract_cmd(c, "-sample", "5")[-2:] == ["-location", "EMR.PATIENT"]
    assert "${PARQ_DSN}" not in " ".join(cmd)  # the credential travels as PARQ_DSN_FILE, never argv


def test_a_credential_is_refused_as_an_option():
    from fastapi import HTTPException
    from artio_ingest_api.app import ConnectionIn, create_connection
    with pytest.raises(HTTPException) as e:
        create_connection(ConnectionIn(name="erp", kind="hana", dsn_ref="env:HANA_PASSWORD",
                                       options={"host": "hana:39041", "user": "ARTIO", "password": "hunter2"}))
    assert e.value.status_code == 400 and "credential" in e.value.detail


def test_a_connector_installed_while_running_is_seen(monkeypatch, tmp_path):
    """The catalogue follows the connectors directory: installing a connector
    into a running platform needs no restart of this API."""
    engine = tmp_path / "artio-extract"
    engine.write_text('#!/bin/sh\nfor f in "$ARTIO_CONNECTORS_DIR"/artio-connector-*; do\n'
                      '  [ -e "$f" ] && printf \'{"connectors":[{"kind":"%s","describe":"x"}]}\\n\' "${f##*-}" && exit 0\n'
                      'done\nprintf \'{"connectors":[]}\\n\'\n')
    engine.chmod(0o755)
    conns = tmp_path / "connectors"
    conns.mkdir()
    monkeypatch.setenv("ARTIO_CONNECTORS_DIR", str(conns))
    monkeypatch.setattr(sourceref, "_engine_binary", lambda: str(engine))
    monkeypatch.setattr(sourceref, "_connectors", None)
    monkeypatch.setattr(sourceref, "_connectors_from", (None, None))
    assert not sourceref.is_connector("mongodb")
    (conns / "artio-connector-mongodb").write_text("x")
    assert sourceref.is_connector("mongodb")
