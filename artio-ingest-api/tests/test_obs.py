"""Request ids, JSON logs, health and metrics on the authoring API."""
import json
import logging
import os

from fastapi.testclient import TestClient

from artio_ingest_api import obs
from artio_ingest_api.app import app


def test_every_response_carries_a_request_id_and_keeps_a_well_formed_inbound_one(tmp_path, monkeypatch):
    monkeypatch.setenv("ARTIO_STATE_DIR", str(tmp_path))
    client = TestClient(app)
    r = client.get("/v1/health")
    assert len(r.headers["X-Request-Id"]) == 32

    good = "0123456789abcdef0123456789abcdef"
    r = client.get("/v1/health", headers={"X-Request-Id": good})
    assert r.headers["X-Request-Id"] == good

    r = client.get("/v1/health", headers={"X-Request-Id": "injected\nline"})
    assert r.headers["X-Request-Id"] != "injected\nline"
    assert len(r.headers["X-Request-Id"]) == 32


def test_live_and_ready_and_metrics(tmp_path, monkeypatch):
    monkeypatch.setenv("ARTIO_STATE_DIR", str(tmp_path))
    monkeypatch.delenv("ARTIO_VAULT_URI", raising=False)
    client = TestClient(app)
    assert client.get("/v1/live").json() == {"status": "alive"}

    r = client.get("/v1/ready")
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["ready"] is True
    assert body["components"]["state_dir"]["ok"] is True
    assert body["components"]["vault"]["ok"] is True  # not configured: not a failure

    # A vault that is configured and not answering makes the API not ready,
    # and the report says which component.
    monkeypatch.setenv("ARTIO_VAULT_URI", "http://127.0.0.1:9")
    r = client.get("/v1/ready")
    assert r.status_code == 503
    assert r.json()["not_ready_because"] == ["vault"]
    assert r.json()["components"]["state_dir"]["ok"] is True

    m = client.get("/metrics")
    assert r.status_code == 503
    assert m.headers["content-type"].startswith("text/plain; version=0.0.4")
    text = m.text
    assert '# TYPE http_requests_total counter' in text
    assert 'http_requests_total{method="GET",route="/v1/ready",code="503"} 1' in text
    assert 'http_request_duration_seconds_count{method="GET",route="/v1/live"} 1' in text
    assert "http_requests_in_flight 1" in text  # the /metrics request itself


def test_log_lines_are_json_with_the_request_id(capsys, monkeypatch):
    monkeypatch.setenv("LOG_FORMAT", "json")
    log = obs.configure_logging("artio-ingest-api")
    obs._request_id.value = "0123456789abcdef0123456789abcdef"
    try:
        log.info("sampled %d rows", 5, extra={"fields": {"connection": "pg-1"}})
    finally:
        obs._request_id.value = ""
    line = json.loads(capsys.readouterr().err.strip().splitlines()[-1])
    assert line["msg"] == "sampled 5 rows"
    assert line["level"] == "INFO"
    assert line["service"] == "artio-ingest-api"
    assert line["request_id"] == "0123456789abcdef0123456789abcdef"
    assert line["connection"] == "pg-1"


def test_registry_renders_prometheus_text():
    reg = obs.Registry()
    reg.counter("jobs_total", "Jobs.", "outcome").inc("ok", by=3)
    reg.gauge("depth", "Depth.").set(to=2)
    h = reg.histogram("t", "T.", buckets=(1, 5))
    h.observe(x=0.5)
    h.observe(x=7)
    assert reg.render() == (
        "# HELP jobs_total Jobs.\n# TYPE jobs_total counter\n"
        'jobs_total{outcome="ok"} 3\n'
        "# HELP depth Depth.\n# TYPE depth gauge\ndepth 2\n"
        "# HELP t T.\n# TYPE t histogram\n"
        't_bucket{le="1"} 1\nt_bucket{le="5"} 1\nt_bucket{le="+Inf"} 2\nt_sum 7.5\nt_count 2\n'
    )
