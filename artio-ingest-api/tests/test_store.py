"""Persistence tests. The one that matters is the first."""

import json
import os
import stat

import pytest

from artio_ingest_api.sources import Connection
from artio_ingest_api.store import ConnectionStore, credential_state, resolve_dsn


SECRET = "postgresql://artio:hunter2@db.internal:5432/prod"


def store_at(tmp_path):
    return ConnectionStore(path=tmp_path / "connections.json")


def test_literal_dsn_is_never_written_to_disk(tmp_path):
    """The whole point of the design.

    A tool about protecting sensitive data must not leave a database password in
    a plaintext file in someone's home directory, where it survives backups and
    is readable by anything running as that user.
    """
    s = store_at(tmp_path)
    s.put(Connection(name="crm", kind="postgres", dsn=SECRET, table="customers"))

    raw = (tmp_path / "connections.json").read_text()
    assert "hunter2" not in raw, "the password reached the state file"
    assert SECRET not in raw
    assert "dsn" not in json.loads(raw)["connections"][0]

    # The connection itself survives — only the credential is withheld.
    assert json.loads(raw)["connections"][0]["table"] == "customers"


def test_dsn_env_persists_because_a_variable_name_is_not_a_secret(tmp_path):
    s = store_at(tmp_path)
    s.put(Connection(name="crm", kind="postgres", dsn_env="CRM_DSN", table="customers"))

    reloaded = store_at(tmp_path)
    conn = reloaded.get("crm")
    assert conn is not None
    assert conn.dsn_env == "CRM_DSN"
    assert conn.dsn is None


def test_connections_survive_a_restart(tmp_path):
    s = store_at(tmp_path)
    s.put(Connection(name="crm", kind="postgres", dsn_env="CRM_DSN", table="customers"))
    s.put(Connection(name="files", kind="csv", path="/data/customers.csv"))

    reloaded = store_at(tmp_path)  # a fresh process would do exactly this
    assert {c.name for c in reloaded.all()} == {"crm", "files"}
    assert reloaded.get("files").path == "/data/customers.csv"


def test_literal_dsn_does_not_survive_a_restart(tmp_path):
    """And the connection reports that, rather than failing obscurely later."""
    s = store_at(tmp_path)
    s.put(Connection(name="crm", kind="postgres", dsn=SECRET, table="customers"))
    assert credential_state(s.get("crm")) == "runtime"

    reloaded = store_at(tmp_path)
    conn = reloaded.get("crm")
    assert conn is not None, "the connection should survive; only its credential should not"
    assert conn.dsn is None
    assert credential_state(conn) == "missing"


def test_resolve_dsn_reads_the_environment(tmp_path, monkeypatch):
    conn = Connection(name="crm", kind="postgres", dsn_env="CRM_DSN")
    assert resolve_dsn(conn) is None
    assert credential_state(conn) == "env-missing"

    monkeypatch.setenv("CRM_DSN", SECRET)
    assert resolve_dsn(conn) == SECRET
    assert credential_state(conn) == "resolved"


def test_literal_dsn_wins_over_the_environment(monkeypatch):
    """Someone typed it deliberately this session."""
    monkeypatch.setenv("CRM_DSN", "postgresql://from-env/db")
    conn = Connection(name="crm", kind="postgres", dsn=SECRET, dsn_env="CRM_DSN")
    assert resolve_dsn(conn) == SECRET


def test_file_permissions_are_owner_only(tmp_path):
    s = store_at(tmp_path)
    s.put(Connection(name="crm", kind="csv", path="/data/x.csv"))

    mode = stat.S_IMODE(os.stat(tmp_path / "connections.json").st_mode)
    assert mode == 0o600, f"state file is {oct(mode)}; host names and table names are not public"


def test_corrupt_state_file_does_not_stop_startup(tmp_path):
    """Connections are re-creatable. Refusing to boot over a bad file is worse."""
    (tmp_path / "connections.json").write_text("{not json at all")
    s = store_at(tmp_path)
    assert s.all() == []
    s.put(Connection(name="crm", kind="csv", path="/data/x.csv"))
    assert store_at(tmp_path).get("crm") is not None


def test_delete_removes_from_disk(tmp_path):
    s = store_at(tmp_path)
    s.put(Connection(name="crm", kind="csv", path="/data/x.csv"))
    assert s.delete("crm") is True
    assert store_at(tmp_path).all() == []
    assert s.delete("crm") is False


def test_unknown_fields_from_a_newer_version_are_skipped(tmp_path):
    (tmp_path / "connections.json").write_text(json.dumps({
        "connections": [
            {"name": "future", "kind": "postgres", "some_new_field": "x"},
            {"name": "ok", "kind": "csv", "path": "/data/x.csv"},
        ]
    }))
    s = store_at(tmp_path)
    # The unknown field is filtered by PERSISTED_FIELDS, so "future" still loads.
    assert {c.name for c in s.all()} == {"future", "ok"}


@pytest.mark.parametrize("kind,expected", [
    ("csv", "not-required"),
    ("jsonl", "not-required"),
    ("copybook", "not-required"),
])
def test_file_sources_need_no_credential(kind, expected):
    assert credential_state(Connection(name="f", kind=kind, path="/x")) == expected
