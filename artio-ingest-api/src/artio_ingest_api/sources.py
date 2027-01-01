"""Connections, and fetching a bounded sample from one.

A sample is *fetched from the source*, never pasted. That is not only a
convenience: it is the difference between classifying the data and classifying
somebody's idea of the data.

# Why the decoder matters as much as the connection

Classification runs on bytes. If the authoring tool reads a copybook file with a
naive CSV reader while the pipeline decodes it with `artio-decode` — EBCDIC code
pages, packed decimal, DBCS — then the classifier and the engine are looking at
different values, and a clean classification proves nothing about what the run
will actually move.

So mainframe sources are sampled by shelling out to `artio-decode` itself. The
sample is decoded by the same code that will decode it in production, which is
the only way the result transfers. Relational sources go through the database's
own driver for the same reason.

# The rule that governs all of it

A sample is a bounded read from a **development** source. §5.2: pointing this at
production is a decision someone owns, and the connection records which it is so
that choice is on the record rather than in somebody's memory.
"""

from __future__ import annotations

import csv
import glob
import os
import json
import pathlib
import re
import shutil
import subprocess
from collections.abc import Iterable
from dataclasses import dataclass, field
from typing import Any

from . import secretenv
from .browse import BrowseError, ensure_within_roots
from .sourceref import is_connector

# Row cap. Column classification needs ~10^3 rows, not 10^6, and §5.3's whole
# argument for keeping the sample small is that a small one cannot spill.
MAX_SAMPLE_ROWS = 5000


@dataclass
class Connection:
    name: str
    kind: str                      # postgres | mysql | sqlite | csv | jsonl |
                                   # parquet | avro | copybook | fixed
    environment: str = "dev"       # dev | prod — recorded, see §5.2
    dsn: str | None = None         # relational, literal — memory only, never persisted
    dsn_env: str | None = None     # name of an env var holding the DSN — this is
                                   # what gets persisted, mirroring dsn_ref in the
                                   # job contract
    dsn_ref: str | None = None     # a credential reference in any scheme the
                                   # engine resolves (env:, file:, vault:, awssm:,
                                   # azkv:); dsn_env is the env: shorthand
    table: str | None = None
    query: str | None = None
    path: str | None = None        # file kinds
    copybook: str | None = None    # copybook / fixed kinds
    code_page: str = "cp037"       # EBCDIC page; ignored when encoding is ascii
    # Where a file source's files go once ingested; a sample falls back to it
    # when nothing is in the landing directory.
    archive_to: str | None = None
    encoding: str = "ebcdic"       # ebcdic | ascii — for copybook/fixed sources
    # fixed | rdw | bdw. How records are framed, which the encoding does not
    # say: an EBCDIC file may be any of the three.
    record_format: str = "fixed"
    # Column positions for a positional file: [{name, start, end}]. A file
    # described this way has no copybook to point at.
    layout: list[dict] = field(default_factory=list)
    # Bootstrap brokers for a stream source. An address rather than a
    # credential, so it is stored as it is — the same call catalogs.py makes
    # about a catalog URI.
    brokers: str | None = None
    # A connector's own settings (host, user, schema, tls ...), for a source
    # read through the connector contract. Addresses and switches, never a
    # credential: that is dsn_ref, as for a database.
    options: dict = field(default_factory=dict)

    def to_dict(self) -> dict:
        d = {"name": self.name, "kind": self.kind, "environment": self.environment}
        for k in ("table", "query", "path", "copybook", "code_page", "encoding",
                  "record_format", "brokers"):
            v = getattr(self, k)
            if v:
                d[k] = v
        # The DSN carries credentials and is never returned. It is resolved
        # server-side; a UI that displayed it would put a password on a screen
        # and, worse, in a screenshot. The *name* of an env var is not a secret,
        # so that is shown — an operator needs to know which variable to set.
        if self.dsn:
            d["dsn"] = "<redacted>"
        if self.dsn_env:
            d["dsn_env"] = self.dsn_env
        if self.dsn_ref:
            d["dsn_ref"] = self.dsn_ref
        if self.options:
            d["options"] = dict(self.options)
        return d


class SampleError(RuntimeError):
    pass


@dataclass
class Field:
    """One column of the source schema.

    Type and nullability are not decoration. contract.Schema feeds
    Contract.Fingerprint(), which drift detection compares a run against — so a
    contract authored with guessed types would either fail every run or, worse,
    pass while the real schema moved underneath it.
    """
    name: str
    type: str = "string"
    nullable: bool = True

    # What the column is written as, and what it becomes in the table. Recorded
    # by artio-extract from the writer's own schema rather than derived here:
    # `type` above is a source descriptor and answers neither question, and a
    # second implementation of the mapping is how the manifest and the Parquet
    # writer came to disagree about a column name once already.
    physical_type: str | None = None
    iceberg_type: str | None = None

    def to_dict(self) -> dict:
        d = {"name": self.name, "type": self.type, "nullable": self.nullable}
        if self.physical_type:
            d["physical_type"] = self.physical_type
        if self.iceberg_type:
            d["iceberg_type"] = self.iceberg_type
        return d


@dataclass
class Sample:
    columns: list[str]
    rows: list[dict[str, Any]]
    row_count: int
    decoder: str                   # what actually read the bytes
    fields: list[Field] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)

    def __post_init__(self):
        if not self.fields:
            # File sources have no declared schema. Everything is a string, and
            # saying so is more honest than inferring a type from 200 rows and
            # pinning a fingerprint to the guess.
            self.fields = [Field(name=c) for c in self.columns]


def _pg_type(dtype: str, charlen, prec, scale) -> str:
    """Render a Postgres catalogue type the way a contract writes it."""
    d = (dtype or "").lower()
    if d in ("character varying", "varchar"):
        return f"varchar({charlen})" if charlen else "varchar"
    if d in ("character", "char"):
        return f"char({charlen})" if charlen else "char"
    if d == "numeric":
        return f"decimal({prec},{scale})" if prec is not None else "decimal"
    return {
        "integer": "integer", "bigint": "bigint", "smallint": "smallint",
        "text": "text", "boolean": "boolean", "date": "date",
        "double precision": "double", "real": "float",
        "timestamp without time zone": "timestamp",
        "timestamp with time zone": "timestamptz",
    }.get(d, d or "string")


def _rows_from_csv(lines: Iterable[str], limit: int) -> tuple[list[str], list[dict]]:
    """The first rows of a CSV, read line by line: a landed file may be far
    larger than memory and the sample is its first few hundred rows."""
    reader = csv.DictReader(lines)
    rows = []
    for i, r in enumerate(reader):
        if i >= limit:
            break
        rows.append({k: ("" if v is None else str(v)) for k, v in r.items()})
    cols = list(reader.fieldnames or (rows[0].keys() if rows else []))
    return cols, rows


def _sample_relational(conn: Connection, limit: int) -> Sample:
    from .store import resolve_dsn

    dsn = resolve_dsn(conn)
    if not dsn:
        if conn.dsn_env:
            raise SampleError(
                f"{conn.name}: ${conn.dsn_env} is not set in this process. The DSN is "
                f"read from the environment and never stored, so it has to be present "
                f"when the API starts.")
        raise SampleError(
            f"{conn.name}: no credential. Set dsn_env to the name of an environment "
            f"variable holding the DSN — credentials are never written to disk.")
    target = conn.query or (f"SELECT * FROM {conn.table}" if conn.table else None)  # nosec B608 -- conn.table is from the connection its owner saved; that caller may set conn.query to any SQL, and the DSN's DB credentials bound access (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
    if not target:
        raise SampleError(f"{conn.name}: needs a table or a query")

    if conn.kind in RELATIONAL_KINDS or is_connector(conn.kind):
        return _sql_sample(conn, dsn, limit)

    # Everything relational is handled above, by the engine. The postgres,
    # mysql and sqlite readers that used to live here have been removed rather
    # than left unreachable: a second implementation that looks like it runs is
    # how the schema in a contract came to disagree with the schema of the run,
    # three separate times.
    raise SampleError(f"unsupported relational kind {conn.kind!r}")


def _sample_file(conn: Connection, limit: int) -> Sample:
    if not conn.path:
        raise SampleError(f"{conn.name}: no path")
    p = pathlib.Path(conn.path)
    if not p.is_file():
        raise SampleError(f"{conn.name}: no such file {p}")

    if conn.kind == "csv":
        with p.open(newline="") as f:
            cols, rows = _rows_from_csv(f, limit)
        return Sample(cols, rows, len(rows), decoder="csv",
                      fields=_file_schema(conn))

    if conn.kind == "jsonl":
        rows = []
        with p.open() as f:
            for i, line in enumerate(f):
                if i >= limit:
                    break
                if line.strip():
                    rows.append({k: ("" if v is None else str(v))
                                 for k, v in json.loads(line).items()})
        cols = list(rows[0].keys()) if rows else []
        return Sample(cols, rows, len(rows), decoder="jsonl",
                      fields=_file_schema(conn))

    if conn.kind == "parquet":
        try:
            import pyarrow.parquet as pq
        except ImportError as exc:
            raise SampleError("parquet sampling needs pyarrow") from exc
        # read_row_group / slice keeps this a bounded read: a Parquet file is
        # columnar and may be far larger than the sample asked for.
        pf = pq.ParquetFile(p)
        batch = next(pf.iter_batches(batch_size=limit), None)
        if batch is None:
            return Sample([], [], 0, decoder="pyarrow")
        table = batch.to_pydict()
        cols = list(table.keys())
        n = min(limit, len(next(iter(table.values()), [])))
        rows = [{c: ("" if table[c][i] is None else str(table[c][i])) for c in cols}
                for i in range(n)]
        fields = [Field(name=f.name, type=str(f.type), nullable=f.nullable)
                  for f in pf.schema_arrow]
        return Sample(cols, rows, len(rows), decoder="pyarrow", fields=fields)

    if conn.kind == "avro":
        try:
            import fastavro
        except ImportError as exc:
            raise SampleError("avro sampling needs fastavro") from exc
        rows = []
        with p.open("rb") as f:
            reader = fastavro.reader(f)
            schema = reader.writer_schema or {}
            for i, rec in enumerate(reader):
                if i >= limit:
                    break
                rows.append({k: ("" if v is None else str(v)) for k, v in rec.items()})
        cols = [f["name"] for f in schema.get("fields", [])] or (
            list(rows[0].keys()) if rows else [])
        fields = [Field(name=f["name"], type=_avro_type(f.get("type")),
                        nullable=_avro_nullable(f.get("type")))
                  for f in schema.get("fields", [])]
        return Sample(cols, rows, len(rows), decoder="fastavro",
                      fields=_file_schema(conn))

    raise SampleError(f"unsupported file kind {conn.kind!r}")


def _avro_type(t) -> str:
    """Render an Avro field type. Unions are the interesting case: ["null","X"]
    is how Avro says nullable, so the non-null branch is the type."""
    if isinstance(t, list):
        non_null = [x for x in t if x != "null"]
        return _avro_type(non_null[0]) if non_null else "null"
    if isinstance(t, dict):
        return str(t.get("logicalType") or t.get("type") or "string")
    return str(t)


def _avro_nullable(t) -> bool:
    return isinstance(t, list) and "null" in t


def first_landed(path: str, archive_to: str | None = None) -> str:
    """The file a sample reads when the source is a landing pattern.

    A daily feed's contract names where files land — `/landing/card_txn_*.dat`
    — and artio-run takes the files one run at a time. The authoring UI needs
    one concrete file to decode a sample from, and the oldest match is the
    one a first run would read. A plain path is returned as it is; a pattern
    with no match is reported rather than passed to the decoder as a literal.
    """
    if not any(ch in path for ch in "*?["):
        return path
    matches = sorted(p for p in glob.glob(path) if os.path.isfile(p))
    if matches:
        return matches[0]
    # An empty landing directory is the normal state of a feed between
    # arrivals. The contract knows where ingested files went; the newest of
    # them is what the next arrival will look like.
    if archive_to:
        archived = sorted(p for p in glob.glob(os.path.join(archive_to, os.path.basename(path))) if os.path.isfile(p))
        if archived:
            return archived[-1]
    raise SampleError(
        f"no file matches the landing pattern {path}"
        + (f", and nothing in the archive {archive_to}" if archive_to else "; name the archive to sample from it between arrivals"))


def _landed_file(conn: Connection) -> str:
    """first_landed, held to the browse roots.

    fetch_sample checks the pattern; what it matches can be a symlink that
    leads elsewhere, and the archive is a directory of its own.
    """
    landed = first_landed(conn.path, getattr(conn, "archive_to", None))
    try:
        return str(ensure_within_roots(landed))
    except BrowseError as exc:
        raise SampleError(f"{conn.name}: {exc}") from exc


def _sample_kafka(conn: Connection, limit: int) -> Sample:
    """Read a bounded sample of a topic with artio-extract, the way a run reads it.

    A topic cannot be re-read to discover its columns, and a run never tries:
    the contract's declared fields are its schema. The person declaring them
    has to see the messages first, though, and this is that look — the same
    reader and the same decoding as the run, printed rather than written, so
    what the reviewer classifies is what the pipeline will carry.
    """
    if not (conn.brokers and conn.table):
        raise SampleError(f"{conn.name}: a stream needs brokers on the connection and a topic on the job")
    binary = shutil.which("artio-extract") or str(
        pathlib.Path.home() / ".artio" / "bin" / "artio-extract")
    if not pathlib.Path(binary).is_file():
        raise SampleError(
            "artio-extract is not on PATH. A stream sample must be read by the same "
            "tool the pipeline uses. Build it: "
            "cd artio-extract && go build -o ~/.artio/bin/artio-extract ./cmd/artio-extract")
    cmd = [binary, "kafka", "-brokers", conn.brokers, "-topic", conn.table,
           "-emit", "json", "-max-messages", str(limit)]
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=120, check=True)
    except subprocess.CalledProcessError as exc:
        raise SampleError(f"artio-extract failed: {exc.stderr.strip()[:400]}") from exc
    except subprocess.TimeoutExpired as exc:
        raise SampleError("artio-extract timed out reading the topic") from exc
    try:
        decoded = json.loads(out.stdout or "{}")
    except json.JSONDecodeError as exc:
        raise SampleError(f"artio-extract returned unparseable JSON: {exc}") from exc
    cols = list(decoded.get("columns") or [])
    rows = [{k: ("" if v is None else str(v)) for k, v in rec.items()}
            for rec in (decoded.get("rows") or [])[:limit]]
    # Every value in a message is text to the run — a message has no declared
    # types, and inventing them here would put a guess in the contract that
    # drift detection would then enforce. The fields say so.
    fields = [Field(name=c, type="string", nullable=True, physical_type="utf8", iceberg_type="string")
              for c in cols]
    return Sample(columns=cols, rows=rows, row_count=len(rows), decoder="artio-extract kafka", fields=fields)


def _sample_copybook(conn: Connection, limit: int) -> Sample:
    """Decode a mainframe file with artio-decode, not with a guess.

    This is the case that makes the whole abstraction worth having. A copybook
    file is EBCDIC, packed decimal, and fixed-width fields with no delimiters;
    read it as text and every value is wrong, but *plausibly* wrong — the
    classifier would return confident nonsense rather than an error.

    Shelling out to the same binary the pipeline uses means the sample is decoded
    exactly as the run will decode it.
    """
    if not (conn.path and conn.copybook):
        raise SampleError(f"{conn.name}: {conn.kind} sources need both path and copybook")
    binary = shutil.which("artio-decode") or str(
        pathlib.Path.home() / ".artio" / "bin" / "artio-decode")
    if not pathlib.Path(binary).is_file():
        raise SampleError(
            "artio-decode is not on PATH. A copybook sample must be decoded by the "
            "same tool the pipeline uses — reading it as text would produce values "
            "that are wrong but plausible, which is worse than failing. Build it: "
            "cd artio-decode && go build -o ~/.artio/bin/artio-decode ./cmd/artio-decode")

    # The real CLI: single-dash flags, -emit json (a JSON *array* on stdout,
    # not CSV and not JSON-lines), -limit to bound the records. An earlier
    # version of this guessed --code-page/--format csv/--limit and would have
    # failed on every invocation.
    cmd = [binary, "-copybook", conn.copybook, "-data", _landed_file(conn),
           "-emit", "json", "-limit", str(limit)]
    if conn.encoding == "ascii":
        cmd += ["-O", "encoding=ascii"]
    else:
        cmd += ["-codepage", conn.code_page]
    # Unpassed this defaulted to fixed, so a preview of a variable-length file
    # showed rubbish that looked like data.
    if conn.record_format and conn.record_format != "fixed":
        cmd += ["-format", conn.record_format]

    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=180, check=True)
    except subprocess.CalledProcessError as exc:
        raise SampleError(f"artio-decode failed: {exc.stderr.strip()[:400]}") from exc
    except subprocess.TimeoutExpired as exc:
        raise SampleError("artio-decode timed out") from exc

    try:
        decoded = json.loads(out.stdout or "[]")
    except json.JSONDecodeError as exc:
        raise SampleError(f"artio-decode returned unparseable JSON: {exc}") from exc

    rows = [{k: ("" if v is None else str(v)) for k, v in rec.items()}
            for rec in decoded[:limit]]
    cols = list(rows[0].keys()) if rows else []

    # The schema comes from artio-extract, not from the decoded rows.
    #
    # artio-decode's JSON emit normalises COBOL names to snake_case and types to
    # "string"; the run manifest keeps CUSTOMER-ID and display:cat0:x10. A
    # contract authored from the first and executed against the second fails
    # drift on its very first run, reporting every column as both new and
    # missing. The manifest is what the engine compares against, so it is the
    # authority — asked for directly rather than reconstructed.
    fields = _unload_schema(conn)
    return Sample(cols, rows, len(rows), decoder="artio-decode", fields=fields)


# The go-sql-driver DSN parser that used to live here went with the pymysql
# reader. It carried a real warning — a mysql:// URL sampled fine and then
# failed at run time, because only the engine's shape works there — and that
# warning is now unnecessary rather than lost: sampling goes through
# artio-extract too, so a DSN the engine cannot read fails while someone is
# still looking at the screen.


# Every relational engine artio-extract has a driver for. The authoring API
# needs no driver of its own for any of them, because both the schema and the
# sample come from the extractor that will read the source for real.
RELATIONAL_KINDS = (
    "postgres", "mysql", "mariadb", "sqlserver", "oracle", "db2", "sybase",
    # sqlite too. Leaving it on the local Python reader meant it reported no
    # iceberg_type, so provisioning defaulted every column to string while the
    # extractor wrote int32 — the table and the file disagreed before a single
    # row moved.
    "sqlite",
)


def _extract_binary() -> str:
    binary = shutil.which("artio-extract") or str(
        pathlib.Path.home() / ".artio" / "bin" / "artio-extract")
    if not pathlib.Path(binary).is_file():
        raise SampleError(
            "artio-extract is not on PATH. It owns both the schema and the sample "
            "for relational sources; deriving either here instead is how a column "
            "samples as one thing and extracts as another. Build it: cd "
            "artio-extract && go build -o ~/.artio/bin/artio-extract ./cmd/artio-extract")
    return binary


def _dsn_env(dsn: str):
    """The child's environment with the DSN in it, as PARQ_DSN_FILE.

    artio-extract expands ``${PARQ_DSN}`` itself, so the resolved value never
    goes on the command line: an argv is world-readable in ``ps`` for as long
    as the process lives, and a DSN carries a password. Nor does it go in the
    environment: artio-extract reads PARQ_DSN as every Artio secret is read,
    from the owner-only file PARQ_DSN_FILE names, and refuses the plain
    variable. A context manager: the file is removed when the block ends.
    """
    return secretenv.child_env({"PARQ_DSN": dsn})


def _extract_cmd(conn: Connection, *mode: str, target: bool = True) -> list[str]:
    """artio-extract's command line for reading conn, before the mode flags.

    A database is `sql -driver`; a connector is `connect -kind` with its
    options. Either way the credential travels as PARQ_DSN, never in argv, and
    with target the table or query to read is named the way that path names it.
    """
    if is_connector(conn.kind):
        cmd = [_extract_binary(), "connect", "-kind", conn.kind, *mode]
        if conn.options:
            cmd += ["-options", json.dumps(conn.options, sort_keys=True)]
        if target:
            cmd += ["-query", conn.query] if conn.query else ["-location", conn.table or ""]
        return cmd
    cmd = [_extract_binary(), "sql", *mode, "-driver", _driver_for(conn.kind), "-dsn", "${PARQ_DSN}"]
    if target:
        cmd += ["-query", conn.query] if conn.query else ["-from-table", conn.table or ""]
    return cmd


def _driver_for(kind: str) -> str:
    # mariadb speaks the MySQL wire protocol and uses the same driver.
    return "mysql" if kind == "mariadb" else kind


def _sql_sample(conn: Connection, dsn: str, limit: int) -> Sample:
    """Sample and schema for a relational source, both from the engine.

    Replaces the per-engine Python drivers this module used to carry. Those
    covered postgres and mysql and nothing else, so SQL Server, Oracle and DB2
    could not be authored at all even though artio-extract has always had
    drivers for them — the gap was here, not in the engine.

    It also removes the second implementation. The schema already came from
    artio-extract because deriving it here made every contract fail drift on
    its first run; the sample had stayed behind, which meant the rows a person
    classified came from one reader and the rows that landed came from another.
    """
    cmd = _extract_cmd(conn, "-sample", str(int(limit)))
    try:
        with _dsn_env(dsn) as env:
            out = subprocess.run(cmd, capture_output=True, text=True, timeout=180,
                                 check=True, env=env)
        payload = json.loads(out.stdout or "{}")
    except subprocess.CalledProcessError as exc:
        raise SampleError(f"artio-extract sample failed: {exc.stderr.strip()[:300]}") from exc
    except json.JSONDecodeError as exc:
        raise SampleError(f"artio-extract returned unparseable sample: {exc}") from exc

    fields = [Field(name=f["name"], type=f.get("type", "string"),
                    nullable=bool(f.get("nullable", True)),
                    physical_type=f.get("physical_type"),
                    iceberg_type=f.get("iceberg_type"))
              for f in payload.get("fields", [])]
    cols = payload.get("columns", [])
    rows = payload.get("rows") or []
    return Sample(cols, rows, len(rows), decoder="artio-extract", fields=fields)


def _sql_schema(conn: Connection, dsn: str) -> list[Field]:
    """Schema for a relational source, as the engine will report it.

    Delegated to artio-extract for the same reason the copybook path is: the
    contract's fingerprint is compared against the run manifest's on every
    execution, so a schema derived here a different way makes every contract
    fail drift on its first run.

    That is not a hypothetical. A 180-pipeline scale run found it: this module
    reported a Postgres integer column as `integer` from the catalog while
    artio-extract reports the driver's own `int4`, and one differing type
    changed the fingerprint for every SQL contract carrying an integer key —
    which is all of them.
    """
    binary = shutil.which("artio-extract") or str(
        pathlib.Path.home() / ".artio" / "bin" / "artio-extract")
    if not pathlib.Path(binary).is_file():
        raise SampleError(
            "artio-extract is not on PATH. It owns the schema representation the "
            "engine compares against; deriving one here instead fails drift "
            "detection on the first run. Build it: cd artio-extract && go build "
            "-o ~/.artio/bin/artio-extract ./cmd/artio-extract")

    cmd = _extract_cmd(conn, "-schema-only")
    try:
        with _dsn_env(dsn) as env:
            out = subprocess.run(cmd, capture_output=True, text=True, timeout=120,
                                 check=True, env=env)
        payload = json.loads(out.stdout or "{}")
    except subprocess.CalledProcessError as exc:
        raise SampleError(f"artio-extract schema failed: {exc.stderr.strip()[:300]}") from exc
    except json.JSONDecodeError as exc:
        raise SampleError(f"artio-extract returned unparseable schema: {exc}") from exc
    return [Field(name=f["name"], type=f.get("type", "string"),
                  nullable=bool(f.get("nullable", True)),
                  physical_type=f.get("physical_type"),
                  iceberg_type=f.get("iceberg_type"))
            for f in payload.get("fields", [])]


def _extract_binary() -> str:
    """Where artio-extract is, or a message saying how to get one."""
    binary = shutil.which("artio-extract") or str(
        pathlib.Path.home() / ".artio" / "bin" / "artio-extract")
    if not pathlib.Path(binary).is_file():
        raise SampleError(
            "artio-extract is not on PATH. It owns the schema representation the "
            "engine compares against; deriving one here instead fails drift "
            "detection on the first run. Build it: cd artio-extract && go build "
            "-o ~/.artio/bin/artio-extract ./cmd/artio-extract")
    return binary


def list_tables(conn: Connection) -> list[dict]:
    """What a database holds, so a job can be pointed at a table by picking it.

    Asked of the engine rather than answered here. The rule is the same one the
    schema follows: two components that each work out what a source contains
    will disagree, and this platform has paid for that three times.
    """
    from .store import resolve_dsn

    dsn = resolve_dsn(conn)
    if not dsn:
        raise SampleError(
            f"{conn.name}: no credential resolved, so its tables cannot be listed")
    cmd = _extract_cmd(conn, "-list-tables", target=False)
    try:
        with _dsn_env(dsn) as env:
            out = subprocess.run(cmd, capture_output=True, text=True, timeout=90,
                                 check=True, env=env)
        payload = json.loads(out.stdout or "{}")
    except subprocess.CalledProcessError as exc:
        # Usually a permission: reading a table and enumerating the catalog are
        # different grants. The caller offers a text box instead.
        raise SampleError(
            f"could not list tables: {exc.stderr.strip()[:300]}") from exc
    except subprocess.TimeoutExpired as exc:
        raise SampleError("listing tables timed out") from exc
    except json.JSONDecodeError as exc:
        raise SampleError(f"unparseable table list: {exc}") from exc
    return payload.get("tables", [])


def describe_keys(conn: Connection, schema: str | None = None,
                  table: str | None = None) -> dict[str, dict]:
    """Each table's declared keys, from the source's own catalog.

    Primary key, unique constraints, identity and rowversion columns, keyed by
    the qualified name -list-tables reports. Asked of artio-extract for the
    reason list_tables is: one component decides what a source contains.

    Raises SampleError when the catalog cannot be read for keys — a dialect
    artio-extract does not describe, or an account that may read tables but not
    their constraints. Callers treat that as "keys unknown", never as "no keys":
    a table proposed for a full snapshot because nobody could see its primary
    key is a proposal resting on nothing.
    """
    from .store import resolve_dsn

    dsn = resolve_dsn(conn)
    if not dsn:
        raise SampleError(f"{conn.name}: no credential resolved, so its keys cannot be read")
    cmd = _extract_cmd(conn, "-describe-keys", target=False)
    if schema:
        cmd += ["-schema", schema]
    if table and not is_connector(conn.kind):
        cmd += ["-from-table", table]
    try:
        with _dsn_env(dsn) as env:
            out = subprocess.run(cmd, capture_output=True, text=True, timeout=120,
                                 check=True, env=env)
        payload = json.loads(out.stdout or "{}")
    except subprocess.CalledProcessError as exc:
        raise SampleError(f"could not read keys: {exc.stderr.strip()[:300]}") from exc
    except subprocess.TimeoutExpired as exc:
        raise SampleError("reading keys timed out") from exc
    except json.JSONDecodeError as exc:
        raise SampleError(f"unparseable keys: {exc}") from exc
    return {t.get("qualified") or t.get("name"): t for t in payload.get("tables", [])}


def _file_schema(conn: Connection) -> list[Field]:
    """Schema for a convertible file source, as the converter will produce it.

    The third time this lesson has been paid for. The schema in a contract is
    compared against the run manifest's on every execution, so anywhere this
    module derives one independently, every contract fails drift on its first
    run. It happened with copybooks, then with SQL, and it happened again the
    moment csv/jsonl/avro became runnable: fastavro's field order is not the
    converter's sorted order, and the fingerprints differed.

    So the converter is asked. It reads the file exactly as it will during the
    run and reports the columns it would write.
    """
    binary = _extract_binary()
    cmd = [binary, "files", "-schema-only", "-data", conn.path or ""]
    if conn.kind in ("csv", "jsonl", "avro"):
        cmd += ["-format", conn.kind]
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=300, check=True)
        payload = json.loads(out.stdout or "{}")
    except subprocess.CalledProcessError as exc:
        raise SampleError(f"artio-extract files schema failed: {exc.stderr.strip()[:300]}") from exc
    except json.JSONDecodeError as exc:
        raise SampleError(f"artio-extract returned unparseable schema: {exc}") from exc
    return [Field(name=f["name"], type=f.get("type", "string"),
                  nullable=bool(f.get("nullable", True)),
                  physical_type=f.get("physical_type"),
                  iceberg_type=f.get("iceberg_type"))
            for f in payload.get("fields", [])]


def _unload_schema(conn: Connection) -> list[Field]:
    """Schema for a copybook/fixed source, in the shape the run manifest uses."""
    binary = shutil.which("artio-extract") or str(
        pathlib.Path.home() / ".artio" / "bin" / "artio-extract")
    if not pathlib.Path(binary).is_file():
        raise SampleError(
            "artio-extract is not on PATH. It owns the schema representation the "
            "engine compares against; deriving one here instead would fail drift "
            "detection on the first run. Build it: cd artio-extract && go build "
            "-o ~/.artio/bin/artio-extract ./cmd/artio-extract")
    if conn.layout:
        cmd = [binary, "unload", "-schema-only", "-layout", json.dumps(
            [{"name": f["name"], "start": int(f["start"]), "end": int(f["end"])}
             for f in conn.layout])]
    else:
        cmd = [binary, "unload", "-schema-only", "-copybook", conn.copybook]
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=60, check=True)
        payload = json.loads(out.stdout or "{}")
    except subprocess.CalledProcessError as exc:
        raise SampleError(f"artio-extract schema failed: {exc.stderr.strip()[:300]}") from exc
    except json.JSONDecodeError as exc:
        raise SampleError(f"artio-extract returned unparseable schema: {exc}") from exc
    return [Field(name=f["name"], type=f.get("type", "string"),
                  nullable=bool(f.get("nullable", False)),
                  physical_type=f.get("physical_type"),
                  iceberg_type=f.get("iceberg_type"))
            for f in payload.get("fields", [])]


def _sample_layout(conn: Connection, limit: int) -> Sample:
    """Read a positional file using the positions themselves.

    No decoder and no copybook. The record layout is the whole description of
    the file — 1 to 10 is the first name — so slicing the line is the decoding,
    and there is nothing a copybook would add that the positions do not already
    say.

    Every value is text, for the reason the CSV reader gives: a positional file
    declares no types, and a guess here becomes a contract that drift detection
    then enforces.
    """
    fields = sorted(conn.layout, key=lambda f: int(f["start"]))
    names = [str(f["name"]) for f in fields]
    encoding = "ascii" if conn.encoding == "ascii" else "cp037"

    rows: list[dict] = []
    try:
        with open(conn.path, "rb") as fh:
            width = max(int(f["end"]) for f in fields)
            while len(rows) < limit:
                raw = fh.read(width)
                if not raw or len(raw) < width:
                    break
                line = raw.decode(encoding, errors="replace")
                rows.append({
                    str(f["name"]): line[int(f["start"]) - 1:int(f["end"])].strip()
                    for f in fields
                })
    except OSError as exc:
        raise SampleError(f"cannot read {conn.path}: {exc}") from exc

    if not rows:
        raise SampleError(
            f"{conn.path} holds no complete record of "
            f"{max(int(f['end']) for f in fields)} characters — check the "
            f"positions against the file")
    # The schema comes from artio-extract, for the reason the copybook path
    # gives: the engine's descriptors are what a run produces and what drift is
    # compared against. Reporting plain strings here authored a contract that
    # failed on its first run with every column both new and missing.
    return Sample(columns=names, rows=rows, row_count=len(rows),
                  decoder=f"positions ({encoding})",
                  fields=_unload_schema(conn))


def _schema_only_sample(conn: Connection) -> Sample:
    """The schema without a file. No rows, and the reason said plainly."""
    fields = _unload_schema(conn)
    return Sample(
        columns=[f.name for f in fields], rows=[], row_count=0,
        decoder="artio-extract (schema only)", fields=fields,
        warnings=["No data file named, so this is the schema the copybook "
                  "declares and nothing was decoded."])


def fetch_sample(conn: Connection, limit: int = 200) -> Sample:
    limit = max(1, min(int(limit), MAX_SAMPLE_ROWS))
    # The sample endpoints take paths from the request body, so they are as
    # much of a disclosure surface as the directory listing is — reading a file
    # and returning its rows discloses more than listing it ever could. File
    # and copybook reads therefore sit inside the same roots as browse.
    for p in (conn.path, conn.copybook):
        if not p:
            continue
        try:
            ensure_within_roots(p)
        except BrowseError as exc:
            raise SampleError(f"{conn.name}: {exc}") from exc
    if conn.kind in RELATIONAL_KINDS or conn.kind == "sqlite" or is_connector(conn.kind):
        sample = _sample_relational(conn, limit)
    elif conn.kind in ("csv", "jsonl", "parquet", "avro"):
        sample = _sample_file(conn, limit)
    elif conn.kind in ("copybook", "fixed"):
        # A copybook or a layout is the schema — names, types and positions are
        # all in it, and the data file only adds example values. Demanding both
        # meant a source already fully described could not be read at all.
        if not conn.path and (conn.copybook or conn.layout):
            sample = _schema_only_sample(conn)
        else:
            sample = (_sample_layout(conn, limit) if conn.layout
                      else _sample_copybook(conn, limit))
    elif conn.kind == "kafka":
        sample = _sample_kafka(conn, limit)
    else:
        raise SampleError(f"unknown connection kind {conn.kind!r}")

    if conn.environment != "dev":
        sample.warnings.append(
            f"Sampled from a {conn.environment} source. §5.2: development with mocked "
            f"data is the preferred posture; a team pointing classification at "
            f"production is assuming that risk itself. Recorded on the connection.")
    if not sample.rows:
        sample.warnings.append(
            "No rows returned. Value-based classification cannot say anything about an "
            "empty sample — the name basis is all you have here, and a clean result "
            "means nothing.")
    return sample
