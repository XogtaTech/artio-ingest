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
