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

Types come from whoever actually knows. `display:cat0:x10` is a source
descriptor — it says the copybook declared PIC X(10) — and it answers neither
"what is in the file" nor "what is in the table". Showing it under a heading
that says *destination* is not imprecise, it is false: the destination holds a
string.

So artio-extract records the type it wrote (`utf8`) and that type's Iceberg
spelling (`string`) from the writer's own schema, and both travel in the
contract. The destination type here is the live table's when the table exists —
ground truth beats derivation — and the recorded plan when it does not. When
neither is available it stays unknown rather than being guessed at, because a
plausible-looking type is indistinguishable from a known one.
"""

from __future__ import annotations

import urllib.error
import urllib.parse
import urllib.request
import json
import time

from . import egressproxy

# Protection modes, and what each does to the value that lands.
#
# "none" is a mode, not a gap. A column can be personal data and carried in the
# clear — a person's name almost always is — and the difference between that and
# an unclassified column is the whole point of recording it.
MODE_EFFECT = {
    "vault-token": "replaced with a token; the value is held in the vault",
    "fpe": "encrypted in place, preserving format and length",
    "none": "carried in the clear; classified, not protected",
}


# A catalog that is not answering answers slowly, and the authoring UI asks on
# every open. Remembering the failure for a short while keeps one unreachable
# host from costing a timeout per page view, while still noticing when it comes
# back.
_UNREACHABLE: dict[str, float] = {}
_UNREACHABLE_TTL = 30.0


def _open(url: str, timeout: float):
    """GET url, through the proxy egressproxy names for it (or direct)."""
    # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- the caller limits the scheme to http(s)
    return egressproxy.opener().open(url, timeout=timeout)  # nosec B310 -- the caller limits the scheme to http(s)


def live_table_columns(
    catalog_uri: str, table: str, timeout: float = 1.5
) -> tuple[dict | None, str | None]:
    """Columns of the destination table as it exists right now.

    Ground truth beats derivation: if the table is there, what it actually
    contains is a better answer than anything reconstructed from the contract.

    Returns (columns, unreachable_reason). Both None means "no table yet",
    which is a normal state — nothing in this platform creates one, so a
    pipeline that has never run has no destination to describe. A reason means
    the question could not be asked at all, which is a different thing and used
    to be reported identically: the screen said the destination type was
    unknown whether the table was absent or the catalog was down.
    """
    if not catalog_uri or not table or "." not in table:
        return None, None
    # The URI comes from the draft, which an API caller writes: only an
    # Iceberg REST catalog over HTTP(S) is asked, never file:// or ftp://.
    if urllib.parse.urlsplit(catalog_uri).scheme.lower() not in ("http", "https"):
        return None, f"catalog URI {catalog_uri!r} is not http(s)"
    namespace, name = table.rsplit(".", 1)
    url = (f"{catalog_uri.rstrip('/')}/v1/namespaces/{urllib.parse.quote(namespace, safe='')}"
           f"/tables/{urllib.parse.quote(name, safe='')}")

    host = catalog_uri.rstrip("/")
    failed_at = _UNREACHABLE.get(host)
    if failed_at is not None and (time.monotonic() - failed_at) < _UNREACHABLE_TTL:
        return None, f"catalog {host} was unreachable moments ago"

    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- draft's catalog_uri, scheme limited to http(s) above; namespace/table are percent-quoted
        with _open(url, timeout=timeout) as response:  # nosec B310 -- draft's catalog_uri, scheme limited to http(s) above
            doc = json.load(response)
    except urllib.error.HTTPError as e:
        # The catalog answered. 404 is the ordinary "no table yet".
        _UNREACHABLE.pop(host, None)
        if e.code == 404:
            return None, None
        return None, f"catalog {host} returned {e.code}"
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, OSError) as e:
        _UNREACHABLE[host] = time.monotonic()
        return None, f"catalog {host} unreachable: {e}"

    _UNREACHABLE.pop(host, None)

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
            }, None
    return None, None


def build(draft: dict, table_columns: dict | None = None,
          catalog_error: str | None = None) -> dict:
    """Join source columns, aliases, classification and the live table."""
    classified = {
        c["name"]: c for c in draft.get("tokenization_columns") or []
    }
    rows = []
    for field in draft.get("fields") or []:
        source_name = field.get("name", "")
        alias = field.get("target") or None
        target_name = alias or source_name

        # A skipped column has no destination, so it is never matched against
        # the table — otherwise it would show as "not on table", which reads
        # like a fault rather than the intent.
        live = (
            None if field.get("skip")
            else (table_columns or {}).get(target_name.lower())
        )
        token = classified.get(source_name)

        # The physical type is the legible one: `utf8` means something to a
        # reader who has never seen a COBOL PIC clause. The raw descriptor is
        # kept alongside rather than dropped — it is what drift is measured on,
        # so it has to stay inspectable.
        skipped = bool(field.get("skip"))
        rows.append({
            "skip": skipped,
            "source_name": source_name,
            "source_type": field.get("physical_type") or field.get("type"),
            "source_descriptor": field.get("type"),
            "nullable": field.get("nullable"),
            "alias": alias,
            "target_name": target_name,
            # Live table first, then the type artio-extract recorded when it
            # wrote the file, then unknown. Never a guess.
            "target_type": (live["type"] if live else field.get("iceberg_type")) or None,
            "target_type_source": ("table" if live else ("planned" if field.get("iceberg_type") else None)),
            "in_table": live is not None,
            "data_class": (token or {}).get("class"),
            "mode": (token or {}).get("mode"),
            "tweak_scope": (token or {}).get("tweak_scope"),
            "classified_by": (token or {}).get("classified_by"),
            "effect": MODE_EFFECT.get((token or {}).get("mode", "")),
            "generated": False,
            "value": None,
        })

    # Added columns: destination columns with no source behind them. Listed
    # with the rest because the question the table answers is "what is in the
    # destination", and a column whose origin is a contract literal rather than
    # a source column is still in the destination.
    for added in draft.get("added_columns") or []:
        name = added.get("name", "")
        live = (table_columns or {}).get(name.lower())
        rows.append({
            "skip": False,
            "generated": True,
            "source_name": None,
            "source_type": None,
            "source_descriptor": None,
            "nullable": True,
            "alias": None,
            "target_name": name,
            "target_type": (live["type"] if live else added.get("type")) or None,
            "target_type_source": "table" if live else "planned",
            "in_table": live is not None,
            "value": added.get("value"),
            "data_class": None,
            "mode": None,
            "tweak_scope": None,
            "classified_by": None,
            "effect": None,
        })

    # A column on the table that no source column targets. Worth surfacing:
    # it is either a column the pipeline stopped writing, or a rename that
    # landed somewhere nobody expected.
    targeted = {r["target_name"].lower() for r in rows if not r["skip"]}
    extra = [
        col for key, col in (table_columns or {}).items() if key not in targeted
    ]

    return {
        "columns": rows,
        "table_exists": table_columns is not None,
        "catalog_error": catalog_error,
        "unmatched_table_columns": extra,
        # Protected and classified are counted apart, because they are
        # different facts and the gap between them is what somebody reviewing
        # this needs to see.
        "tokenized": sum(
            1 for r in rows if r["mode"] in ("vault-token", "fpe") and not r["skip"]),
        "classified": sum(1 for r in rows if r["data_class"] and not r["skip"]),
        "unprotected": sum(
            1 for r in rows if r["data_class"] and r["mode"] == "none" and not r["skip"]),
        "renamed": sum(1 for r in rows if r["alias"] and not r["skip"]),
        "skipped": sum(1 for r in rows if r["skip"]),
        "added": sum(1 for r in rows if r["generated"]),
    }
