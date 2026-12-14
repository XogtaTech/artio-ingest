"""Publishing a contract, against a host that answers like the real ones.

There is no token here and no repository to write to, so the provider is stood
up locally and pointed at with api_base — the field GitHub Enterprise and
Bitbucket Server already need. What is exercised is the part that is ours: the
order of the calls, create-versus-update, branch creation for a pull request,
and what the author is told when the host says no.
"""
from __future__ import annotations

import json
import os
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest

from artio_ingest_api import remotes


class Host(BaseHTTPRequestHandler):
    """A recording stand-in. Routes are matched in the order declared."""

    calls: list[tuple[str, str, dict]] = []
    files: set[str] = set()          # paths that already exist
    branches: set[str] = {"main"}
    fail: dict[tuple[str, str], tuple[int, dict]] = {}

    def log_message(self, *args):    # keep pytest output readable
        pass

    def _body(self) -> dict:
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n).decode() if n else ""
        if not raw:
            return {}
        if self.headers.get("Content-Type", "").startswith("application/json"):
            return json.loads(raw)
        return {k: v[0] for k, v in urllib.parse.parse_qs(raw).items()}

    def _send(self, code: int, payload: dict) -> None:
        raw = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def handle_one(self, method: str) -> None:
        path, _, query = self.path.partition("?")
        body = self._body()
        Host.calls.append((method, path, {**body, "_query": query}))

        if (method, path) in Host.fail:
            code, payload = Host.fail[(method, path)]
            return self._send(code, payload)

        # --- GitHub ---
        if path.startswith("/repos/") and "/git/ref/heads/" in path:
            branch = path.split("/git/ref/heads/")[1]
            if branch not in Host.branches:
                return self._send(404, {"message": "Not Found"})
            return self._send(200, {"object": {"sha": "basesha"}})
        if path.endswith("/git/refs") and method == "POST":
            name = body["ref"].removeprefix("refs/heads/")
            if name in Host.branches:
                return self._send(422, {"message": "Reference already exists"})
            Host.branches.add(name)
            return self._send(201, {})
        if "/contents/" in path:
            if method == "GET":
                if path not in Host.files:
                    return self._send(404, {"message": "Not Found"})
                return self._send(200, {"sha": "blobsha"})
            Host.files.add(path)
            return self._send(200, {
                "content": {"html_url": f"https://example.test{path}"},
                "commit": {"html_url": "https://example.test/commit/1"}})
        if path.endswith("/pulls"):
            if method == "GET":
                return self._send(200, [{"html_url": "https://example.test/pr/9"}])
            return self._send(201, {"html_url": "https://example.test/pr/1"})

        # --- Bitbucket ---
        if "/refs/branches" in path:
            if method == "GET":
                name = path.split("/refs/branches/")[1]
                if name not in Host.branches:
                    return self._send(404, {"error": {"message": "no branch"}})
                return self._send(200, {"target": {"hash": "basehash"}})
            Host.branches.add(body["name"])
            return self._send(201, {})
        if path.endswith("/src"):
            return self._send(201, {})
        if path.endswith("/pullrequests"):
            return self._send(201, {
                "links": {"html": {"href": "https://example.test/bb/pr/1"}}})

        self._send(404, {"message": "Not Found"})

    def do_GET(self): self.handle_one("GET")
    def do_POST(self): self.handle_one("POST")
    def do_PUT(self): self.handle_one("PUT")


@pytest.fixture()
def host():
    Host.calls, Host.files, Host.branches, Host.fail = [], set(), {"main"}, {}
    server = HTTPServer(("127.0.0.1", 0), Host)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    os.environ["ARTIO_TEST_TOKEN"] = "t0ken"
    yield f"http://127.0.0.1:{server.server_port}"
    server.shutdown()
    os.environ.pop("ARTIO_TEST_TOKEN", None)


def github(base: str, **kw) -> remotes.Remote:
    return remotes.Remote(provider="github", repo="acme/pipes",
                          token_env="ARTIO_TEST_TOKEN", api_base=base, **kw)


def paths(method: str | None = None) -> list[str]:
    return [p for m, p, _ in Host.calls if method is None or m == method]


def test_push_creates_then_updates(host):
    """The second push of the same contract must carry the blob it replaces.

    Without the sha GitHub rejects the update, so a contract could be published
    once and never corrected — the failure nobody sees until the first fix.
    """
    out = remotes.publish(github(host), "orders.yaml", "run: {}",
                          mode="push", message="Contract orders")
    assert out["branch"] == "main" and out["replaced"] is False
    assert "sha" not in Host.calls[-1][2]

    remotes.publish(github(host), "orders.yaml", "run: {}\n",
                    mode="push", message="Contract orders")
    assert Host.calls[-1][2]["sha"] == "blobsha"
    assert Host.calls[-1][2]["branch"] == "main"


def test_push_stays_on_the_configured_branch(host):
    """A push aimed at a branch nobody asked for is a lost commit."""
    out = remotes.publish(github(host), "orders.yaml", "run: {}", mode="push",
                          message="m", branch="somewhere-else")
    assert out["branch"] == "main"


def test_pull_request_branches_first(host):
    out = remotes.publish(github(host), "orders.yaml", "run: {}", mode="pr",
                          message="Contract orders")
    assert out["branch"] == "contract/orders"
    assert out["pull_request"] == "https://example.test/pr/1"
    assert "/repos/acme/pipes/git/refs" in paths("POST")
    # The file lands on the new branch, not the base one.
    put = [c for c in Host.calls if c[0] == "PUT"][0]
    assert put[2]["branch"] == "contract/orders"


def test_second_pull_request_reuses_the_open_one(host):
    """Fixing a review comment publishes again onto the same branch.

    The branch and the PR both already exist, and both refusals are the normal
    path rather than an error to show the author.
    """
    remotes.publish(github(host), "orders.yaml", "a", mode="pr", message="m")
    Host.fail[("POST", "/repos/acme/pipes/pulls")] = (
        422, {"errors": [{"message": "A pull request already exists"}]})
    out = remotes.publish(github(host), "orders.yaml", "b", mode="pr",
                          message="m")
    assert out["pull_request"] == "https://example.test/pr/9"


def test_missing_token_says_which_variable(host):
    r = github(host, )
    r.token_env = "NOT_SET_ANYWHERE"
    with pytest.raises(remotes.RemoteError) as exc:
        remotes.publish(r, "orders.yaml", "x", mode="push", message="m")
    assert "$NOT_SET_ANYWHERE" in str(exc.value)


def test_refusal_names_the_token_and_not_the_payload(host):
    Host.fail[("GET", "/repos/acme/pipes/contents/contracts/orders.yaml")] = (
        403, {"message": "Resource not accessible by personal access token"})
    with pytest.raises(remotes.RemoteError) as exc:
        remotes.publish(github(host), "orders.yaml", "secret: yes",
                        mode="push", message="m")
    said = str(exc.value)
    assert "refused the token (403)" in said
    assert "write access" in said
    assert "t0ken" not in said and "secret" not in said


def test_missing_base_branch_is_named(host):
    with pytest.raises(remotes.RemoteError) as exc:
        remotes.publish(github(host, branch="trunk"), "orders.yaml", "x",
                        mode="pr", message="m")
    assert "'trunk' does not exist" in str(exc.value)


def test_bitbucket_publishes_through_its_own_shape(host):
    r = remotes.Remote(provider="bitbucket", repo="acme/pipes",
                       token_env="ARTIO_TEST_TOKEN", api_base=host,
                       username="operator")
    out = remotes.publish(r, "orders.yaml", "run: {}", mode="pr", message="m")
    assert out["pull_request"] == "https://example.test/bb/pr/1"
    src = [c for c in Host.calls if c[1].endswith("/src")][0]
    # The file is a form field named by its path — Bitbucket's shape, not JSON.
    assert src[2]["contracts/orders.yaml"] == "run: {}"
    assert src[2]["branch"] == "contract/orders"


def test_settings_never_hold_the_token(tmp_path):
    store = remotes.RemoteStore(path=tmp_path / "remote.json")
    store.set(remotes.Remote(repo="acme/pipes", token_env="GH"))
    written = (tmp_path / "remote.json").read_text()
    assert "token_env" in written and '"token"' not in written

    again = remotes.RemoteStore(path=tmp_path / "remote.json")
    assert again.get().repo == "acme/pipes"


def test_a_token_left_in_the_file_is_not_read_back(tmp_path):
    """Somebody hand-edits one in. It must not become a stored credential."""
    p = tmp_path / "remote.json"
    p.write_text(json.dumps({"remote": {"repo": "acme/pipes",
                                        "token": "ghp_reallysecret"}}))
    store = remotes.RemoteStore(path=p)
    assert store.get().repo == "acme/pipes"
    assert not hasattr(store.get(), "token_value")
    store.set(store.get())
    assert "ghp_reallysecret" not in p.read_text()


def test_a_lost_pull_request_lookup_does_not_fail_the_publish(host):
    """The commit landed. Only the link to the PR is unknown.

    Reporting a failure here would have somebody publish again over work that
    is already in the repository.
    """
    remotes.publish(github(host), "orders.yaml", "a", mode="pr", message="m")
    Host.fail[("POST", "/repos/acme/pipes/pulls")] = (
        422, {"errors": [{"message": "A pull request already exists"}]})
    Host.fail[("GET", "/repos/acme/pipes/pulls")] = (500, {"message": "boom"})
    out = remotes.publish(github(host), "orders.yaml", "b", mode="pr",
                          message="m")
    assert out["pull_request"] == ""
    assert out["branch"] == "contract/orders"


def test_a_token_can_be_pointed_at_a_file(host, tmp_path):
    """It is their machine and the token is usually already on it.

    Written by gh, or by a password manager, or by hand — pointing at it beats
    copying it into a second place that then has to be kept in step.
    """
    keyfile = tmp_path / "gh-token"
    keyfile.write_text("t0ken\n")          # trailing newline, as a file has
    r = github(host)
    r.token_env = ""
    r.token_file = str(keyfile)
    assert r.token() == "t0ken"
    out = remotes.publish(r, "orders.yaml", "run: {}", mode="push", message="m")
    assert out["branch"] == "main"


def test_the_variable_wins_over_the_file(host, tmp_path):
    """A shell that exports one is the more recent intent of the two."""
    stale = tmp_path / "old-token"
    stale.write_text("stale")
    r = github(host)
    r.token_file = str(stale)
    assert r.token() == "t0ken"


def test_pointing_nowhere_is_refused_when_it_is_set_up(host):
    r = github(host)
    r.token_env = ""
    r.token_file = ""
    assert "point at the token" in " ".join(r.problems())


def test_an_unreadable_file_says_which_file(host, tmp_path):
    r = github(host)
    r.token_env = ""
    r.token_file = str(tmp_path / "not-there")
    with pytest.raises(remotes.RemoteError) as exc:
        remotes.publish(r, "orders.yaml", "x", mode="push", message="m")
    assert "not-there could not be read" in str(exc.value)


def test_the_token_variable_is_a_secret(monkeypatch, tmp_path):
    """token_env is read as every Artio secret is: NAME_FILE, or the plain
    variable only when opted in; refused, the reason is what where() says."""
    r = remotes.Remote(repo="acme/pipes", token_env="ARTIO_TEST_GH")
    monkeypatch.delenv("ARTIO_ALLOW_ENV_SECRETS", raising=False)
    monkeypatch.setenv("ARTIO_TEST_GH", "t0ken")
    assert r.token() is None
    assert "ARTIO_TEST_GH_FILE" in r.where() and "t0ken" not in r.where()
    monkeypatch.delenv("ARTIO_TEST_GH")
    f = tmp_path / "gh"
    f.write_text("t0ken\n")
    f.chmod(0o600)
    monkeypatch.setenv("ARTIO_TEST_GH_FILE", str(f))
    assert r.token() == "t0ken"
