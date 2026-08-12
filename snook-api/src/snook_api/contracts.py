"""Contract drafts: assemble, persist, validate.

# What was wrong with treating this as a classification tool

Classification produces the `tokenization` block. A contract has nine, and
`snook-run` will not execute one that is missing the others:

    contract  name  source  extract  schema  transfer
    destination  policy  dq  run  tokenization

The source is where the data comes from, the schema is what drift detection
compares every run against, the destination is where it lands and how it merges,
the flow decides which stages run at all. A tool that emits only the tokenization
block has authored a fragment and left the actual contract to be written by hand
— which is the work it was supposed to remove.

# Why drafts persist

Authoring is not one sitting. A schema gets read on Monday, a column is queried
with the business on Wednesday, the destination is agreed on Friday. Accepted
classification decisions in particular are the expensive part: each one is
supposed to represent a conversation with someone who knows the data, and losing
them to a browser reload asks for that conversation to happen twice — or, more
likely, to be skipped the second time.

So the whole draft is persisted, decisions included, and the file records who
accepted what.

# Why validation shells out

`snook-run validate` is the engine's own reader. Reimplementing its rules here
would produce a second opinion that drifts, and the failure mode is a UI that
blesses contracts the engine rejects. Better to ask the thing that will actually
run it.
"""

from __future__ import annotations

import json
import os
import pathlib
import shutil
import subprocess
import tempfile
from dataclasses import asdict, dataclass, field
from typing import Any

import yaml

from .store import state_dir

# Flows, from contract.go. Which blocks a contract needs depends on this.
FLOWS = ("extract-ingest", "extract-transfer-ingest", "transfer-ingest", "ingest-only")

# Connection kind -> contract source.kind.
#
# copybook and fixed both go to `unload`: both are COBOL-described records that
# snook-decode reads, differing only in code page. Mapping `fixed` to `files`
# (which an earlier version did) produced contracts the engine rejected, because
# a fixed-width mainframe extract is something you *extract*, not something
# already landed in object storage.
SOURCE_KIND = {
    "postgres": "sql", "mysql": "sql", "sqlite": "sql",
    "copybook": "unload", "fixed": "unload",
    "csv": "files", "jsonl": "files", "parquet": "files", "avro": "files",
}

# contract.go couples flow to source kind, symmetrically:
#
#   transfer-ingest / ingest-only            require source.kind files
#   extract-ingest / extract-transfer-ingest require a connected kind
#
# The rule is right — a file already sitting in object storage has nothing to
# extract, and a database table is not something you can ingest without reading
# it first. Offering the impossible combination only produces a contract the
# engine refuses, so the pairing is derived rather than chosen freely.
FLOWS_FOR_FILES = ("ingest-only", "transfer-ingest")
FLOWS_FOR_CONNECTED = ("extract-ingest", "extract-transfer-ingest")


def source_kind(conn_kind: str) -> str:
    return SOURCE_KIND.get(conn_kind, "files")


def flows_for(conn_kind: str) -> tuple[str, ...]:
    return (FLOWS_FOR_FILES if source_kind(conn_kind) == "files"
            else FLOWS_FOR_CONNECTED)


@dataclass
class Draft:
    """One contract being authored."""
    name: str
    connection: str | None = None
    flow: str = "extract-ingest"

    # Schema, as discovered. Carried on the draft rather than re-read, so a
    # reopened draft describes the schema it was authored against — a silent
    # re-read would hide exactly the drift the fingerprint exists to catch.
    fields: list[dict] = field(default_factory=list)

    # Accepted classification decisions. The expensive part.
    tokenization_columns: list[dict] = field(default_factory=list)
    vault: str = "vault-prod"
    requires_seed: bool = False
    luhn_scan: str | None = "fail"

    # Destination
    dest_format: str = "iceberg"
    dest_table: str | None = None
    catalog_provider: str = "rest"
    catalog_uri: str | None = None
    catalog_props_ref: str | None = None
    load_mode: str = "append"
    load_keys: list[str] = field(default_factory=list)

    # Extract
    watermark_column: str | None = None
    partition_column: str | None = None
    parallel: int = 0

    # Transfer, only for flows that transfer
    transfer_provider: str | None = None
    transfer_bucket: str | None = None
    transfer_dest_path: str | None = None
    transfer_auth_ref: str | None = None

    policy_schema_check: str = "fingerprint"
    policy_on_drift: str = "fail"
    dq_rules: list[dict] = field(default_factory=list)

    # Provenance
    accepted_by: str | None = None
    updated_at: str | None = None

    def to_dict(self) -> dict:
        return asdict(self)


def _classification_review_complete(draft: Draft) -> list[str]:
    """Reasons the classification step is not finished.

    A contract whose tokenization block was never reviewed is the failure §4.3
    describes: authoritative-looking and merely plausible.
    """
    problems = []
    if draft.tokenization_columns and not draft.accepted_by:
        problems.append(
            "tokenization columns are present but nobody is recorded as having "
            "accepted them — §4.3 requires a person, not a classifier output")
    return problems


def render(draft: Draft) -> dict[str, Any]:
    """Assemble the full contract document."""
    if not draft.connection:
        raise ValueError("a contract needs a source connection")

    from .store import ConnectionStore
    conn = ConnectionStore().get(draft.connection)
    if conn is None:
        raise ValueError(f"no connection {draft.connection!r}")

    doc: dict[str, Any] = {"contract": 1, "name": draft.name}

    # --- source ---------------------------------------------------------
    kind = source_kind(conn.kind)
    if kind == "sql":
        source: dict[str, Any] = {"kind": "sql", "engine": conn.kind}
        # A reference, never the credential. contract.go refuses a sql source
        # without one; store.py keeps the variable name for the same reason.
        source["dsn_ref"] = f"env:{conn.dsn_env}" if conn.dsn_env else "env:CHANGEME_DSN"
        if conn.table:
            source["table"] = conn.table
        if conn.query:
            source["query"] = conn.query
    elif kind == "unload":
        # A COBOL copybook is not a DB2 LOAD control card. Emitting one as the
        # other produced "parse loadcard: no INTO TABLE ( ... ) field list
        # found" at run time — a schema source the parser could not read.
        source = {"kind": "unload", "copybook": conn.copybook,
                  "data": conn.path, "code_page": conn.code_page}
    else:
        source = {"kind": "files", "path": conn.path}
    doc["source"] = source

    # Flow and source kind are coupled by the engine. Correcting an impossible
    # pairing here beats emitting a contract that will be refused: the author
    # picked a source, and the source decides what can be done with it.
    if draft.flow not in flows_for(conn.kind):
        draft.flow = flows_for(conn.kind)[0]

    # --- schema ---------------------------------------------------------
    if draft.fields:
        doc["schema"] = {"fields": draft.fields}

    # --- extract --------------------------------------------------------
    extract = {}
    if draft.watermark_column:
        extract["watermark_column"] = draft.watermark_column
    if draft.partition_column:
        extract["partition_column"] = draft.partition_column
    if draft.parallel:
        extract["parallel"] = draft.parallel
    if extract:
        doc["extract"] = extract

    # --- transfer -------------------------------------------------------
    if draft.flow in ("extract-transfer-ingest", "transfer-ingest"):
        doc["transfer"] = {
            "provider": draft.transfer_provider or "azure",
            "bucket": draft.transfer_bucket or "CHANGEME",
            "dest_path": draft.transfer_dest_path or "/",
            "auth_ref": draft.transfer_auth_ref or "env:CHANGEME_AUTH",
        }

    # --- destination ----------------------------------------------------
    catalog: dict[str, Any] = {"provider": draft.catalog_provider}
    if draft.catalog_uri:
        catalog["uri"] = draft.catalog_uri
    if draft.catalog_props_ref:
        catalog["props_ref"] = draft.catalog_props_ref
    destination: dict[str, Any] = {
        "format": draft.dest_format,
        "catalog": catalog,
        "table": draft.dest_table or draft.name,
        "load": {"mode": draft.load_mode},
    }
    if draft.load_mode in ("upsert", "scd2") and draft.load_keys:
        destination["load"]["keys"] = draft.load_keys
    doc["destination"] = destination

    doc["policy"] = {"schema_check": draft.policy_schema_check,
                     "on_drift": draft.policy_on_drift}
    if draft.dq_rules:
        doc["dq"] = {"rules": draft.dq_rules}
    if draft.flow:
        doc["run"] = {"flow": draft.flow}

    # --- tokenization ---------------------------------------------------
    if draft.tokenization_columns:
        block: dict[str, Any] = {"vault": draft.vault, "fail_policy": "closed"}
        if draft.requires_seed:
            block["requires_seed"] = True
        block["columns"] = draft.tokenization_columns
        if draft.luhn_scan:
            block["dlp"] = {"luhn_scan": draft.luhn_scan}
        doc["tokenization"] = block

    return doc


def to_yaml(doc: dict) -> str:
    return yaml.safe_dump(doc, sort_keys=False, default_flow_style=False)


def validate(doc: dict) -> dict:
    """Run the engine's own validator over the rendered contract.

    Shelling out rather than reimplementing: a second opinion here would drift
    from contract.go, and the failure mode is a UI that blesses contracts the
    engine will refuse.
    """
    binary = shutil.which("snook-run") or str(state_dir() / "bin" / "snook-run")
    if not pathlib.Path(binary).is_file():
        return {"validator": "unavailable", "ok": None, "detail":
                "snook-run is not on PATH. Build it — cd snook-run && go build "
                "-o ~/.snook/bin/snook-run ./cmd/snook-run — so the contract is "
                "checked by the engine that will run it rather than by a second "
                "implementation of its rules."}

    fd, tmp = tempfile.mkstemp(suffix=".yaml", prefix="snook-contract-")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(to_yaml(doc))
        proc = subprocess.run([binary, "validate", tmp],
                              capture_output=True, text=True, timeout=30)
        ok = proc.returncode == 0
        return {"validator": "snook-run", "ok": ok,
                "detail": (proc.stdout if ok else proc.stderr).strip()}
    except subprocess.TimeoutExpired:
        return {"validator": "snook-run", "ok": False, "detail": "validator timed out"}
    finally:
        pathlib.Path(tmp).unlink(missing_ok=True)


class DraftStore:
    """Drafts on disk, one JSON file for all of them.

    No credentials here either: the draft holds a connection *name*, and the
    connection holds a dsn_env, and neither holds a DSN.
    """

    def __init__(self, path: pathlib.Path | None = None):
        self.path = path or (state_dir() / "drafts.json")
        self._drafts: dict[str, Draft] = {}
        self.load()

    def load(self) -> None:
        if not self.path.is_file():
            return
        try:
            raw = json.loads(self.path.read_text() or "{}")
        except (json.JSONDecodeError, OSError):
            return
        known = set(Draft.__dataclass_fields__)
        for entry in raw.get("drafts", []):
            try:
                d = Draft(**{k: v for k, v in entry.items() if k in known})
            except TypeError:
                continue
            self._drafts[d.name] = d

    def save(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        os.chmod(self.path.parent, 0o700)
        payload = {
            "_note": ("Contract drafts, including accepted classification decisions. "
                      "No credentials: a draft names a connection, a connection names "
                      "an environment variable."),
            "drafts": [d.to_dict() for d in self._drafts.values()],
        }
        fd, tmp = tempfile.mkstemp(dir=self.path.parent, prefix=".drafts-", suffix=".json")
        try:
            with os.fdopen(fd, "w") as f:
                json.dump(payload, f, indent=2)
                f.write("\n")
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.path)
        except BaseException:
            pathlib.Path(tmp).unlink(missing_ok=True)
            raise

    def put(self, draft: Draft) -> Draft:
        self._drafts[draft.name] = draft
        self.save()
        return draft

    def get(self, name: str) -> Draft | None:
        return self._drafts.get(name)

    def delete(self, name: str) -> bool:
        if name not in self._drafts:
            return False
        del self._drafts[name]
        self.save()
        return True

    def all(self) -> list[Draft]:
        return list(self._drafts.values())
