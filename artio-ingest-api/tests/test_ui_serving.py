"""The API can serve the built UI, and must not shadow itself doing it.

Off by default. It exists for the one-container case — deploy/quickstart, a
single-node install — where making somebody run a second process and configure
CORS to see a web page is friction with nothing on the other side of it.
"""

import importlib

import pytest
from fastapi.testclient import TestClient


def _client(monkeypatch, tmp_path, dist=None):
    monkeypatch.setenv("ARTIO_AUTH", "none")
    monkeypatch.setenv("ARTIO_ACCEPT_UNAUTHENTICATED_NETWORK", "true")
    monkeypatch.setenv("ARTIO_STATE_DIR", str(tmp_path / "state"))
    if dist is None:
        monkeypatch.delenv("ARTIO_UI_DIST", raising=False)
    else:
        monkeypatch.setenv("ARTIO_UI_DIST", str(dist))
    from artio_ingest_api import app as app_module
    importlib.reload(app_module)

    return TestClient(app_module.app)


@pytest.fixture
def dist(tmp_path):
    d = tmp_path / "dist"
    (d / "assets").mkdir(parents=True)
    (d / "index.html").write_text("<!doctype html><title>Artio Ingest</title>")
    (d / "assets" / "app.js").write_text("console.log('artio')")

    return d


def test_the_api_is_unchanged_when_no_ui_is_configured(monkeypatch, tmp_path):
    client = _client(monkeypatch, tmp_path)

    assert client.get("/v1/health").status_code == 200
    assert client.get("/").status_code == 404


def test_the_ui_is_served_when_configured(monkeypatch, tmp_path, dist):
    client = _client(monkeypatch, tmp_path, dist)

    index = client.get("/")
    assert index.status_code == 200
    assert "Artio Ingest" in index.text
    assert client.get("/assets/app.js").status_code == 200


def test_the_ui_mount_does_not_shadow_the_api(monkeypatch, tmp_path, dist):
    """The failure this ordering exists to prevent.

    A mount at "/" registered before the routes swallows every API path, and
    the symptom is the UI's own index.html returned for /v1/health — a 200
    with HTML in it, which a health check reads as healthy.
    """
    client = _client(monkeypatch, tmp_path, dist)

    health = client.get("/v1/health")

    assert health.status_code == 200
    assert health.json()["status"] == "ok", "the UI mount swallowed the API"


def test_a_deep_link_serves_the_app_not_a_404(monkeypatch, tmp_path, dist):
    """/pipelines is a route the browser owns, not a file on disk.

    Without html=True a reload or a shared link 404s, which is the single most
    common way a single-page app is deployed wrongly.
    """
    client = _client(monkeypatch, tmp_path, dist)

    deep = client.get("/pipelines")

    assert deep.status_code == 200
    assert "Artio Ingest" in deep.text


def test_a_missing_dist_is_refused_at_startup(monkeypatch, tmp_path):
    """Named at boot rather than 404ing per request.

    A typo in the path would otherwise serve an API with no UI and no
    explanation, and the person who set the variable is not the person who
    opens the browser.
    """
    monkeypatch.setenv("ARTIO_UI_DIST", str(tmp_path / "nope"))
    monkeypatch.setenv("ARTIO_AUTH", "none")
    monkeypatch.setenv("ARTIO_STATE_DIR", str(tmp_path / "state"))

    with pytest.raises(RuntimeError, match="not a directory"):
        from artio_ingest_api import app as app_module
        importlib.reload(app_module)


def test_a_missing_asset_is_still_a_404(monkeypatch, tmp_path, dist):
    """The fallback must not swallow a genuinely missing bundle.

    Returning index.html for /assets/typo.js gives the browser HTML where it
    expects JavaScript, and the error it reports is a parse failure on line 1
    rather than "that file is not there" — a much worse thing to debug.
    """
    client = _client(monkeypatch, tmp_path, dist)

    assert client.get("/assets/not-built.js").status_code == 404
