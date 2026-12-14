"""Secrets come from NAME_FILE by default; the variable only by opt-in."""
import logging
import os

import pytest

from artio_ingest_api import auth, secretenv, secretref


@pytest.fixture(autouse=True)
def _default_mode(monkeypatch):
    monkeypatch.delenv("ARTIO_ALLOW_ENV_SECRETS", raising=False)
    monkeypatch.delenv("ARTIO_REQUIRE_SECRET_FILES", raising=False)
    secretenv._warned.clear()


def _file(tmp_path, value, mode=0o400):
    p = tmp_path / "secret-{}".format(len(list(tmp_path.iterdir())))
    p.write_text(value + "\n")
    os.chmod(p, mode)
    return str(p)


def test_default_refuses_the_variable(monkeypatch):
    monkeypatch.setenv("ARTIO_SESSION_KEY", "k" * 48)
    with pytest.raises(RuntimeError) as exc:
        auth._session_key()
    msg = str(exc.value)
    assert "ARTIO_SESSION_KEY_FILE" in msg and "ARTIO_ALLOW_ENV_SECRETS=1" in msg
    assert "k" * 48 not in msg


def test_opt_in_allows_with_one_warning(monkeypatch, caplog):
    monkeypatch.setenv("ARTIO_ALLOW_ENV_SECRETS", "1")
    monkeypatch.setenv("PATIENT_DSN", "postgres://u:pw@db/x")
    with caplog.at_level(logging.WARNING):
        assert secretref.resolve("env:PATIENT_DSN") == "postgres://u:pw@db/x"
        assert secretref.resolve("env:PATIENT_DSN") == "postgres://u:pw@db/x"
    warnings = [r for r in caplog.records if "PATIENT_DSN_FILE" in r.getMessage()]
    assert len(warnings) == 1
    assert "pw@" not in warnings[0].getMessage()


def test_file_wins(monkeypatch, tmp_path):
    monkeypatch.setenv("ARTIO_SESSION_KEY_FILE", _file(tmp_path, "f" * 40))
    assert auth._session_key() == b"f" * 40
    monkeypatch.setenv("PATIENT_DSN_FILE", _file(tmp_path, "postgres://u:filepw@db/x"))
    monkeypatch.delenv("PATIENT_DSN", raising=False)
    assert secretref.state("env:PATIENT_DSN") == "resolved"


def test_refused_reference_is_unresolvable(monkeypatch):
    monkeypatch.setenv("PATIENT_DSN", "postgres://u:pw@db/x")
    assert secretref.state("env:PATIENT_DSN") == "unresolvable"
    with pytest.raises(secretenv.EnvRefused):
        secretref.resolve("env:PATIENT_DSN")


def test_require_beats_allow_and_bad_values_are_errors(monkeypatch):
    assert secretenv.strict({"ARTIO_ALLOW_ENV_SECRETS": "1", "ARTIO_REQUIRE_SECRET_FILES": "1"})
    assert not secretenv.strict({"ARTIO_ALLOW_ENV_SECRETS": "yes"})
    assert secretenv.strict({"ARTIO_REQUIRE_SECRET_FILES": "0"})
    with pytest.raises(secretenv.SecretError):
        secretenv.strict({"ARTIO_ALLOW_ENV_SECRETS": "maybe"})


def test_both_forms_and_loose_files_are_refused(tmp_path):
    p = _file(tmp_path, "x", 0o644)
    with pytest.raises(secretenv.SecretError):
        secretenv.get("K", {"K_FILE": p})
    q = tmp_path / "ok"
    q.write_text("y")
    os.chmod(q, 0o600)
    with pytest.raises(secretenv.SecretError):
        secretenv.get("K", {"K": "z", "K_FILE": str(q), "ARTIO_ALLOW_ENV_SECRETS": "1"})


def test_a_child_is_handed_its_secrets_as_owner_only_files(monkeypatch):
    """artio-extract and artio-load refuse a plain PARQ_DSN or a
    credential-bearing PUSHPARQ_CATALOG_PROPS, so the API hands them over as
    NAME_FILE: a file only this user can read, gone when the child is."""
    import os
    import stat
    import sys
    from artio_ingest_api import sources

    base = {"PATH": "/bin", "PARQ_DSN": "inherited", "PARQ_DSN_FILE": "/inherited"}
    with secretenv.child_env({"PARQ_DSN": "postgres://u:pw@db/x"}, base) as env:
        assert "PARQ_DSN" not in env and env["PATH"] == "/bin"
        path = env["PARQ_DSN_FILE"]
        assert path != "/inherited"
        assert secretenv.read_file(path) == "postgres://u:pw@db/x"
        if sys.platform != "win32":
            assert stat.S_IMODE(os.stat(path).st_mode) == 0o600
            assert stat.S_IMODE(os.stat(os.path.dirname(path)).st_mode) == 0o700
    assert not os.path.exists(path) and not os.path.exists(os.path.dirname(path))

    with sources._dsn_env("postgres://u:pw@db/x") as env:
        assert "PARQ_DSN" not in env
        assert secretenv.read_file(env["PARQ_DSN_FILE"]) == "postgres://u:pw@db/x"

    with secretenv.child_env({}, {"A": "1"}) as env:
        assert env == {"A": "1"}
