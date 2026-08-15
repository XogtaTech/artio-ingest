"""Whether a licensed vault is available to author against.

secure-ingestion-design.md §8.1 makes `vault-token` the paid tier: it activates
when a licensed vault endpoint is configured. ui-integration-design.md §4.4 says
where that check may live — "the licence check lives in the UI and in contract
validation; the engine only obeys" — and, just as importantly, where it may not:

    tokstage must never evaluate a licence or a fallback at runtime. The mode is
    baked into the contract at authoring time and executed literally.

The reason is that "no licensed vault" and "vault unreachable" look identical to
a runtime check and demand opposite answers. The first is a design-time fact and
authoring an FPE contract knowingly is legitimate; the second is a mid-run
failure and must abort. A fallback in the run path would collapse the two, and a
`vault-token` contract could then quietly produce FPE during an outage — which
would make the fail-closed claim false.

So this module answers one question, at authoring time only, and nothing on the
run path imports it.

The licence is a property of the deployment rather than of a pipeline: one site
either has bought the vault or has not. It is read from the environment for the
same reason connections and catalogs hold credentials by reference — the value
is never persisted to a file this tool writes.
"""

from __future__ import annotations

import os
from dataclasses import dataclass

# The vault endpoint this site is licensed to use, and the licence itself.
VAULT_URI_ENV = "SNOOK_VAULT_URI"
VAULT_LICENCE_ENV = "SNOOK_VAULT_LICENCE"


@dataclass
class Licence:
    """What the authoring UI is allowed to offer."""

    licensed: bool
    vault_configured: bool
    vault_uri: str | None
    detail: str

    def to_dict(self) -> dict:
        return {
            "licensed": self.licensed,
            "vault_configured": self.vault_configured,
            "vault_uri": self.vault_uri,
            "detail": self.detail,
            "vault_uri_env": VAULT_URI_ENV,
            "licence_env": VAULT_LICENCE_ENV,
        }


def state() -> Licence:
    """Report the licence position.

    Both halves are required. A vault endpoint with no licence is a deployment
    that has stood the service up without buying it, and an unusable licence
    with no endpoint is the same mistake in reverse; either way `vault-token`
    is not available and saying so plainly beats a contract that fails later.
    """
    uri = (os.environ.get(VAULT_URI_ENV) or "").strip()
    licence = (os.environ.get(VAULT_LICENCE_ENV) or "").strip()

    if uri and licence:
        return Licence(True, True, uri, "licensed vault configured")
    if uri and not licence:
        return Licence(
            False, True, uri,
            f"a vault endpoint is set but {VAULT_LICENCE_ENV} is empty, so "
            f"vault-token is not available")
    if licence and not uri:
        return Licence(
            False, False, None,
            f"a licence is set but {VAULT_URI_ENV} is empty, so there is no "
            f"vault to reach")
    return Licence(
        False, False, None,
        f"no licensed vault: set {VAULT_URI_ENV} and {VAULT_LICENCE_ENV} to "
        f"enable vault-token")


# The fields §4.4 requires on a PCI column that had to be downgraded, and the
# only values any of them may take.
DOWNGRADE_FROM = "vault-token"
DOWNGRADE_REASON = "no_licensed_vault"
DOWNGRADE_DESCOPING = "none"


def needs_downgrade(column: dict) -> bool:
    """Whether this column is a PCI column being protected by FPE.

    Deliberately independent of the current licence state. A contract authored
    without a vault keeps its downgrade block after one is bought, and the
    record of who accepted what stays true; re-deciding it from today's
    environment would let the evidence change by itself.

    `class: pci` with `mode: fpe` is a contradiction on its face — pci's default
    mode is vault-token — so it has to be recorded as a deliberate exception
    rather than inferred. snook-run refuses a contract that carries the
    combination without the block, which is what makes the loudness
    machine-enforced rather than UI decoration.
    """
    return column.get("class") == "pci" and column.get("mode") == "fpe"


def downgrade_complete(column: dict) -> bool:
    """Whether the acknowledgement is present and says what it must."""
    return (
        column.get("downgraded_from") == DOWNGRADE_FROM
        and column.get("downgrade_reason") == DOWNGRADE_REASON
        and column.get("descoping") == DOWNGRADE_DESCOPING
        and bool((column.get("acknowledged_by") or "").strip())
        and bool((column.get("acknowledged_at") or "").strip())
    )


def missing_downgrade_fields(column: dict) -> list[str]:
    """Which parts of the acknowledgement are absent, for a useful message."""
    missing = []
    if column.get("downgraded_from") != DOWNGRADE_FROM:
        missing.append(f"downgraded_from: {DOWNGRADE_FROM}")
    if column.get("downgrade_reason") != DOWNGRADE_REASON:
        missing.append(f"downgrade_reason: {DOWNGRADE_REASON}")
    if column.get("descoping") != DOWNGRADE_DESCOPING:
        missing.append(f"descoping: {DOWNGRADE_DESCOPING}")
    if not (column.get("acknowledged_by") or "").strip():
        missing.append("acknowledged_by")
    if not (column.get("acknowledged_at") or "").strip():
        missing.append("acknowledged_at")
    return missing
