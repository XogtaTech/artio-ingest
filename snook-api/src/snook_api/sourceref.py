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

from dataclasses import dataclass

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
    "copybook":  {"category": FILE, "source_kind": "unload", "needs_copybook": True},
    "fixed":     {"category": FILE, "source_kind": "unload", "needs_copybook": True},

    "kafka":     {"category": STREAM, "source_kind": "kafka"},
}


def is_database(kind: str) -> bool:
    return KINDS.get(kind, {}).get("category") == DATABASE


def is_file(kind: str) -> bool:
    return KINDS.get(kind, {}).get("category") == FILE


def is_stream(kind: str) -> bool:
    return KINDS.get(kind, {}).get("category") == STREAM


def needs_copybook(kind: str) -> bool:
    return bool(KINDS.get(kind, {}).get("needs_copybook"))


def describe_kinds() -> list[dict]:
    """The catalogue, for a UI that should not be keeping its own copy."""
    out = []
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
                else ["source_path"] + (["copybook", "code_page", "encoding"]
                                        if spec.get("needs_copybook") else [])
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

    @property
    def category(self) -> str:
        return KINDS.get(self.kind, {}).get("category", FILE)

    @property
    def source_kind(self) -> str:
        return KINDS.get(self.kind, {}).get("source_kind", "files")

    def select(self) -> str:
        """The query to run against a database source."""
        if self.query:
            return self.query
        if self.table:
            return f"SELECT * FROM {self.table}"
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
        table=ref.table,
        query=ref.query,
        path=ref.path,
        copybook=ref.copybook,
        code_page=ref.code_page or "cp037",
        encoding=ref.encoding or "ebcdic",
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
    if needs_copybook(kind):
        ref.code_page = _first(d.get("code_page"), getattr(conn, "code_page", None), "cp037")
        ref.encoding = _first(d.get("encoding"), getattr(conn, "encoding", None), "ebcdic")

    if ref.category == DATABASE and not (ref.table or ref.query):
        raise SourceError(
            f"job reads {kind} but names no table or query — pick one from the "
            f"database, or write a query")
    if ref.category == FILE and not ref.path:
        raise SourceError(f"job reads {kind} but names no file")
    if needs_copybook(kind) and not ref.copybook:
        raise SourceError(f"a {kind} source needs a copybook to explain its layout")
    return ref
