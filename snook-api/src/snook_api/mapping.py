"""The column mapping: what each source column becomes in the destination.

Until now the UI could only show columns after a classification run, which meant
a pipeline loaded from disk displayed none of them — the one case where you most
want to look, because you did not write it.

Three things are joined here, and they come from three different places:

* the **source** columns, from the contract's own schema block;
* the **destination** name, which is the alias when the contract sets one and
  the source name otherwise;
* the **classification**, from the contract's tokenization block — recorded when
  somebody accepted it, not re-derived by guessing at the column names again.

The destination *type* is the honest gap. Nothing in this platform maps a source
type to an Iceberg type: `snook-load` checks names and says so in as many words
("type-level mapping is a later enhancement"), and there is no table creation at
all. So the type is reported from the live table when the table exists, and left
unknown when it does not, rather than invented here. A guessed type shown in a
column headed "target" would be indistinguishable from a known one.
"""

from __future__ import annotations

import urllib.error
import urllib.request
import json

# Tokenization modes, and what each does to the value that lands.
MODE_EFFECT = {
    "vault-token": "replaced with a token; the value is held in the vault",
    "fpe": "encrypted in place, preserving format and length",
}


def live_table_columns(catalog_uri: str, table: str, timeout: float = 3.0) -> dict | None:
    """Columns of the destination table as it exists right now, or None.

    Ground truth beats derivation: if the table is there, what it actually
    contains is a better answer than anything reconstructed from the contract.
    None means "no table yet", which is a normal state — nothing in this
    platform creates one, so a pipeline that has never run has no destination to
    describe.
    """
    if not catalog_uri or not table or "." not in table:
        return None
    namespace, name = table.rsplit(".", 1)
    url = f"{catalog_uri.rstrip('/')}/v1/namespaces/{namespace}/tables/{name}"
    try:
        with urllib.request.urlopen(url, timeout=timeout) as response:
            doc = json.load(response)
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, OSError):
        return None

    metadata = doc.get("metadata") or {}
    current = metadata.get("current-schema-id")
    for schema in metadata.get("schemas", []):
        if schema.get("schema-id") == current:
            return {
                f["name"].lower(): {
                    "name": f["name"],
                    "type": str(f.get("type")),
                    "required": bool(f.get("required")),
                }
                for f in schema.get("fields", [])
            }
    return None


def build(draft: dict, table_columns: dict | None = None) -> dict:
    """Join source columns, aliases, classification and the live table."""
    classified = {
        c["name"]: c for c in draft.get("tokenization_columns") or []
    }
    rows = []
    for field in draft.get("fields") or []:
        source_name = field.get("name", "")
        alias = field.get("target") or None
        target_name = alias or source_name

        live = (table_columns or {}).get(target_name.lower())
        token = classified.get(source_name)

        rows.append({
            "source_name": source_name,
            "source_type": field.get("type"),
            "nullable": field.get("nullable"),
            "alias": alias,
            "target_name": target_name,
            # None where the table does not exist yet, rather than a guess:
            # there is no source-type to Iceberg-type mapping in the platform.
            "target_type": live["type"] if live else None,
            "in_table": live is not None,
            "data_class": (token or {}).get("class"),
            "mode": (token or {}).get("mode"),
            "tweak_scope": (token or {}).get("tweak_scope"),
            "classified_by": (token or {}).get("classified_by"),
            "effect": MODE_EFFECT.get((token or {}).get("mode", "")),
        })

    # A column on the table that no source column targets. Worth surfacing:
    # it is either a column the pipeline stopped writing, or a rename that
    # landed somewhere nobody expected.
    targeted = {r["target_name"].lower() for r in rows}
    extra = [
        col for key, col in (table_columns or {}).items() if key not in targeted
    ]

    return {
        "columns": rows,
        "table_exists": table_columns is not None,
        "unmatched_table_columns": extra,
        "tokenized": sum(1 for r in rows if r["mode"]),
        "renamed": sum(1 for r in rows if r["alias"]),
    }
