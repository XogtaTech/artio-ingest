"""What a job reads, resolved once.

A connection used to answer two different questions: where the database is, and
which table to read from it. Those have different lifetimes. The first is shared
and secret — a host, a credential, rotated on its own schedule and deliberately
kept out of the contract. The second is the pipeline's own choice, and belongs
to the pipeline.

Keeping them together meant one connection per table: 127 records describing 8
databases, every copy repeating the engine and the DSN, and a credential change
touching eighteen of them. It also meant a file needed a "connection" that held
no credential, was never shared — 75 paths, 75 unique — and named a path the
contract goes on to write out inline anyway.

So: a connection holds what is shared and secret; the job holds what identifies
the data. Files need no connection at all.

Everything old keeps working. A connection that still carries a table or a path
supplies it as the default when the job does not, which is what every one of the
existing drafts relies on.
"""
from __future__ import annotations

from dataclasses import dataclass, field

# Every kind the engine can read, with what it needs supplied.
#
# The UI used to hold its own list of six, so mariadb, sqlserver, oracle, db2,
# sybase, parquet, avro and fixed could be run by the platform but not chosen in
# it. One catalogue, served to whoever asks, is why a new driver now appears in
# the picker without anyone editing the picker.
DATABASE = "database"
FILE = "file"
# A stream is neither. It has no rows at rest to sample twice and no
# connection string, but it does have an endpoint shared between jobs —
# so the brokers live on a connection and the topic on the job, which is
# the same division a database already uses.
STREAM = "stream"

KINDS: dict[str, dict] = {
    # kind: category, source_kind (what the contract calls it), what it needs
    "postgres":  {"category": DATABASE, "source_kind": "sql"},
    "mysql":     {"category": DATABASE, "source_kind": "sql"},
    "mariadb":   {"category": DATABASE, "source_kind": "sql"},
    "sqlserver": {"category": DATABASE, "source_kind": "sql"},
    "oracle":    {"category": DATABASE, "source_kind": "sql"},
    "db2":       {"category": DATABASE, "source_kind": "sql"},
    "sybase":    {"category": DATABASE, "source_kind": "sql"},
    # SQLite is a file on disk, but it is read through a driver and has tables,
    # so everything about authoring it is database-shaped.
    "sqlite":    {"category": DATABASE, "source_kind": "sql"},

    "csv":       {"category": FILE, "source_kind": "files"},
    "jsonl":     {"category": FILE, "source_kind": "files"},
    "parquet":   {"category": FILE, "source_kind": "files"},
    "avro":      {"category": FILE, "source_kind": "files"},
    # Record-oriented mainframe extracts: a data file plus the layout that
    # explains it. The layout is the only thing here that is ever shared.
    # A copybook describes a mainframe record, fixed or variable, in EBCDIC.
    "copybook":  {"category": FILE, "source_kind": "unload", "needs_copybook": True,
                  "encoding": "ebcdic"},
    # fixed is the other case entirely: a positional ASCII file, described by
    # the column positions the person holding it already has. Asking for a
    # copybook asked them to learn a mainframe notation for a file that has
    # nothing to do with a mainframe.
    "fixed":     {"category": FILE, "source_kind": "unload", "needs_layout": True,
                  "encoding": "ascii"},

    "kafka":     {"category": STREAM, "source_kind": "kafka"},
}


# Connectors: sources read through the published connector contract
# (artio-connect), compiled into artio-extract or installed beside it as
# executables in the connectors directory. The catalogue is asked of
# artio-extract rather than kept here, so a connector added to the engine
# appears in the picker as a new driver does: without anyone editing this
# file. Each is authored like a database (a credential and options on the
# connection, a table or query on the job), which is what they are.
_connectors: dict[str, dict] | None = None
# What the catalogue was read from, and the dict it produced: asked again only
# when the engine binary or the connectors directory changes. Installing a
# connector into a running platform is the point of the directory, and a
# catalogue fixed at this process's start hid it until a restart.
_connectors_from: tuple[object, dict | None] = (None, None)


def _engine_binary() -> str:
    import pathlib
    import shutil
    return shutil.which("artio-extract") or str(pathlib.Path.home() / ".artio" / "bin" / "artio-extract")


def _connectors_stamp(binary: str) -> tuple:
    """What, changed, means the catalogue may have: the engine binary, and
    every connector executable's name, size and time (artio-extract's rule
    for the directory: ARTIO_CONNECTORS_DIR, else ~/.artio/connectors)."""
    import os
    import pathlib

    def stat(p) -> tuple:
        try:
            st = os.stat(p)
            return (st.st_mtime_ns, st.st_size)
        except OSError:
            return ()

    d = pathlib.Path(os.environ.get("ARTIO_CONNECTORS_DIR") or pathlib.Path.home() / ".artio" / "connectors")
    try:
        entries = tuple(sorted((e.name, stat(e.path)) for e in os.scandir(d) if e.name.startswith("artio-connector-")))
    except OSError:
        entries = ()
    return (binary, stat(binary), str(d), entries)


def connectors() -> dict[str, dict]:
    """The connectors artio-extract has, by kind: {describe, listable, keys}."""
    global _connectors, _connectors_from
    if _connectors is not None and _connectors is not _connectors_from[1]:
        return _connectors  # set from outside (the tests' stand-in): kept as given
    binary = _engine_binary()
    stamp = _connectors_stamp(binary)
    if _connectors is None or stamp != _connectors_from[0]:
        import json
        import subprocess

        found: dict[str, dict] = {}
        try:
            out = subprocess.run([binary, "connect", "-kinds"], capture_output=True, text=True,
                                 timeout=20, check=True)
            for c in json.loads(out.stdout or "{}").get("connectors", []):
                if c.get("kind") and c["kind"] not in KINDS:
                    found[c["kind"]] = c
        except (OSError, subprocess.SubprocessError, ValueError):
            # An engine without connectors (or none at all, which every
            # sampler reports in its own words): the built-in kinds stand.
            pass
        _connectors = found
        _connectors_from = (stamp, found)
    return _connectors


def is_connector(kind: str) -> bool:
    return kind in connectors()


def _spec(kind: str) -> dict:
    if kind in KINDS:
        return KINDS[kind]
    if is_connector(kind):
        return {"category": DATABASE, "source_kind": kind, "connector": True}
    return {}


def is_database(kind: str) -> bool:
    return _spec(kind).get("category") == DATABASE


def is_file(kind: str) -> bool:
    return _spec(kind).get("category") == FILE


def is_stream(kind: str) -> bool:
    return _spec(kind).get("category") == STREAM


def needs_copybook(kind: str) -> bool:
    return bool(KINDS.get(kind, {}).get("needs_copybook"))


def needs_layout(kind: str) -> bool:
    """Described by column positions rather than a copybook."""
    return bool(KINDS.get(kind, {}).get("needs_layout"))


def default_encoding(kind: str) -> str:
    """What this kind is, unless the job says otherwise.

    A copybook source is EBCDIC and a positional one is ASCII; defaulting both
    to EBCDIC decoded ASCII files into rubbish without failing.
    """
    return KINDS.get(kind, {}).get("encoding", "ebcdic")


def describe_kinds() -> list[dict]:
    """The catalogue, for a UI that should not be keeping its own copy."""
    out = []
    for kind, c in connectors().items():
        out.append({
            "kind": kind, "category": DATABASE, "source_kind": kind,
            "connector": True, "describe": c.get("describe", ""),
            "listable": bool(c.get("listable")),
            # A connector's settings are its own (host, user, tls ...), so the
            # connection carries them as options beside the credential.
            "connection_fields": ["options", "dsn_ref"],
            "job_fields": ["source_table_or_query"],
            "needs_connection": True,
        })
    for kind, spec in KINDS.items():
        out.append({
            "kind": kind,
            "category": spec["category"],
            "source_kind": spec["source_kind"],
            # What has to be supplied, and by whom. A database needs a
            # credential on the connection and a table on the job; a file needs
            # only a path, on the job.
            "connection_fields": (
                ["dsn_env"] if spec["category"] == DATABASE
                else ["brokers"] if spec["category"] == STREAM
                else []
            ),
            "job_fields": (
                ["source_table_or_query"] if spec["category"] == DATABASE
                else ["source_topic"] if spec["category"] == STREAM
                else ["source_path"]
                + (["copybook", "code_page", "encoding", "record_format"]
                   if spec.get("needs_copybook") else [])
                + (["layout", "encoding", "record_format"]
                   if spec.get("needs_layout") else [])
            ),
            "needs_connection": spec["category"] in (DATABASE, STREAM),
        })
    return out


class SourceError(ValueError):
    """The job does not say enough about what to read."""


@dataclass
class SourceRef:
    """The one answer to "what does this job read", used by everything."""
    kind: str
    connection: str | None = None
    table: str | None = None
    query: str | None = None
    path: str | None = None
    copybook: str | None = None
    code_page: str | None = None
    encoding: str | None = None
    # fixed | rdw | bdw. Independent of encoding.
    record_format: str | None = None
    # Where a file source's file is moved once a run has ingested it. Part
    # of the contract, so the landing directory empties as the job succeeds
    # and a re-run reads the file from where the manifest says it went.
    archive_to: str | None = None
    # Column positions for a positional file: [{name, start, end}].
    layout: list[dict] = field(default_factory=list)

    @property
    def category(self) -> str:
        return _spec(self.kind).get("category", FILE)

    @property
    def source_kind(self) -> str:
        return _spec(self.kind).get("source_kind", "files")

    def select(self) -> str:
        """The query to run against a database source."""
        if self.query:
            return self.query
        if self.table:
            return f"SELECT * FROM {self.table}"  # nosec B608 -- table is the job's source_table or its connection's table (author config); that author may set source_query outright, and the DSN's credentials bound access (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
        raise SourceError("no table or query")


def as_connection(ref: SourceRef, base=None):
    """The resolved source in the shape the samplers already read.

    They take a connection and always have. Rather than teach nine readers a
    second shape — which is how a platform ends up with two ideas of what it is
    reading — the resolved answer is handed to them in the shape they know.
    """
    from .sources import Connection

    return Connection(
        name=getattr(base, "name", None) or f"job:{ref.kind}",
        kind=ref.kind,
        environment=getattr(base, "environment", "dev"),
        dsn=getattr(base, "dsn", None),
        dsn_env=getattr(base, "dsn_env", None),
        # A credential by reference (vault:, env:, awssm: …). Dropped here, a
        # connection whose tables could be listed could not be sampled: listing
        # reads the stored connection, sampling reads this copy of it.
        dsn_ref=getattr(base, "dsn_ref", None),
        table=ref.table,
        query=ref.query,
        path=ref.path,
        copybook=ref.copybook,
        code_page=ref.code_page,
        archive_to=getattr(ref, "archive_to", None),
        encoding=ref.encoding,
        record_format=ref.record_format or "fixed",
        layout=ref.layout,
        # A stream's brokers live on the connection, as a DSN does; without
        # them the sampler had a topic and nowhere to read it from.
        brokers=getattr(base, "brokers", None),
        options=dict(getattr(base, "options", None) or {}),
    )


def _first(*values):
    for v in values:
        if v:
            return v
    return None


def resolve(draft, conn=None) -> SourceRef:
    """What this job reads: the job's own answer, or the connection's as a default.

    The order matters and only in one direction. A job that names a table means
    that table even when the connection it borrows credentials from names
    another — otherwise two pipelines could never share one database, which is
    the whole point of separating them.
    """
    d = draft if isinstance(draft, dict) else (draft.to_dict() if draft else {})
    kind = _first(d.get("source_format"), getattr(conn, "kind", None))
    if not kind:
        raise SourceError(
            "job does not say what it reads: set a source kind, or point it at "
            "a connection")

    ref = SourceRef(
        kind=kind,
        connection=getattr(conn, "name", None),
        table=_first(d.get("source_table"), getattr(conn, "table", None)),
        query=_first(d.get("source_query"), getattr(conn, "query", None)),
        path=_first(d.get("source_path"), getattr(conn, "path", None)),
        copybook=_first(d.get("copybook"), getattr(conn, "copybook", None)),
    )
    # Only meaningful for the record-oriented kinds. Carrying cp037 on a
    # Postgres connection was how the flat model showed: a field that had to
    # exist on every record whether or not it meant anything.
    if ref.category != DATABASE:
        ref.archive_to = _first(d.get("archive_to"), getattr(conn, "archive_to", None)) or None
    if needs_copybook(kind) or needs_layout(kind):
        ref.encoding = _first(d.get("encoding"), getattr(conn, "encoding", None),
                              default_encoding(kind))
        ref.record_format = _first(d.get("record_format"),
                                   getattr(conn, "record_format", None), "fixed")
        if ref.encoding == "ebcdic":
            # An EBCDIC notion. Carrying cp037 on an ASCII file states something
            # about it that is not true.
            ref.code_page = _first(d.get("code_page"),
                                   getattr(conn, "code_page", None), "cp037")
        ref.layout = d.get("layout") or getattr(conn, "layout", None) or []

    if ref.category == DATABASE and not (ref.table or ref.query):
        raise SourceError(
            f"job reads {kind} but names no table or query — pick one from the "
            f"database, or write a query")
    # A copybook or a layout describes the record without the record being
    # present, which is enough to read a schema from. Every other file kind has
    # nothing to read until there is a file.
    if ref.category == FILE and not ref.path and not (ref.copybook or ref.layout):
        raise SourceError(f"job reads {kind} but names no file")
    if needs_copybook(kind) and not ref.copybook:
        raise SourceError(f"a {kind} source needs a copybook to explain its layout")
    if needs_layout(kind) and not ref.layout:
        raise SourceError(
            f"a {kind} source needs a layout: the column positions, like "
            f"1-10 for the first name and 11-30 for the last")
    return ref
