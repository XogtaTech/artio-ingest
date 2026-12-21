"""Credential references on connections, catalogs and remotes."""
import http.server
import json
import threading

import pytest
from fastapi.testclient import TestClient

from artio_ingest_api import secretref
from artio_ingest_api.app import app
from artio_ingest_api.remotes import Remote
from artio_ingest_api.sources import Connection
from artio_ingest_api.store import ConnectionStore, credential_state, resolve_dsn


def test_parse_accepts_every_scheme_and_nothing_else():
    for raw in ["env:DSN", "file:/run/secrets/dsn", "vault:secret/data/claims/db#dsn",
                "awssm:prod/claims/db#dsn", "azkv:claims-kv/claims-db-dsn"]:
        assert secretref.is_ref(raw), raw
    for raw in ["postgres://u:pw@db/x", "env:", "s3:bucket", "", None]:
        assert not secretref.is_ref(raw), raw
    with pytest.raises(ValueError, match="credential reference"):
        secretref.require_ref("postgres://u:pw@db/x", "dsn_ref")
    secretref.require_ref(None, "dsn_ref")


def test_state_says_what_the_operator_can_do_about_it(tmp_path, monkeypatch):
    # file: references are read only from where credentials are
    # mounted; a test says where its own are, as a deployment does.
    monkeypatch.setenv("ARTIO_SECRET_FILE_ROOTS", str(tmp_path))
    monkeypatch.setenv("CLAIMS_DSN", "postgres://app:pw@db/claims")
    monkeypatch.delenv("MISSING", raising=False)
    monkeypatch.delenv("VAULT_ADDR", raising=False)
    f = tmp_path / "dsn"
    f.write_text("postgres://app:pw@db/claims\n")
    assert secretref.state("env:CLAIMS_DSN") == "resolved"
    assert secretref.state("env:MISSING") == "env-missing"
    assert secretref.state(f"file:{f}") == "resolved"
    assert secretref.state(f"file:{tmp_path}/nope") == "file-missing"
    assert secretref.state("vault:secret/data/x#dsn") == "deferred"
    assert secretref.state("awssm:prod/x#dsn") == "deferred"
    assert secretref.state("azkv:kv/x") == "deferred"
    assert secretref.state("") == "missing"
    assert secretref.state("not a ref") == "invalid"
    assert secretref.resolve(f"file:{f}") == "postgres://app:pw@db/claims"
    assert secretref.resolve("awssm:prod/x") is None


class _KV(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):  # noqa: D102
        pass

    def _send(self, code, body):
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    def do_POST(self):  # noqa: N802
        n = int(self.headers.get("Content-Length", 0))
        body = json.loads(self.rfile.read(n) or b"{}")
        if self.path == "/v1/auth/approle/login" and body == {"role_id": "rid", "secret_id": "sid"}:
            return self._send(200, {"auth": {"client_token": "tok-1"}})
        return self._send(400, {"errors": ["bad login"]})

    def do_GET(self):  # noqa: N802
        if self.headers.get("X-Vault-Token") != "tok-1":
            return self._send(403, {"errors": ["permission denied"]})
        if self.path == "/v1/secret/data/claims/db":
            return self._send(200, {"data": {"data": {"dsn": "postgres://app:v2@db/claims", "host": "db"},
                                             "metadata": {"version": 2}}})
        return self._send(404, {"errors": []})


@pytest.fixture
def vault(monkeypatch):
    srv = http.server.HTTPServer(("127.0.0.1", 0), _KV)
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    # A test Vault on loopback over plain http: the development exception,
    # which has to be asked for (test_endpoints.py).
    monkeypatch.setenv("ARTIO_ALLOW_LOOPBACK_HTTP", "1")
    monkeypatch.setenv("VAULT_ADDR", f"http://127.0.0.1:{srv.server_port}")
    monkeypatch.setenv("VAULT_ROLE_ID", "rid")
    monkeypatch.setenv("VAULT_SECRET_ID", "sid")
    monkeypatch.delenv("VAULT_TOKEN", raising=False)
    yield srv
    srv.shutdown()


def test_a_vault_reference_resolves_for_sampling_and_the_short_form_completes(vault):
    assert secretref.resolve("vault:secret/data/claims/db#dsn") == "postgres://app:v2@db/claims"
    assert secretref.resolve("vault:secret/claims/db#dsn") == "postgres://app:v2@db/claims"
    assert secretref.state("vault:secret/data/claims/db#dsn") == "resolved"
    assert secretref.state("vault:secret/data/claims/nope#dsn") == "unresolvable"


def test_a_connection_persists_its_reference_and_resolves_through_it(tmp_path, monkeypatch, vault):
    monkeypatch.setenv("ARTIO_STATE_DIR", str(tmp_path))
    store = ConnectionStore()
    conn = Connection(name="claims", kind="postgres", dsn_ref="vault:secret/data/claims/db#dsn")
    store.put(conn)
    written = (tmp_path / "connections.json").read_text()
    assert "vault:secret/data/claims/db#dsn" in written
    assert "app:v2" not in written
    again = ConnectionStore()
    loaded = again.get("claims")
    assert loaded.dsn_ref == "vault:secret/data/claims/db#dsn"
    assert resolve_dsn(loaded) == "postgres://app:v2@db/claims"
    assert credential_state(loaded) == "resolved"
    assert loaded.to_dict()["dsn_ref"] == "vault:secret/data/claims/db#dsn"


def test_the_api_refuses_a_value_in_dsn_ref(tmp_path, monkeypatch):
    monkeypatch.setenv("ARTIO_STATE_DIR", str(tmp_path))
    client = TestClient(app)
    r = client.post("/v1/connections", json={"name": "bad", "kind": "postgres",
                                             "dsn_ref": "postgres://app:pw@db/claims"})
    assert r.status_code == 400
    assert "credential reference" in r.json()["detail"]
    r = client.post("/v1/connections", json={"name": "good", "kind": "postgres",
                                             "dsn_ref": "awssm:prod/claims/db#dsn"})
    assert r.status_code in (200, 201), r.text
    assert r.json()["credential"] == "deferred"
    assert r.json()["dsn_ref"] == "awssm:prod/claims/db#dsn"


def test_a_remote_reads_its_token_through_a_reference(tmp_path, monkeypatch):
    # file: references are read only from where credentials are
    # mounted; a test says where its own are, as a deployment does.
    monkeypatch.setenv("ARTIO_SECRET_FILE_ROOTS", str(tmp_path))
    f = tmp_path / "gh-token"
    f.write_text("ghp_from_a_reference\n")
    monkeypatch.delenv("GITHUB_TOKEN", raising=False)
    r = Remote(repo="xogta/contracts", token_ref=f"file:{f}", token_env="")
    assert r.problems() == []
    assert r.token() == "ghp_from_a_reference"
    bad = Remote(repo="xogta/contracts", token_ref="ghp_pasted_here")
    assert any("token_ref" in p for p in bad.problems())


@pytest.mark.parametrize("val", ["", "false", "0", "FALSE", " False "])
def test_vault_skip_verify_false_is_fine(monkeypatch, val):
    from artio_ingest_api import secretref
    monkeypatch.setenv("VAULT_SKIP_VERIFY", val)
    secretref._refuse_skip_verify()


@pytest.mark.parametrize("val", ["true", "1", " True "])
def test_vault_skip_verify_true_is_refused(monkeypatch, val):
    from artio_ingest_api import secretref
    monkeypatch.setenv("VAULT_SKIP_VERIFY", val)
    with pytest.raises(ValueError, match="always verifies"):
        secretref._refuse_skip_verify()


def test_vault_skip_verify_true_refuses_before_any_request(monkeypatch):
    from artio_ingest_api import secretref
    monkeypatch.setenv("VAULT_ADDR", "https://127.0.0.1:1")
    monkeypatch.setenv("VAULT_SKIP_VERIFY", "true")
    monkeypatch.setattr(secretref, "_vault_token",
                        lambda *a, **k: pytest.fail("a request was made"))
    with pytest.raises(ValueError, match="always verifies"):
        secretref._vault(secretref.Ref(scheme="vault", path="secret/x", key="k", raw="vault:secret/x#k"))


def test_vault_skip_verify_refuses_a_non_boolean(monkeypatch):
    from artio_ingest_api import secretref
    monkeypatch.setenv("VAULT_SKIP_VERIFY", "yes")
    with pytest.raises(ValueError, match="not a boolean"):
        secretref._refuse_skip_verify()
