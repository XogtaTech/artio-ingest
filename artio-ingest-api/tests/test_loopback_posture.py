"""ARTIO_AUTH=none answers this machine, and refuses the network.

The default mode has always been described as a loopback posture — the comment
beside `artio_auth.install(app)` in app.py says so, and the security
assessment's deployment notes say "do not expose ARTIO_AUTH=none as a shared
network service". Neither was a mechanism. The posture held while everyone
remembered it, and the way it stops holding needs nobody to make a mistake: a
container binds 0.0.0.0 because that is what containers do, and the default
goes on meaning "no authentication" while quietly ceasing to mean "loopback".

What that would serve is the point. With no ARTIO_BROWSE_ROOTS set,
browse.roots() returns the home directory and the working directory, and this
API lists directories and samples file contents inside its roots. ~/.ssh,
~/.aws, ~/.kube and ~/.config/gcloud are all under the first one.
"""

import importlib

import pytest
from fastapi.testclient import TestClient


def _client(monkeypatch, host: str, **env) -> TestClient:
    monkeypatch.setenv("ARTIO_AUTH", "none")
    # conftest accepts an unauthenticated network request for the rest of the
    # suite. This file is where that acceptance is the thing under test, so it
    # starts from the default a deployment gets.
    monkeypatch.delenv("ARTIO_ACCEPT_UNAUTHENTICATED_NETWORK", raising=False)
    for k, v in env.items():
        monkeypatch.setenv(k, v)
    from artio_ingest_api import app as app_module
    importlib.reload(app_module)

    # TestClient presents 'testclient' as the peer address by default, which
    # is neither loopback nor a real remote. Setting it explicitly is what
    # makes this a test of where the request came from rather than of a
    # default in somebody else's library.
    return TestClient(app_module.app, client=(host, 51234))


PROBES = ("/v1/connections", "/v1/catalogs")


def test_a_remote_request_is_refused(monkeypatch):
    client = _client(monkeypatch, "203.0.113.7")

    for path in PROBES:
        response = client.get(path)
        assert response.status_code == 403, (
            f"{path} answered {response.status_code} to a request from the "
            "network with no authentication configured")
        assert "loopback" in response.text


def test_loopback_still_works(monkeypatch):
    """The positive half.

    Without it, a gate that refused everything would pass the test above and
    break the only posture this mode exists to serve.
    """
    for host in ("127.0.0.1", "::1"):
        client = _client(monkeypatch, host)
        for path in PROBES:
            assert client.get(path).status_code != 403, (
                f"{path} refused {host}, which is this machine")


def test_the_network_can_be_accepted_deliberately(monkeypatch):
    """The opt-out exists, and takes a decision rather than a default."""
    client = _client(monkeypatch, "203.0.113.7",
                     ARTIO_ACCEPT_UNAUTHENTICATED_NETWORK="true")

    for path in PROBES:
        assert client.get(path).status_code != 403


def test_a_forwarded_header_does_not_make_a_caller_local(monkeypatch):
    """The peer address comes from the connection, never from a header.

    X-Forwarded-For is written by whoever is talking. A check that read it
    would be satisfied by exactly the request it exists to refuse.
    """
    client = _client(monkeypatch, "203.0.113.7")

    for header in ("X-Forwarded-For", "X-Real-IP", "Forwarded"):
        response = client.get(PROBES[0], headers={header: "127.0.0.1"})
        assert response.status_code == 403, (
            f"{header} claiming loopback was believed")


def test_health_answers_the_network(monkeypatch):
    """A load balancer has to be able to see the service."""
    client = _client(monkeypatch, "203.0.113.7")

    assert client.get("/v1/health").status_code == 200
