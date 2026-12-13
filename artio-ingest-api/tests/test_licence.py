"""The licence gate, and the record a downgrade has to carry.

§4.4's trap: a user classifies a card column PCI, has no vault licence, gets
FPE, and believes they are descoped. They are not. Everything here exists to
make that outcome impossible rather than merely discouraged.
"""
import pytest

from artio_ingest_api import licence


@pytest.fixture(autouse=True)
def clean_env(monkeypatch):
    monkeypatch.delenv(licence.VAULT_URI_ENV, raising=False)
    monkeypatch.delenv(licence.VAULT_LICENCE_ENV, raising=False)


def test_no_vault_is_not_licensed():
    state = licence.state()
    assert not state.licensed
    assert not state.vault_configured
    # The message has to say what to do, not merely that something is absent.
    assert licence.VAULT_URI_ENV in state.detail


def test_both_halves_are_required(monkeypatch):
    monkeypatch.setenv(licence.VAULT_URI_ENV, "https://vault.internal:8200")
    assert not licence.state().licensed, "an endpoint without a licence is not licensed"

    monkeypatch.delenv(licence.VAULT_URI_ENV)
    monkeypatch.setenv(licence.VAULT_LICENCE_ENV, "abc")
    assert not licence.state().licensed, "a licence with no endpoint reaches nothing"


def test_licensed_when_both_are_present(monkeypatch):
    monkeypatch.setenv(licence.VAULT_URI_ENV, "https://vault.internal:8200")
    monkeypatch.setenv(licence.VAULT_LICENCE_ENV, "abc")
    state = licence.state()
    assert state.licensed and state.vault_configured
    assert state.vault_uri == "https://vault.internal:8200"


def test_whitespace_is_not_a_licence(monkeypatch):
    monkeypatch.setenv(licence.VAULT_URI_ENV, "  ")
    monkeypatch.setenv(licence.VAULT_LICENCE_ENV, "  ")
    assert not licence.state().licensed


def test_pci_with_fpe_is_the_downgrade():
    assert licence.needs_downgrade({"class": "pci", "mode": "fpe"})


def test_the_ordinary_cases_are_not_downgrades():
    # A PII column pseudonymised on purpose is the free tier working, not a
    # compromise, and flagging it would make the real warning ignorable.
    assert not licence.needs_downgrade({"class": "pii", "mode": "fpe"})
    assert not licence.needs_downgrade({"class": "pci", "mode": "vault-token"})
    assert not licence.needs_downgrade({"class": "pii", "mode": "none"})


def test_an_incomplete_acknowledgement_does_not_count():
    col = {"class": "pci", "mode": "fpe"}
    assert not licence.downgrade_complete(col)
    missing = licence.missing_downgrade_fields(col)
    assert "acknowledged_by" in missing and "acknowledged_at" in missing

    col.update({
        "downgraded_from": "vault-token",
        "downgrade_reason": "no_licensed_vault",
        "descoping": "none",
        "acknowledged_by": "   ",          # a name that is not a name
        "acknowledged_at": "2026-08-15T00:00:00Z",
    })
    assert not licence.downgrade_complete(col)
    assert "acknowledged_by" in licence.missing_downgrade_fields(col)

    col["acknowledged_by"] = "data-owner"
    assert licence.downgrade_complete(col)
    assert licence.missing_downgrade_fields(col) == []


def test_descoping_must_say_none_explicitly():
    """Presence rather than absence: the contract states it is not descoped."""
    col = {
        "class": "pci", "mode": "fpe",
        "downgraded_from": "vault-token",
        "downgrade_reason": "no_licensed_vault",
        "acknowledged_by": "data-owner",
        "acknowledged_at": "2026-08-15T00:00:00Z",
    }
    assert not licence.downgrade_complete(col)
    assert "descoping: none" in licence.missing_downgrade_fields(col)


def test_a_downgrade_stays_a_downgrade_after_a_licence_is_bought(monkeypatch):
    """The record is of what was decided, not of today's environment."""
    monkeypatch.setenv(licence.VAULT_URI_ENV, "https://vault.internal:8200")
    monkeypatch.setenv(licence.VAULT_LICENCE_ENV, "abc")
    assert licence.state().licensed
    assert licence.needs_downgrade({"class": "pci", "mode": "fpe"})
