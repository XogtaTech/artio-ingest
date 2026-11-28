"""Credentials do not follow redirects, and are read only from where they live.

Three fixes from the pre-production pass, all of them gaps between a decision
already taken and the places it was applied.
"""

import http.server
import threading
import urllib.error

import pytest

from artio_ingest_api import secretref


class _Redirector(http.server.BaseHTTPRequestHandler):
    """Answers every request with a redirect to somewhere else."""

    def do_GET(self):  # noqa: N802 - BaseHTTPRequestHandler's spelling
        self.send_response(302)
        self.send_header("Location", "http://169.254.169.254/latest/meta-data/")
        self.end_headers()

    def log_message(self, *_):
        return


@pytest.fixture
def redirecting():
    server = http.server.HTTPServer(("127.0.0.1", 0), _Redirector)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield f"http://127.0.0.1:{server.server_port}"
    server.shutdown()


def test_a_credential_carrying_request_refuses_a_redirect(redirecting):
    """CPython copies request headers onto the redirected request.

    So a 302 from the Vault address sends X-Vault-Token to whatever host the
    response names — 169.254.169.254 in this test, which on a cloud instance
    is the metadata service. The Go clients were hardened against exactly this
    in the 2026-09-09 assessment; the Python one was not in that sweep.
    """
    import urllib.request

    req = urllib.request.Request(redirecting + "/v1/secret/data/x")
    req.add_header("X-Vault-Token", "s.notarealtoken")

    with pytest.raises(urllib.error.HTTPError) as caught:
        secretref.opener().open(req, timeout=5)

    assert caught.value.code == 302
    assert "another host" in str(caught.value)


def test_a_file_reference_cannot_leave_the_directories_credentials_live_in(monkeypatch, tmp_path):
    """An API administrator is not meant to be a host operator.

    In a pod the difference between those two is
    /var/run/secrets/kubernetes.io/serviceaccount/token — the cluster's own
    identity. A file: reference used to read anything the process could.
    """
    monkeypatch.setenv("ARTIO_SECRET_FILE_ROOTS", str(tmp_path))
    outside = tmp_path.parent / "outside.txt"
    outside.write_text("not a credential of yours")

    with pytest.raises(ValueError, match="outside the directories"):
        secretref.resolve(f"file:{outside}")


def test_a_symlink_is_judged_by_where_it_lands(monkeypatch, tmp_path):
    """Resolved before the check, like browse.ensure_within_roots.

    A link inside the allowed directory pointing out of it is the obvious way
    past a check that looked at the path as written.
    """
    monkeypatch.setenv("ARTIO_SECRET_FILE_ROOTS", str(tmp_path))
    target = tmp_path.parent / "elsewhere.txt"
    target.write_text("secret")
    link = tmp_path / "looks-local"
    link.symlink_to(target)

    with pytest.raises(ValueError, match="outside the directories"):
        secretref.resolve(f"file:{link}")


def test_an_ordinary_mounted_secret_still_resolves(monkeypatch, tmp_path):
    """The positive half.

    Confinement that refused every real secret mount would be worse than the
    problem: the Kubernetes pattern is a file under /run/secrets, and those
    are the defaults.
    """
    monkeypatch.setenv("ARTIO_SECRET_FILE_ROOTS", str(tmp_path))
    secret = tmp_path / "dsn"
    secret.write_text("postgres://app:pw@db/claims\n")

    assert secretref.resolve(f"file:{secret}") == "postgres://app:pw@db/claims"


def test_the_defaults_are_where_kubernetes_mounts_secrets():
    """Asserted on the declaration, not on the resolved paths.

    secret_roots() resolves, and on macOS /var is a symlink to /private/var —
    so the resolved list says /private/var/run/secrets and a test comparing
    strings against it fails on a developer's laptop while passing in a
    container. What is being checked is which directories were chosen.
    """
    assert "/run/secrets" in secretref.DEFAULT_SECRET_ROOTS
    assert "/var/run/secrets" in secretref.DEFAULT_SECRET_ROOTS


def test_state_agrees_with_resolve(monkeypatch, tmp_path):
    """Or the page says "resolved" for a path the run will refuse."""
    monkeypatch.setenv("ARTIO_SECRET_FILE_ROOTS", str(tmp_path))
    outside = tmp_path.parent / "outside2.txt"
    outside.write_text("x")

    assert secretref.state(f"file:{outside}") == "unresolvable"
