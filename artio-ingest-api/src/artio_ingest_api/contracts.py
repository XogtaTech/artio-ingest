"""Contract drafts: assemble, persist, validate.

# What was wrong with treating this as a classification tool

Classification produces the `tokenization` block. A contract has nine, and
`artio-run` will not execute one that is missing the others:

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

`artio-run validate` is the engine's own reader. Reimplementing its rules here
would produce a second opinion that drifts, and the failure mode is a UI that
blesses contracts the engine rejects. Better to ask the thing that will actually
run it.
"""

from __future__ import annotations

from . import secretref, sourceref

import json
import os
import pathlib
import shutil
import subprocess
import tempfile
from dataclasses import asdict, dataclass, field
from typing import Any

import yaml

from .browse import BrowseError, ensure_within_roots
from .store import state_dir

# Flows, from contract.go. Which blocks a contract needs depends on this.
# direct-ingest was absent from all three of these lists, so a draft asking for
# it was silently corrected back to extract-ingest by render() — the flow the
# packaging analysis settled on could not survive being saved.
FLOWS = ("direct-ingest", "extract-ingest", "extract-transfer-ingest",
         "transfer-ingest", "ingest-only")

# Connection kind -> contract source.kind.
#
# copybook and fixed both go to `unload`: both are COBOL-described records that
# artio-decode reads, differing only in code page. Mapping `fixed` to `files`
# (which an earlier version did) produced contracts the engine rejected, because
# a fixed-width mainframe extract is something you *extract*, not something
# already landed in object storage.
SOURCE_KIND = {
    # Everything artio-extract has a driver for reads as a sql source.
    "postgres": "sql", "mysql": "sql", "mariadb": "sql", "sqlite": "sql",
    "sqlserver": "sql", "oracle": "sql", "db2": "sql", "sybase": "sql",
    "copybook": "unload", "fixed": "unload",
    "csv": "files", "jsonl": "files", "parquet": "files", "avro": "files",
    "kafka": "kafka",
}

# contract.go couples the staged flows to source kind, symmetrically:
#
#   transfer-ingest / ingest-only            require source.kind files
#   extract-ingest / extract-transfer-ingest require something to convert
#
# Offering an impossible combination only produces a contract the engine
# refuses, so the pairing is derived rather than chosen freely.
#
# direct-ingest is the flow. The platform runs where the data is, writes Parquet
# at the destination prefix and commits it by reference: no cluster, no compute
# deployed next to the warehouse, one hop from on-prem to cloud. Every source
# kind supports it — a database is read, a CSV converted, a Parquet file copied
# — so it leads every list and is what a corrected flow becomes.
#
# The rest are kept because contracts already reference them, and because a
# staged copy through object storage is still a legitimate shape for anyone who
# wants one. They are not the default for anything.
FLOWS_FOR_FILES = ("direct-ingest", "ingest-only", "transfer-ingest")
FLOWS_FOR_CONNECTED = ("direct-ingest", "extract-ingest",
                       "extract-transfer-ingest")
# A CSV, JSONL or Avro file has to be converted before anything can reference
# it, so the flows that convert are the ones that apply.
FLOWS_FOR_CONVERTIBLE_FILES = ("direct-ingest", "extract-ingest",
                               "extract-transfer-ingest")
# A topic is read and pushed. Staging it through object storage first would add
# a hop and a second copy for no gain, and the offsets that make a run
# repeatable are recorded either way.
FLOWS_FOR_STREAM = ("direct-ingest",)


def source_kind(conn_kind: str) -> str:
    kind = SOURCE_KIND.get(conn_kind)
    if kind is None and sourceref.is_connector(conn_kind):
        # A connector is its own source kind: the contract names it, and
        # artio-extract reads it through the connector, compiled in or installed.
        return conn_kind
    if kind is None:
        # Defaulting to "files" is how an Oracle connection produced a contract
        # declaring a file source, which then failed validation complaining
        # about a missing path — a message that describes the symptom and hides
        # the cause. An unknown kind is a gap in this map, and saying so names
        # the thing to fix.
        raise ValueError(
            f"connection kind {conn_kind!r} has no source kind. Add it to "
            f"SOURCE_KIND: relational engines map to 'sql', copybook layouts to "
            f"'unload', and files already at rest to 'files'.")
    return kind


def flows_for(conn_kind: str) -> tuple[str, ...]:
    if source_kind(conn_kind) == "kafka":
        return FLOWS_FOR_STREAM
    if source_kind(conn_kind) != "files":
        return FLOWS_FOR_CONNECTED
    # A file that needs converting is extracted like any other source; only one
    # already in the target format can be committed as it stands.
    if conn_kind in CONVERTIBLE_FORMATS:
        return FLOWS_FOR_CONVERTIBLE_FILES
    return FLOWS_FOR_FILES


@dataclass
class Draft:
    """One contract being authored."""
    name: str
    connection: str | None = None
    # What this pipeline is for, in the author's words. Travels into the
    # contract and from there into the run manifest, because lineage is read
    # from the manifest and nothing else in it says why the table exists.
    description: str | None = None
    flow: str = "direct-ingest"

    # Schema, as discovered. Carried on the draft rather than re-read, so a
    # reopened draft describes the schema it was authored against — a silent
    # re-read would hide exactly the drift the fingerprint exists to catch.
    fields: list[dict] = field(default_factory=list)
    # Destination columns with no source column behind them: a process
    # timestamp, a batch date, a source-system label. See artio-run's
    # computed.go for the value grammar.
    added_columns: list[dict] = field(default_factory=list)

    # Accepted classification decisions. The expensive part.
    tokenization_columns: list[dict] = field(default_factory=list)
    vault: str = "vault-prod"
    requires_seed: bool = False
    # Default is None, deliberately. The engine validates this field but does
    # not yet perform the scan; rendering dlp.luhn_scan by default would put a
    # control into every contract that nothing runs — an assertion of
    # protection that does not exist. It becomes a default the day the scan
    # ships.
    luhn_scan: str | None = None

    # Destination
    dest_format: str = "iceberg"
    dest_table: str | None = None
    # Nullable, like catalog_uri beside it: since the catalog became a
    # shared record, "no provider of my own — use the catalog's" is the
    # normal state. Typed as a plain str, it made a draft the API had
    # itself written unsaveable, so opening one and pressing Save
    # returned a validation error about a field nobody had touched.
    catalog_provider: str | None = None
    catalog_uri: str | None = None
    catalog_props_ref: str | None = None
    # The catalog this job writes through, by name. Its address and
    # credentials live once, on the catalog; the values above remain as
    # the fallback so drafts written before catalogs existed still land
    # where they always did.
    catalog: str | None = None
    # Whether the run may create the destination table. Recorded here
    # because it is a decision, and decisions belong in the document
    # that gets reviewed.
    create_if_absent: bool = False
    # What this job reads. A connection supplies the credential and the
    # engine; which table, or which file, is the pipeline's own choice and
    # lives here. Empty falls back to the connection, so everything
    # authored before the split keeps working.
    source_table: str | None = None
    source_query: str | None = None
    source_path: str | None = None
    source_format: str | None = None
    # Where a file source's file goes once a run has ingested it.
    archive_to: str | None = None
    # The first line of a delimited file is data, not column names.
    source_no_header: bool = False
    # Field separator; empty means comma.
    source_delimiter: str | None = None
    # Which ASCII variant a positional file uses. Only meaningful
    # under encoding=ascii, where the code page means nothing.
    ascii_charset: str | None = None
    # How records are framed: fixed, rdw or bdw. Independent of encoding —
    # an EBCDIC file may be any of the three.
    record_format: str | None = None
    copybook: str | None = None
    code_page: str | None = None
    encoding: str | None = None
    # Column positions for a positional file: [{name, start, end}],
    # 1-based and inclusive, as a layout is written down.
    layout: list[dict] = field(default_factory=list)
    # Where append lands files before they are committed. Required for
    # append, meaningless for upsert, and absent from this model entirely
    # until a pipeline authored in the UI read its whole source and was
    # then refused by the loader for want of it.
    landed_prefix: str | None = None
    # Further locations every shard is written to, in the same pass as the
    # primary. One read of the source, and any location failing fails the run.
    mirrors: list[str] = field(default_factory=list)
    # Further catalogs the same load is committed into, each over one of the
    # mirrors: [{"catalog": "<registered catalog name>", "mirror": "gs://…"}].
    # A mirror is a store; this is what makes the copy a table there too.
    catalogs_also: list[dict] = field(default_factory=list)
    # Where locations differ from the machine this was authored on, keyed by
    # environment: {"prod": {"data": "/mnt/...", "landed_prefix": "s3://..."}}.
    # The authored paths are the default and what every environment uses;
    # anything beyond that is optional.
    env_paths: dict[str, dict] = field(default_factory=dict)
    load_mode: str = "append"
    # For load_mode snapshot: the column the table is partitioned by and the
    # run owns one value of — an added business_date, so a full daily
    # snapshot replaces its own day and no other.
    partition_by: str | None = None
    # What a run may do when the file has columns the table lacks:
    # none (refuse), add (append them), force (also permit incompatible ones).
    schema_evolution: str = "none"

    load_keys: list[str] = field(default_factory=list)
    # The history block: which timestamp orders the versions, and which
    # columns changing means a new version rather than an update in place.
    # It rides on an upsert — load_mode scd2 does not exist, because
    # artio-load has no scd2 mode and contract.go refuses it at author
    # time. The engine refuses the block itself without effective_from.
    scd2_effective_from: str | None = None
    scd2_track_columns: list[str] = field(default_factory=list)
    # The history columns themselves. The engine defaults two of them, but an
    # SCD2 load writes into a table somebody else already owns, and its columns
    # are not ours to rename.
    scd2_effective_to_column: str | None = None
    scd2_current_flag_column: str | None = None
    scd2_end_of_time: str | None = None

    # Extract
    watermark_column: str | None = None
    partition_column: str | None = None
    parallel: int = 0
    # How a parallel read is divided. Empty lets the extractor
    # choose from what the column looks like, which is right
    # nearly always.
    split_strategy: str | None = None
    # Roll the output to a new file at about this many bytes; 0 means the
    # engine's 128MB default. A memory decision as much as a file-size
    # one, so it belongs to the pipeline rather than to a machine.
    shard_bytes: int = 0
    # Goroutines allowed to encipher one batch; 0 means the engine's
    # default of 4. The CPU budget to shard_bytes' memory budget, and it
    # belongs to the pipeline for the same reason: the job runs on the
    # source system, so how much of that host it takes is a choice the
    # contract should show.
    tokenize_workers: int = 0
    # Requests in flight to the vault; 0 means the default of 4.
    # The one budget that is load on somebody else: the vault is a
    # shared service with card traffic on it.
    vault_concurrency: int = 0
    # Record ranges decoded at once; 0 or 1 reads on a single core.
    # Fixed-length records only. Composes with shard_bytes.
    decode_workers: int = 0
    # Records per batch handed to later stages; 0 means 8192. Also sets how
    # much work one vault round trip carries. A memory trade: one batch per
    # decode worker.
    batch_rows: int = 0
    # Values in one tokenize request; 0 means 10000. One request is one
    # transaction, so this is the commit granularity of the assign path.
    vault_window: int = 0

    # Transfer, only for flows that transfer
    transfer_provider: str | None = None
    transfer_bucket: str | None = None
    transfer_dest_path: str | None = None
    transfer_auth_ref: str | None = None

    policy_schema_check: str = "fingerprint"
    policy_on_drift: str = "fail"
    dq_rules: list[dict] = field(default_factory=list)

    # Provenance.
    #
    # Every field here is set by the server from the authenticated session and
    # ignored if a client sends one. That is the whole point of them: §4.3's
    # claim is that *a person* declared these columns, and a name somebody
    # typed into a form is not a person — it is a string, and the string an
    # account-sharer types is whoever's name is convenient.
    #
    # `auth` records how the identity was established, because the answer is
    # not always "a directory". Under ARTIO_AUTH=none there is no directory
    # and the local account is all there is; recording that as "local" keeps
    # the trail honest rather than dressing a workstation up as an
    # authenticated one. An analyst looking for shared credentials can then
    # tell evidence from convention.
    accepted_by: str | None = None
    accepted_at: str | None = None
    accepted_auth: str | None = None
    committed_by: str | None = None
    committed_at: str | None = None
    committed_auth: str | None = None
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


# The file formats that need converting before they can be committed. Parquet
# is absent on purpose: it is already the target format, so it is committed by
# reference rather than rewritten.
CONVERTIBLE_FORMATS = {"csv": "csv", "jsonl": "jsonl", "avro": "avro"}


def _ref(value: str | None, field: str) -> str | None:
    """A reference or nothing. A value here would be written into a file
    that gets committed, which is the one thing the reference exists to
    prevent."""
    secretref.require_ref(value, field)
    return value


# The API installs its live ConnectionStore here at startup; anything else
# (tests, scripts) gets a store read fresh from disk.
_STORE = None


def connections():
    global _STORE
    if _STORE is None:
        from .store import ConnectionStore
        _STORE = ConnectionStore()
    return _STORE


def use_connections(store) -> None:
    global _STORE
    _STORE = store


def render(draft: Draft) -> dict[str, Any]:
    """Assemble the full contract document."""
    from . import sourceref

    # A connection supplies the credential and the engine, so a database job
    # needs one. A file job does not: there is nothing shared or secret about a
    # path, and the contract writes it out inline regardless. The store is
    # the API's live one: a connection saved a moment ago in the page is in
    # it, whatever is or is not on disk yet.
    conn = connections().get(draft.connection) if draft.connection else None
    if draft.connection and conn is None:
        raise ValueError(f"no connection {draft.connection!r}")

    try:
        ref = sourceref.resolve(draft, conn)
    except sourceref.SourceError as exc:
        raise ValueError(str(exc)) from exc
    if ref.category == sourceref.DATABASE and conn is None:
        raise ValueError(
            f"a {ref.kind} source needs a connection for its credential")

    doc: dict[str, Any] = {"contract": 1, "name": draft.name}
    if (draft.description or "").strip():
        doc["description"] = draft.description.strip()

    # --- provenance ------------------------------------------------------
    #
    # Who vetted the classification, and who put this version in the
    # repository. It travels in the contract rather than only in the API's
    # audit log because the contract is what reaches git, what the runner
    # reads, and what an evidence pack is assembled from — the places somebody
    # asking "who declared this column safe?" will actually look.
    #
    # There is a second use, and it is the reason `auth` is here. Publishes
    # reach GitHub under one installation-wide token, so every contract commit
    # is attributed to the same identity and git's own authorship says nothing
    # about who did the work. These fields do. Two names that never vary
    # together, or an `auth: local` entry on a deployment that is supposed to
    # be behind a directory, are the shape of a shared credential.
    #
    # Rendered as *_via, not *_auth: the secrets scanner every contract passes
    # through treats a field whose name has an `auth` segment as a credential,
    # and "local" or "ldap" as a leaked value — so every contract with accepted
    # columns failed validation. The draft keeps its field names.
    provenance = {
        k: v for k, v in (
            ("accepted_by", draft.accepted_by),
            ("accepted_at", draft.accepted_at),
            ("accepted_via", draft.accepted_auth),
            ("committed_by", draft.committed_by),
            ("committed_at", draft.committed_at),
            ("committed_via", draft.committed_auth),
        ) if v
    }
    if provenance:
        doc["provenance"] = provenance

    # --- source ---------------------------------------------------------
    kind = ref.source_kind
    if kind == "sql":
        source: dict[str, Any] = {"kind": "sql", "engine": ref.kind}
        # A reference, never the credential. contract.go refuses a sql source
        # without one; store.py keeps the variable name for the same reason.
        if conn and conn.dsn_ref:
            secretref.require_ref(conn.dsn_ref, "dsn_ref")
            source["dsn_ref"] = conn.dsn_ref
        else:
            source["dsn_ref"] = f"env:{conn.dsn_env}" if conn and conn.dsn_env else "env:CHANGEME_DSN"
        if ref.table:
            source["table"] = ref.table
        if ref.query:
            source["query"] = ref.query
    elif kind == "kafka":
        # Brokers on the connection, topic on the job — the same division a
        # database uses, and for the same reason: the endpoint is shared
        # between pipelines and the thing being read is not.
        source = {"kind": "kafka",
                  "brokers": (conn.dsn if conn and conn.dsn else
                              conn.brokers if conn and getattr(conn, "brokers", None)
                              else "CHANGEME_BROKERS"),
                  "topic": ref.table or ref.path or ""}
    elif kind == "unload":
        # A COBOL copybook is not a DB2 LOAD control card. Emitting one as the
        # other produced "parse loadcard: no INTO TABLE ( ... ) field list
        # found" at run time — a schema source the parser could not read.
        source = {"kind": "unload", "data": ref.path}
        # Three ways to describe the record, and only one of them applies.
        if ref.copybook:
            source["copybook"] = ref.copybook
        if ref.layout:
            source["layout"] = [
                {"name": f["name"], "start": int(f["start"]), "end": int(f["end"])}
                for f in ref.layout
            ]
        # Rendered, at last. This was a draft field the UI offered and nothing
        # read, so an ASCII positional file was decoded as EBCDIC and produced
        # a table of rubbish without failing.
        source["encoding"] = ref.encoding or "ebcdic"
        # Framing, separate from encoding. Unrendered it defaulted to fixed on
        # the far side, so a variable-length file decoded to rubbish.
        if (draft.record_format or "").strip():
            source["record_format"] = draft.record_format
        if source["encoding"] == "ascii" and (draft.ascii_charset or "").strip():
            source["ascii_charset"] = draft.ascii_charset
        if source["encoding"] == "ebcdic":
            # A code page is an EBCDIC notion; stating one for an ASCII file
            # asserts something untrue about it.
            source["code_page"] = ref.code_page or "cp037"
    elif sourceref.is_connector(kind):
        # Read through a connector. Its options come from the connection (they
        # are addresses and switches, never a credential), the credential by
        # reference as for a database, and what to read from the job.
        source = {"kind": kind}
        if conn and conn.dsn_ref:
            secretref.require_ref(conn.dsn_ref, "dsn_ref")
            source["dsn_ref"] = conn.dsn_ref
        elif conn and conn.dsn_env:
            source["dsn_ref"] = f"env:{conn.dsn_env}"
        if ref.table:
            source["table"] = ref.table
        if ref.query:
            source["query"] = ref.query
        if conn and getattr(conn, "options", None):
            source["options"] = dict(conn.options)
    else:
        source = {"kind": "files", "path": ref.path}
    if getattr(ref, "archive_to", None):
        source["archive_to"] = ref.archive_to
        # csv, jsonl and avro have to be converted before anything can commit
        # them, and the format is what says so. Without it these could be
        # authored and never run: the loader adds source files to the table
        # unchanged, so anything that is not already Parquet had nowhere to go.
        if ref.kind in CONVERTIBLE_FORMATS:
            source["format"] = CONVERTIBLE_FORMATS[ref.kind]
    # Only meaningful for delimited text. Emitting them for a Parquet or
    # Avro source would put a setting in the contract that nothing reads.
    # These sat inside the archive branch above, so a CSV source without an
    # archive silently lost its header and delimiter settings — the reader
    # then took the first data row as a header, or split on the wrong
    # character. They depend on the source's kind, not on where it is filed
    # afterwards.
    if ref.kind == "csv":
        if draft.source_no_header:
            source["no_header"] = True
        if (draft.source_delimiter or "").strip():
            source["delimiter"] = draft.source_delimiter
    doc["source"] = source

    # Flow and source kind are coupled by the engine. Correcting an impossible
    # pairing here beats emitting a contract that will be refused: the author
    # picked a source, and the source decides what can be done with it.
    #
    # The correction is local to the rendered document. Assigning it back to
    # draft.flow rewrote the caller's stored draft, so merely generating a
    # contract — a read — changed what the author had saved, silently and
    # permanently: save ingest-only, press Generate, and the draft now says
    # something else with no record of who decided that.
    flow = draft.flow
    allowed = flows_for(ref.kind)
    if flow not in allowed:
        flow = allowed[0]

    # --- schema ---------------------------------------------------------
    if draft.fields:
        doc["schema"] = {"fields": draft.fields}
        if draft.added_columns:
            doc["schema"]["added"] = draft.added_columns

    # --- extract --------------------------------------------------------
    extract = {}
    # A connector reads its table or query whole (the connector contract has
    # no predicate to push down), so it has no watermark: each run merges a
    # full read on the keys, and the engine refuses a watermark it could not keep.
    if draft.watermark_column and not sourceref.is_connector(kind):
        extract["watermark_column"] = draft.watermark_column
    if draft.partition_column:
        extract["partition_column"] = draft.partition_column
    if draft.parallel:
        extract["parallel"] = draft.parallel
    if (draft.split_strategy or "").strip():
        extract["split_strategy"] = draft.split_strategy
    if draft.shard_bytes:
        extract["shard_bytes"] = draft.shard_bytes
    if draft.tokenize_workers:
        extract["tokenize_workers"] = draft.tokenize_workers
    if draft.vault_concurrency:
        extract["vault_concurrency"] = draft.vault_concurrency
    if draft.decode_workers:
        extract["decode_workers"] = draft.decode_workers
    if draft.batch_rows:
        extract["batch_rows"] = draft.batch_rows
    if draft.vault_window:
        extract["vault_window"] = draft.vault_window
    if extract:
        doc["extract"] = extract

    # --- transfer -------------------------------------------------------
    if flow in ("extract-transfer-ingest", "transfer-ingest"):
        doc["transfer"] = {
            "provider": draft.transfer_provider or "azure",
            "bucket": draft.transfer_bucket or "CHANGEME",
            "dest_path": draft.transfer_dest_path or "/",
            "auth_ref": _ref(draft.transfer_auth_ref, "transfer_auth_ref") or "env:CHANGEME_AUTH",
        }

    # --- destination ----------------------------------------------------
    from .catalogs import CatalogStore, resolve as resolve_catalog

    cat = resolve_catalog(draft)
    # An environment's catalog is written as its name and nothing else: where
    # it is, where its files land and which further lakes take the same load
    # are the environment's catalogs file, so the contract is the same on a
    # laptop and in three clouds.
    named_only = cat.source == "environment"
    catalog: Any
    if named_only:
        catalog = cat.name
    else:
        catalog = {"provider": cat.provider}
        if cat.uri:
            catalog["uri"] = cat.uri
        if cat.props_ref:
            secretref.require_ref(cat.props_ref, "props_ref")
            catalog["props_ref"] = cat.props_ref
    destination: dict[str, Any] = {
        "format": draft.dest_format,
        "catalog": catalog,
        # No substitute for a table nobody named. Falling back to the
        # contract's own name manufactured a table with no namespace, which
        # validated for as long as validation only checked for emptiness.
        "table": draft.dest_table or "",
        "load": {"mode": draft.load_mode},
    }
    if draft.load_mode == "upsert" and draft.load_keys:
        destination["load"]["keys"] = draft.load_keys
    if draft.load_mode == "snapshot" and (draft.partition_by or "").strip():
        destination["load"]["partition_by"] = draft.partition_by
    # An upsert carries the history block. This is the whole of it now that
    # mode scd2 is gone: the engine accepts load.scd2 on an upsert, defaults
    # its columns and validates its column references, and rendering it only
    # for the mode of the same name silently dropped it on every round trip.
    if draft.load_mode == "upsert":
        scd2: dict[str, Any] = {}
        if (draft.scd2_effective_from or "").strip():
            scd2["effective_from"] = draft.scd2_effective_from
        if draft.scd2_track_columns:
            scd2["track_columns"] = list(draft.scd2_track_columns)
        for key, value in (("effective_to_column", draft.scd2_effective_to_column),
                           ("current_flag_column", draft.scd2_current_flag_column),
                           ("end_of_time", draft.scd2_end_of_time)):
            if (value or "").strip():
                scd2[key] = value.strip()
        if scd2:
            destination["load"]["scd2"] = scd2
    if cat.landed_prefix and not named_only:
        destination["landed_prefix"] = cat.landed_prefix
    mirrors = [m.strip() for m in (draft.mirrors or []) if (m or "").strip()]
    if named_only and (mirrors or any((e.get("catalog") or "").strip() for e in draft.catalogs_also or [])):
        raise ValueError(
            f"catalog {cat.name!r} is the environment's: the further lakes a load also lands in are "
            "its catalogs file's 'also', not the contract's mirrors or catalogs_also")
    if mirrors:
        destination["mirrors"] = mirrors
    also = []
    for entry in draft.catalogs_also or []:
        name = (entry.get("catalog") or "").strip()
        mirror = (entry.get("mirror") or "").strip()
        if not name:
            continue
        other = CatalogStore().get(name)
        if other is None:
            raise ValueError(f"catalogs_also names catalog {name!r}, which is not registered")
        entry_catalog: dict[str, Any] = {"provider": other.provider}
        if other.uri:
            entry_catalog["uri"] = other.uri
        if other.props_ref:
            secretref.require_ref(other.props_ref, "props_ref")
            entry_catalog["props_ref"] = other.props_ref
        also.append({"name": name, "catalog": entry_catalog, "mirror": mirror})
    if also:
        destination["catalogs_also"] = also
    if draft.create_if_absent:
        destination["create_if_absent"] = True
    if (draft.schema_evolution or "none") != "none":
        # Absent means the loader's default, which is to refuse. One place says
        # what happens when the table is behind, rather than two that disagree.
        destination["schema_evolution"] = draft.schema_evolution
    doc["destination"] = destination
    # Beside source and destination because it overrides both. Absent unless an
    # environment states something, which is the ordinary case.
    env_paths = _env_paths(draft)
    if env_paths:
        doc["paths"] = env_paths

    doc["policy"] = {"schema_check": draft.policy_schema_check,
                     "on_drift": draft.policy_on_drift}
    if draft.dq_rules:
        doc["dq"] = {"rules": draft.dq_rules}
    if flow:
        doc["run"] = {"flow": flow}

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


PATH_KEYS = ("data", "copybook", "loadcard", "path", "dest_path",
             "landed_prefix", "mirrors")


def _env_paths(draft: Draft) -> dict:
    """Only the environments that state something, and only what they state."""
    out: dict[str, dict] = {}
    for env, over in (draft.env_paths or {}).items():
        env = (env or "").strip()
        if not env:
            continue
        kept: dict = {}
        for k in PATH_KEYS:
            v = (over or {}).get(k)
            if k == "mirrors":
                v = [m.strip() for m in (v or []) if (m or "").strip()]
                if v:
                    kept[k] = v
            elif (v or "").strip():
                kept[k] = v.strip()
        if kept:
            out[env] = kept
    return out


def to_yaml(doc: dict) -> str:
    return yaml.safe_dump(doc, sort_keys=False, default_flow_style=False)


def validate(doc: dict) -> dict:
    """Run the engine's own validator over the rendered contract.

    Shelling out rather than reimplementing: a second opinion here would drift
    from contract.go, and the failure mode is a UI that blesses contracts the
    engine will refuse.
    """
    binary = shutil.which("artio-run") or str(state_dir() / "bin" / "artio-run")
    if not pathlib.Path(binary).is_file():
        return {"validator": "unavailable", "ok": None, "detail":
                "artio-run is not on PATH. Build it — cd artio-run && go build "
                "-o ~/.artio/bin/artio-run ./cmd/artio-run — so the contract is "
                "checked by the engine that will run it rather than by a second "
                "implementation of its rules."}

    fd, tmp = tempfile.mkstemp(suffix=".yaml", prefix="artio-contract-")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(to_yaml(doc))
        proc = subprocess.run([binary, "validate", tmp],
                              capture_output=True, text=True, timeout=30)
        ok = proc.returncode == 0
        return {"validator": "artio-run", "ok": ok,
                "detail": (proc.stdout if ok else proc.stderr).strip()}
    except subprocess.TimeoutExpired:
        return {"validator": "artio-run", "ok": False, "detail": "validator timed out"}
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
        # nosemgrep: python.lang.security.audit.insecure-file-permissions.insecure-file-permissions -- false positive: sets 0700 (owner-only) on the contract drafts directory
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


def import_contract(path: str, name: str | None = None) -> tuple[Draft, list[str]]:
    """Load a contract YAML from disk back into an editable draft.

    Contracts outlive the tool that wrote them. They are committed to git, edited
    by hand, produced by an older version, or written by somebody else — and
    without a way back in, the UI can only ever author, never inspect. That makes
    it a generator rather than an editor, and generators get used once.

    The mapping is lossy in one direction and the notes say where. A contract
    records `source.path` but not which registered connection produced it, so the
    connection is matched by path or table; if nothing matches, the draft loads
    with no connection and the contract cannot be re-rendered until one is
    chosen. That is reported rather than papered over — silently attaching the
    wrong connection would rewrite the source on the next save.
    """
    try:
        doc_path = ensure_within_roots(path)
    except BrowseError as exc:
        raise ValueError(str(exc)) from exc
    if not doc_path.is_file():
        raise ValueError(f"no contract at {doc_path}")
    try:
        doc = yaml.safe_load(doc_path.read_text()) or {}
    except yaml.YAMLError as exc:
        raise ValueError(f"{doc_path}: not valid YAML: {exc}") from exc
    if not isinstance(doc, dict) or "name" not in doc:
        raise ValueError(f"{doc_path}: does not look like a contract (no name)")

    notes: list[str] = []
    source = doc.get("source") or {}
    dest = doc.get("destination") or {}
    load = dest.get("load") or {}
    # A catalog is either a name (the environment says where it is) or a
    # mapping (the contract does).
    catalog_name = dest.get("catalog") if isinstance(dest.get("catalog"), str) else None
    catalog = dest.get("catalog") if isinstance(dest.get("catalog"), dict) else {}
    tok = doc.get("tokenization") or {}

    # What the contract reads goes onto the draft, where it now belongs.
    #
    # This used to hunt for a connection whose table or path matched, which only
    # worked while a connection named exactly one of them. A file needs no
    # connection at all; a database one is matched by its credential, because
    # that is the only thing a connection still holds.
    from .store import ConnectionStore
    from . import sourceref

    connection = None
    src_kind = source.get("kind")
    engine = source.get("engine")
    source_table = source.get("table")
    source_query = source.get("query")
    source_path = source.get("path") or source.get("data")
    copybook = source.get("copybook")
    code_page = source.get("code_page")
    layout = source.get("layout") or []
    encoding = source.get("encoding")

    if src_kind == "sql":
        source_format = engine
        dsn_ref = source.get("dsn_ref") or ""
        wanted_env = dsn_ref.split("env:", 1)[-1] if dsn_ref.startswith("env:") else None
        for conn in connections().all():
            if conn.kind == engine and wanted_env and conn.dsn_env == wanted_env:
                connection = conn.name
                break
        if connection is None:
            # Fall back to any connection for the same engine: the table is on
            # the draft now, so attaching one can no longer rewrite the source.
            for conn in connections().all():
                if conn.kind == engine:
                    connection = conn.name
                    notes.append(
                        f"No connection uses {dsn_ref!r}; attached {conn.name!r}, "
                        f"which is the same engine. Check it points at the right "
                        f"database before running.")
                    break
        if connection is None:
            notes.append(
                f"No {engine} connection is registered. The draft has loaded and "
                f"knows which table it reads; it needs a connection for the "
                f"credential before it can run.")
    elif src_kind == "unload":
        # Positions mean positional; a copybook means a copybook. Deciding by
        # the presence of a copybook alone made every unload a "copybook",
        # which then defaulted to EBCDIC and silently changed how an ASCII file
        # was decoded.
        if layout:
            source_format = "fixed"
        elif copybook:
            source_format = "fixed" if encoding == "ascii" else "copybook"
        else:
            source_format = "fixed" if encoding == "ascii" else "copybook"
    else:
        # csv, jsonl and avro record their format; parquet is itself.
        fmt = source.get("format")
        source_format = fmt if fmt in CONVERTIBLE_FORMATS.values() else "parquet"
        for kind, mapped in CONVERTIBLE_FORMATS.items():
            if mapped == fmt:
                source_format = kind
                break
    _ = sourceref

    draft = Draft(
        name=name or doc["name"],
        connection=connection,
        source_table=source_table,
        source_query=source_query,
        source_path=source_path,
        source_format=source_format,
        copybook=copybook,
        code_page=code_page,
        layout=layout,
        encoding=encoding,
        ascii_charset=source.get("ascii_charset"),
        record_format=source.get("record_format"),
        split_strategy=(doc.get("extract") or {}).get("split_strategy"),
        flow=(doc.get("run") or {}).get("flow", "extract-ingest"),
        fields=(doc.get("schema") or {}).get("fields", []),
        added_columns=(doc.get("schema") or {}).get("added", []) or [],
        tokenization_columns=tok.get("columns", []),
        vault=tok.get("vault", "vault-prod"),
        requires_seed=bool(tok.get("requires_seed", False)),
        luhn_scan=(tok.get("dlp") or {}).get("luhn_scan"),
        dest_format=dest.get("format", "iceberg"),
        dest_table=dest.get("table"),
        catalog=catalog_name,
        catalog_provider=catalog.get("provider", "rest"),
        catalog_uri=catalog.get("uri"),
        catalog_props_ref=catalog.get("props_ref"),
        landed_prefix=dest.get("landed_prefix"),
        mirrors=list(dest.get("mirrors") or []),
        catalogs_also=[{"catalog": a.get("name", ""), "mirror": a.get("mirror", "")}
                       for a in (dest.get("catalogs_also") or [])],
        env_paths=dict(doc.get("paths") or {}),
        create_if_absent=bool(dest.get("create_if_absent", False)),
        load_mode=load.get("mode", "append"),
        partition_by=load.get("partition_by"),
        load_keys=load.get("keys", []) or [],
        scd2_effective_from=(load.get("scd2") or {}).get("effective_from"),
        scd2_track_columns=(load.get("scd2") or {}).get("track_columns", []) or [],
        scd2_effective_to_column=(load.get("scd2") or {}).get("effective_to_column"),
        scd2_current_flag_column=(load.get("scd2") or {}).get("current_flag_column"),
        scd2_end_of_time=(load.get("scd2") or {}).get("end_of_time"),
        watermark_column=(doc.get("extract") or {}).get("watermark_column"),
        partition_column=(doc.get("extract") or {}).get("partition_column"),
        parallel=(doc.get("extract") or {}).get("parallel", 0) or 0,
        transfer_provider=(doc.get("transfer") or {}).get("provider"),
        transfer_bucket=(doc.get("transfer") or {}).get("bucket"),
        transfer_dest_path=(doc.get("transfer") or {}).get("dest_path"),
        transfer_auth_ref=(doc.get("transfer") or {}).get("auth_ref"),
        policy_schema_check=(doc.get("policy") or {}).get("schema_check", "fingerprint"),
        policy_on_drift=(doc.get("policy") or {}).get("on_drift", "fail"),
        dq_rules=(doc.get("dq") or {}).get("rules", []) or [],
    )

    if tok.get("columns"):
        notes.append(
            "Imported tokenization columns carry no acceptance record — the "
            "contract does not store who reviewed them. Whoever adopts this "
            "draft is accepting them; set 'accepted by' before rendering.")

    return draft, notes


def discover_contracts(roots: list[str]) -> list[dict]:
    """Find contract-looking YAML files under the given directories.

    Best effort and deliberately shallow: this is a convenience for finding a
    file, not an index. A file is offered only if it parses as YAML and has a
    name and a source.
    """
    found: list[dict] = []
    seen: set[str] = set()
    for root in roots:
        base = pathlib.Path(root).expanduser()
        if not base.is_dir():
            continue
        for candidate in sorted(base.rglob("*.y*ml"))[:200]:
            resolved = str(candidate.resolve())
            if resolved in seen:
                continue
            seen.add(resolved)
            try:
                doc = yaml.safe_load(candidate.read_text()) or {}
            except (yaml.YAMLError, OSError, UnicodeDecodeError):
                continue
            if not isinstance(doc, dict) or "name" not in doc or "source" not in doc:
                continue
            found.append({
                "path": resolved,
                "name": doc.get("name"),
                "flow": (doc.get("run") or {}).get("flow"),
                "source_kind": (doc.get("source") or {}).get("kind"),
                "table": (doc.get("destination") or {}).get("table"),
                "tokenized_columns": len((doc.get("tokenization") or {}).get("columns", [])),
            })
    return found
