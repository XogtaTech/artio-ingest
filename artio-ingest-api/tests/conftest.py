"""Shared fixtures.

`TestClient` presents "testclient" as the peer address, which is deliberately
not loopback — Starlette does not pretend a test request came from anywhere in
particular. That is the right default and it means the suite looks, to the
gate installed by artio_ingest_api.auth, exactly like a request off the network.

Since ARTIO_AUTH=none now serves loopback only, every test that drives an
endpoint through TestClient has to say which of the two things it is: a test
of an endpoint, or a test of the posture. This fixture makes the common case
the first one by accepting an unauthenticated network request, the same way a
deployment would have to say so out loud. test_loopback_posture.py deletes the
variable and is the place the posture itself is checked.
"""

import pytest


@pytest.fixture(autouse=True)
def _accept_testclient_as_a_caller(monkeypatch):
    monkeypatch.setenv("ARTIO_ACCEPT_UNAUTHENTICATED_NETWORK", "true")


@pytest.fixture(autouse=True)
def _allow_env_secrets_for_the_suite(monkeypatch):
    """The suite sets ARTIO_SESSION_KEY and env: references as plain
    variables, which is what most tests are about least. Secrets come from
    NAME_FILE by default; the suite opts in, as an operator would, and
    test_secretenv.py deletes the variable and checks the default."""
    monkeypatch.setenv("ARTIO_ALLOW_ENV_SECRETS", "1")
