"""The EHR set: eighteen EMR tables in every source kind the platform reads.

ARTIO_DATASET=bank runs the same procedure for the bank set instead: sixteen
debit-bank tables (deploy/scale/bank_schema.py) in the ten database kinds,
onboarded through the UI by bank/onboard.sh. The scale run's authored
contracts (contracts, register, run) are the EHR set's alone.

The schema, the generator and the contracts are the scale run's
(deploy/scale: emr_schema.py, make_sources.py, artifacts/contracts/, every
contract authored through the UI, none by hand). This is the demo's side of
it: the tables loaded into the demo's own engines, the contracts pointed at
bank-lake with their paths and credentials this checkout's, each pipeline an
Artio Orchestra job, and a run of whichever source kinds a tester picks.

    ehr.py list
    ehr.py data      <kind>...   generate the files, or load an engine
    ehr.py contracts <kind>...   the contracts and their Orchestra contexts
    ehr.py register  <kind>...   one Orchestra job per pipeline
    ehr.py run       <kind>...   run them all, print what each kind did
    ehr.py connect   <kind>...   the database as an Artio Ingest connection, the
                                 way an administrator adds one (onboard.sh)
    ehr.py spec      <kind>...   what the data's owner knows, written down for the
                                 onboarding journey to click in (.state/ehr/spec-<kind>.json)
    ehr.py change    <kind>...   the source system's day: every 20th row of each
                                 table with updated_ts changed and stamped later

ehr.sh drives these in order, starting each engine as its kinds come up.
"""
from __future__ import annotations

import json
import os
import pathlib
import re
import sys
import time
import urllib.error
import urllib.request
import uuid

HERE = pathlib.Path(__file__).resolve().parent
DEMO = HERE.parent


def _port(name, default):
    # A host port as ports.sh recorded it (.state/ports.env), unless this
    # shell says otherwise.
    if os.environ.get(name):
        return os.environ[name]
    kept = os.path.join(str(DEMO), ".state", "ports.env")
    if os.path.exists(kept):
        for line in open(kept):
            if line.startswith(name + "="):
                return line.split("=", 1)[1].strip()
    return default
SCALE = DEMO.parent / "scale"
# Which set: the schema, the lake namespace its tables land in, the database
# the engines that take a database name keep it in, and its environment names.
DATASETS = {
    "ehr": {"schema": "emr_schema", "namespace": "emr", "database": "emr", "subject": "patient",
            "rows": "EHR_ROWS", "dsn": "EHR_DSN"},
    "bank": {"schema": "bank_schema", "namespace": "bank", "database": "bank", "subject": "customer",
             "rows": "BANK_ROWS", "dsn": "BANK_DSN"},
}
SET = os.environ.get("ARTIO_DATASET", "ehr")
if SET not in DATASETS:
    sys.exit(f"ehr.py: ARTIO_DATASET={SET} is not a set; choose from {', '.join(DATASETS)}")
DS = DATASETS[SET]
STATE = DEMO / ".state" / SET
CONTRACTS, CONTEXTS = STATE / "contracts", STATE / "contexts"
# The generator reads its schema, output root and row count when imported.
os.environ.setdefault("SCALE_SCHEMA", DS["schema"])
os.environ.setdefault("SCALE_ROOT", str(STATE))
os.environ.setdefault("SCALE_ROWS", os.environ.get(DS["rows"], "2000"))
sys.path.insert(0, str(SCALE))
import make_sources as M  # noqa: E402
S = M.S

FILES = [f for f in ["csv", "jsonl", "parquet", "avro", "fixed", "ebcdic"] if f in S.FILE_TYPES]
DATABASES = ["sqlite", "postgres", "mysql", "mariadb", "oracle", "sqlserver", "db2", "sybase", "hana", "mongodb"]
KINDS = FILES + DATABASES
# The engine each database kind needs up, as estate.sh names it.
ENGINE = {"postgres": "src-pg", "mysql": "mysql", "mariadb": "mariadb",
          "oracle": "oracle", "sqlserver": "mssql", "db2": "db2", "sybase": "sybase", "hana": "hana",
          "mongodb": "mongodb"}
DSN_REF = {k: f"{DS['dsn']}_{v}" for k, v in {
    "postgres": "PG", "mysql": "MYSQL", "mariadb": "MARIA", "sqlserver": "MSSQL",
    "oracle": "ORACLE", "db2": "DB2", "sybase": "SYBASE", "hana": "HANA", "mongodb": "MONGODB", "sqlite": "SQLITE"}.items()}
# HANA is read through its connector (artio-hana, in artio-extract): the
# credential is its password alone, and where it is and who signs in are the
# connection's options. TLS without verifying the certificate: the demo's
# HANA is on this machine, with the self-signed one HANA express makes.
HANA_OPTIONS = {"host": "127.0.0.1:" + _port("ARTIO_HANA_PORT", "55547"), "user": "SYSTEM", "tls_skip_verify": "true"}
# MongoDB the same way, through an out-of-process connector (installed into
# ~/.artio/connectors by setup.sh, not compiled into artio-extract): the
# password alone as the credential, the address and user as options. The
# database root signs in to rides in the URI as MongoDB's own authSource
# (admin is the connector's default too; said here so a reader need not know
# that). The URI never carries a password: the connector refuses one.
MONGODB_OPTIONS = {"uri": "mongodb://127.0.0.1:" + _port("ARTIO_MONGODB_PORT", "55548") + "/?authSource=admin", "user": "root"}
# A database kind whose tables are read whole on every run: a connector has
# no predicate to push down, so there is no watermark. A table with a change
# column is merged on its keys each run, the rest are the day's snapshot.
FULL_READ = {"hana", "mongodb"}

PROJECT = "retail-banking"   # the project this machine's agent serves
LANE = "ehr-lane"            # how many EHR pipelines run at once


def kinds(args: list[str]) -> list[str]:
    if not args or args == ["all"]:
        return list(KINDS)
    bad = [k for k in args if k not in KINDS]
    if bad:
        sys.exit(f"ehr: unknown source kind {', '.join(bad)}; choose from {', '.join(KINDS)}")
    return args


def pipelines(kind: str) -> list[str]:
    return [S.pipeline_name(kind, t) for t in S.TABLES]


# ------------------------------------------------------------------ data --

def data(kind: str) -> None:
    prefix = S.PREFIX[kind]
    _drop_lake(kind)
    if kind in FILES:
        d = M.DATA / kind
        d.mkdir(parents=True, exist_ok=True)
        for table in S.TABLES:
            rows, stem = M.rows_for(table), f"{prefix}_{table}"
            if kind == "csv":
                M.write_csv(table, rows, d / f"{stem}.csv")
            elif kind == "jsonl":
                M.write_jsonl(table, rows, d / f"{stem}.jsonl")
            elif kind == "parquet":
                M.write_parquet(table, rows, d / f"{stem}.parquet")
            elif kind == "avro":
                M.write_avro(table, rows, d / f"{stem}.avro")
            else:
                (d / f"{stem}.cpy").write_text(M.copybook_text(table))
                M.write_fixed(table, rows, d / f"{stem}.dat", ebcdic=(kind == "ebcdic"))
    elif kind == "sqlite":
        db = M.DATA / "sqlite" / f"{DS['database']}.db"
        db.parent.mkdir(parents=True, exist_ok=True)
        M.load_sqlite(db, prefix)
    elif kind == "postgres":
        M.load_via_dsn("postgresql://artio:artiopw@127.0.0.1:" + _port("ARTIO_SRC_PG_PORT", "5433") + "/sourcedb", prefix, "postgres")
    elif kind in ("mysql", "mariadb"):
        port = 55541 if kind == "mysql" else 55542
        M.load_via_dsn(f"mysql://root:artio@127.0.0.1:{port}/{DS['database']}", prefix, "mysql")
    elif kind == "oracle":
        import load_enterprise_dbs as E
        E.load_oracle()
    elif kind == "sqlserver":
        import load_enterprise_dbs as E
        E.load_sqlserver()
    elif kind == "db2":
        import load_db2 as D
        D.CONTAINER, D.DB = "artio-src-db2", "EMR"   # the demo's container and database
        # Emulated on Apple silicon, Db2's command line processor now and then
        # dies with a segmentation fault (exit 139) on a statement it runs
        # fine the next time; one table went missing that way.
        once = D.db2
        def db2(script):
            for _ in range(3):
                result = once(script)
                if result.returncode != 139:
                    return result
            return result
        D.db2 = db2
        D.main()
        made = D.db2("SELECT COUNT(*) FROM SYSCAT.TABLES WHERE TABSCHEMA = 'DB2INST1' "  # nosec B608 -- prefix is S.PREFIX[kind], a schema-module constant; fixed SYSCAT query
                     f"AND TABNAME LIKE '{prefix.upper()}\\_%' ESCAPE '\\';")
        # The count is the line under the column's dashes; "1 record(s)
        # selected" comes after it and is not the answer.
        lines = [l.strip() for l in made.stdout.splitlines()]
        dash = next((i for i, l in enumerate(lines) if l and set(l) == {"-"}), None)
        n = int(lines[dash + 1]) if dash is not None and dash + 1 < len(lines) and lines[dash + 1].isdigit() else -1
        if n != len(S.TABLES):
            raise SystemExit(f"db2: {n} of {len(S.TABLES)} tables exist after the load")
    elif kind == "sybase":
        import load_sybase as Y
        Y.DB = DS["database"]   # a database a set, as MySQL has them
        Y.main()
    elif kind == "hana":
        import load_hana as H
        H.SCHEMA = DS["database"].upper()   # a schema a set
        H.main()
    elif kind == "mongodb":
        L = _mongodb()
        L.main()
    print(f"  {kind:<9} {len(S.TABLES)} tables x {M.ROWS} rows")


# ------------------------------------------------------------- contracts --

# Sybase, HANA and MongoDB came after the scale run, so nothing was authored
# for them. Each takes the decisions made for an engine authored like it (SQL
# Server's for Sybase: the same dialect, the same lower-case names; Db2's for
# HANA: upper-case names; Postgres's for MongoDB: lower-case names), with the
# source, and the schema, as its own engine has them.
BORROWED = {"sybase": "sqlserver", "hana": "db2", "mongodb": "postgres"}


def _borrowed(c: dict, kind: str, table: str) -> dict:
    c["name"] = S.pipeline_name(kind, table)
    c["destination"]["table"] = S.target_table(kind, table)
    name = f"{S.PREFIX[kind]}_{table}"
    if kind == "sybase":
        c["source"] = {"kind": "sql", "engine": "sybase", "table": name}
        return c
    if kind == "hana":
        c["source"] = {"kind": "hana", "table": f"{DS['database'].upper()}.{name.upper()}",
                       "options": dict(HANA_OPTIONS)}
    else:
        c["source"] = {"kind": "mongodb", "table": f"{DS['database']}.{name}",
                       "options": dict(MONGODB_OPTIONS)}
    # A connector's values are text, and land as text, as a file's do.
    for f in c["schema"]["fields"]:
        f.update(type="string", nullable=True, physical_type="utf8", iceberg_type="string")
    if kind == "mongodb":
        # The connector reports each document's _id as a column of its own,
        # and the fingerprint covers every column the source has, so the
        # schema names it. It is the table's key again (load_mongodb.py), so
        # it is left out of the destination: the lake's table has the columns
        # every other kind's has, merged on the authored key.
        c["schema"]["fields"].insert(0, {"name": "_id", "type": "string", "nullable": True,
                                         "physical_type": "utf8", "iceberg_type": "string", "skip": True})
    return c


def contract_doc(kind: str, table: str) -> dict:
    """The authored contract, made this demo's: bank-lake, this checkout's
    files, this demo's credentials. Everything a person decided in the UI
    (classification, protection, keys, rules) is kept as it was."""
    import yaml
    authored = S.pipeline_name(BORROWED.get(kind, kind), table)
    c = yaml.safe_load((SCALE / "artifacts" / "contracts" / f"{authored}.yaml").read_text())
    if kind in BORROWED:
        c = _borrowed(c, kind, table)
    src = c["source"]
    for key in ("path", "data", "copybook"):
        if isinstance(src.get(key), str):
            # .../data/<kind>/<file> wherever the scale run kept it -> ours
            src[key] = re.sub(r"^.*?/data/", ".state/ehr/data/", src[key])
    if kind in DSN_REF:
        src["dsn_ref"] = "env:" + DSN_REF[kind]
    if kind == "fixed":
        # The fixed-width files are ASCII. Authored without an encoding, the
        # contract read them as EBCDIC (the unload default): the text landed
        # garbled and only the card numbers, which Custody checks, said so.
        src["encoding"] = "ascii"
        src.pop("code_page", None)
    dest = c["destination"]
    for key in ("landed_prefix", "mirrors", "catalogs_also"):
        dest.pop(key, None)
    dest["catalog"] = "bank-lake"
    if kind == "parquet":
        # Parquet has nothing to convert: its files go into the table as they
        # are, which is direct-ingest (ingest-only wants a manifest beside them).
        c.setdefault("run", {})["flow"] = "direct-ingest"
    # The scale run made each table straight in the catalog, which artio-run
    # could not then; it can now, and a test set starting from an empty lake
    # says so in the contract, where the decision is reviewed.
    dest["create_if_absent"] = True
    c.pop("paths", None)
    # Two checks the engine has gained since these were authored:
    # - Oracle and Db2 keep unquoted names in upper case, so the schema they
    #   reported says PATIENT_ID where the key the UI wrote says patient_id.
    #   The key is the schema's column, spelled as the schema spells it.
    fields = {f["name"].lower(): f["name"] for f in c.get("schema", {}).get("fields", [])}
    load = dest.get("load") or {}
    if load.get("keys"):
        load["keys"] = [fields.get(k.lower(), k) for k in load["keys"]]
    # - tokenization.dlp.luhn_scan names a scan nothing performs yet, and a
    #   contract may not claim a control that does not run.
    dlp = (c.get("tokenization") or {}).get("dlp") or {}
    dlp.pop("luhn_scan", None)
    if "dlp" in (c.get("tokenization") or {}) and not dlp:
        c["tokenization"].pop("dlp")
    return c


def _runner_identity() -> dict:
    """The artio-run the jobs run: its digest and the version it reports.

    On this machine there is no image, so the binary's digest is what
    container_image_digest pins; the context also carries it as
    runner_digest, which artio-run checks against itself before it moves any
    data. Without a binary that can name itself there is nothing true to
    record, so the contracts are not written (as the Onboard schema page's
    registration refuses, artio-ingest-api orchestra.runner_identity).
    """
    import hashlib
    import subprocess
    binary = pathlib.Path(os.environ.get("ARTIO_BIN") or pathlib.Path.home() / ".artio" / "bin") / "artio-run"
    if not binary.is_file():
        sys.exit(f"ehr.py: artio-run is not at {binary}, so the runs' contexts cannot name it; "
                 f"run ./setup.sh, or set ARTIO_BIN to the directory holding the artio-run the jobs run")
    h = hashlib.sha256()
    try:
        with open(binary, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        out = subprocess.run([str(binary), "version"], capture_output=True, text=True,
                             timeout=30, check=True).stdout
    except (OSError, subprocess.SubprocessError) as e:
        sys.exit(f"ehr.py: artio-run at {binary} could not be identified: {e}")
    m = re.match(r"\s*artio-run\s+(\S+)(?:\s+\(([0-9A-Za-z]+)\))?(\s+\(modified\))?", out)
    version = ("artio-run/" + m.group(1) + (f"+{m.group(2)}" if m.group(2) else "")
               + (".modified" if m.group(3) else "")) if m else ""
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._~+/-]*", version):
        sys.exit(f"ehr.py: artio-run at {binary} did not report a usable version: {out.strip()[:200]!r}")
    return {"digest": "sha256:" + h.hexdigest(), "component_version": version}


def _ehr_only(what: str) -> None:
    if SET != "ehr":
        sys.exit(f"ehr.py: {what} uses the scale run's authored contracts, which only the EHR set has; "
                 f"onboard the {SET} set through the UI ({SET}/onboard.sh)")


def contracts(kind: str) -> None:
    _ehr_only("contracts")
    import yaml
    import hashlib
    runner = _runner_identity()
    CONTRACTS.mkdir(parents=True, exist_ok=True)
    CONTEXTS.mkdir(parents=True, exist_ok=True)
    for table in S.TABLES:
        name = S.pipeline_name(kind, table)
        doc = contract_doc(kind, table)
        text = (f"# From deploy/scale/artifacts/contracts/{S.pipeline_name(BORROWED.get(kind, kind), table)}.yaml"
                " by ehr/ehr.py; do not edit.\n"
                + yaml.safe_dump(doc, sort_keys=False, width=100))
        (CONTRACTS / f"{name}.yaml").write_text(text)
        (CONTEXTS / f"context-{name}.json").write_text(json.dumps({
            "tenant_id": "xogta", "project_id": PROJECT,
            "dataset_id": doc["destination"]["table"],
            "correlation_id": str(uuid.uuid5(uuid.NAMESPACE_URL, "artio:ehr:" + name)),
            "environment_id": "platform-demo",
            "identity_audit_handle": "ehr@platform-demo",
            "component_version": runner["component_version"],
            # Changes when the contract does.
            "definition_version": f"{name}/{hashlib.sha256(text.encode()).hexdigest()[:16]}",
            "retention_class": "standard",
            "classification": "phi",
            # What ran it: on this machine no image, so the digest of the
            # artio-run binary the job runs, which is what the field pins.
            "container_image_digest": runner["digest"],
            "runner_digest": runner["digest"],
        }, indent=1))
    print(f"  {kind:<9} {len(S.TABLES)} contracts")


# ------------------------------------------------------ the platform side --

INGEST = os.environ.get("ARTIO_INGEST_API", "http://127.0.0.1:" + _port("ARTIO_INGEST_API_PORT", "8081"))
# What artio-extract calls each engine, which is what a connection's kind is.
CONNECTION_KIND = {"postgres": "postgres", "mysql": "mysql", "mariadb": "mariadb", "oracle": "oracle",
                   "sqlserver": "sqlserver", "db2": "db2", "sybase": "sybase", "hana": "hana",
                   "mongodb": "mongodb", "sqlite": "sqlite"}
# Where each engine keeps the EHR tables: the schema the onboarding is pointed at.
SCHEMA = {"postgres": "public", "mysql": DS["database"], "mariadb": DS["database"], "oracle": "SYSTEM",
          "sqlserver": "dbo", "db2": "DB2INST1", "sybase": "dbo", "hana": DS["database"].upper(),
          "mongodb": DS["database"], "sqlite": ""}


def connection_name(kind: str) -> str:
    return f"{SET}-{kind}"


def connect(kind: str) -> None:
    """Add the database to Artio Ingest. A credential by reference: the DSN is
    in the environment env.sh sets, never in the API's store."""
    if kind not in DATABASES:
        sys.exit(f"ehr: {kind} is a file kind; only a database is onboarded by schema")
    body = {"name": connection_name(kind), "kind": CONNECTION_KIND[kind], "environment": "dev",
            "dsn_ref": "env:" + DSN_REF[kind]}
    if kind == "hana":
        body["options"] = dict(HANA_OPTIONS)
    elif kind == "mongodb":
        body["options"] = dict(MONGODB_OPTIONS)
    req = urllib.request.Request(f"{INGEST}/v1/connections", method="POST", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- INGEST is ARTIO_INGEST_API or http://127.0.0.1:$ARTIO_INGEST_API_PORT; fixed /v1/connections route
        with urllib.request.urlopen(req, timeout=30) as r:  # nosec B310 -- INGEST is ARTIO_INGEST_API or http://127.0.0.1:$ARTIO_INGEST_API_PORT; fixed /v1/connections route
            state = json.loads(r.read()).get("credential")
    except urllib.error.HTTPError as e:
        detail = e.read().decode()[:300]
        if e.code != 409:
            sys.exit(f"ehr: {connection_name(kind)} was refused ({e.code}): {detail}")
        # Already added, by an earlier run of this procedure: what it says now.
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- INGEST is ARTIO_INGEST_API or http://127.0.0.1:$ARTIO_INGEST_API_PORT; fixed /v1/connections route
        with urllib.request.urlopen(f"{INGEST}/v1/connections", timeout=30) as r:  # nosec B310 -- INGEST is ARTIO_INGEST_API or http://127.0.0.1:$ARTIO_INGEST_API_PORT; fixed /v1/connections route
            state = next((c.get("credential") for c in json.loads(r.read())
                          if c["name"] == connection_name(kind)), None)
    if state not in ("resolved", "runtime"):
        sys.exit(f"ehr: {connection_name(kind)} has no usable credential ({state}): is {DSN_REF[kind]} set?")
    print(f"  {kind:<9} connection {connection_name(kind)} ({SCHEMA[kind] or 'main'})")


def spec(kind: str) -> None:
    """What someone who knows these tables would tell the review screen.

    Each table's sensitive columns and their protection (the schema's own
    classification), and which column says a row changed: updated_ts where a
    table has one. Keys are not listed: every table declares its primary key,
    and the review is expected to have proposed it.
    """
    prefix = S.PREFIX[kind]
    tables = {}
    for t, cols in S.TABLES.items():
        tables[f"{prefix}_{t}"] = {
            "delta": "updated_ts" if any(c[0] == "updated_ts" for c in cols) else None,
            # A collection's key is _id, whatever the relational schema
            # called it: the loader stores the table's key there, and the
            # connector reports _id, as MongoDB itself declares.
            "key": "_id" if kind == "mongodb" else S.primary_key(t),
            "columns": {c[0]: list(c[3]) for c in cols if c[3]},
        }
    doc = {"connection": connection_name(kind), "schema": SCHEMA[kind], "pattern": f"{prefix}_*",
           "catalog": "bank-lake", "namespace": DS["namespace"], "prefix": "onb-", "subject_type": DS["subject"],
           "tables": tables}
    STATE.mkdir(parents=True, exist_ok=True)
    (STATE / f"spec-{kind}.json").write_text(json.dumps(doc, indent=1))
    print(f"  {kind:<9} spec: {len(tables)} tables, "
          f"{sum(1 for t in tables.values() if t['delta'])} with a delta column")


CHANGED_TS = "2027-01-01T00:00:00"   # later than anything the generator writes


def check(kind: str, first: str, second: str) -> int:
    """What the two runs and the lake say, against what was loaded and changed.

    The first run reads every row of every table. The second, after change,
    reads only the changed rows of a table with a delta column (an incremental
    upsert) and every row of the rest (a daily snapshot); a kind read whole
    (FULL_READ) reads every row of every table again. And the lake holds
    each table once: a merge, not a second copy.
    """
    one, two = json.load(open(first))["runs"], json.load(open(second))["runs"]
    changed = json.loads((STATE / f"changed-{kind}.json").read_text())
    prefix, rows, problems = S.PREFIX[kind], M.ROWS, []
    for t in S.TABLES:
        name = f"{prefix}_{t}"
        r1 = next((v for k, v in one.items() if k.lower().endswith(name)), None)
        r2 = next((v for k, v in two.items() if k.lower().endswith(name)), None)
        if not r1 or r1["status"] != "SUCCESS" or r1.get("rows") != rows:
            problems.append(f"{name}: first run {r1 and r1['status']}, {r1 and r1.get('rows')} rows (want {rows})")
        want2 = rows if kind in FULL_READ else changed.get(t, rows)
        if not r2 or r2["status"] != "SUCCESS" or r2.get("rows") != want2:
            problems.append(f"{name}: second run {r2 and r2['status']}, {r2 and r2.get('rows')} rows (want {want2})")
        total = _lake_rows(f"{DS['namespace']}.{name}")
        if total != rows:
            problems.append(f"{name}: the lake holds {total} rows (want {rows})")
    incr = sum(1 for t in S.TABLES if t in changed)
    if kind in FULL_READ:
        second = (f"{len(S.TABLES)} full reads ({incr} merged on keys, {len(S.TABLES) - incr} snapshots; "
                  f"{sum(changed.values())} rows had changed)")
    else:
        second = (f"{incr} incremental ({sum(changed.values())} changed rows read), "
                  f"{len(S.TABLES) - incr} snapshots")
    print(f"  {kind:<9} {len(S.TABLES)} tables: first run {rows} rows each; second run {second}; "
          f"lake {rows} rows each" + ("" if not problems else f" -- {len(problems)} problems:"))
    for p in problems:
        print(f"    {p}")
    return 1 if problems else 0


def _drop_lake(kind: str) -> None:
    """The kind's tables in the lake go with the source they were loaded from:
    reloaded data starts again from an empty destination, so its first run is
    the full load again and not an increment past the last data's watermark.

    So does each onboarded pipeline's run history (where the Onboard schema
    page's registration keeps it, ARTIO_PIPELINES_DIR, as estate.sh sets it):
    with no watermark on the destination, artio-run continues from the last
    run it recorded, which belonged to the data just replaced."""
    import shutil
    runs = DEMO / ".state" / "pipelines" / "runs"
    for table in S.TABLES:
        shutil.rmtree(runs / f"onb-{S.PREFIX[kind]}-{table.replace('_', '-')}", ignore_errors=True)
    dropped = 0
    for table in S.TABLES:
        url = (f"http://127.0.0.1:{_port('ARTIO_CATALOG_PORT', '8182')}/v1/namespaces/{DS['namespace']}/tables/"
               f"{S.PREFIX[kind]}_{table}?purgeRequested=true")
        try:
            # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- loopback catalog on $ARTIO_CATALOG_PORT; namespace from DATASETS, table from the schema PREFIX/TABLES constants
            urllib.request.urlopen(urllib.request.Request(url, method="DELETE"), timeout=30).close()  # nosec B310 -- loopback catalog on $ARTIO_CATALOG_PORT; namespace from DATASETS, table from the schema PREFIX/TABLES constants
            dropped += 1
        except urllib.error.HTTPError as e:
            if e.code != 404:
                raise SystemExit(f"ehr.py: could not drop {DS['namespace']}.{S.PREFIX[kind]}_{table} "
                                 f"from the lake: {e}")
        except urllib.error.URLError:
            return  # no lake up: nothing of this kind's is in it to drop
    if dropped:
        print(f"  {kind:<9} {dropped} earlier lake tables dropped")


def _lake_rows(table: str) -> int | None:
    """The table's row count from its current snapshot, as the catalog has it.

    Snapshot tables are partitioned by business_date, and both runs of a day
    replace that day's partition, so one day's rows is the whole table here."""
    ns, tbl = table.split(".", 1)
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- loopback catalog on $ARTIO_CATALOG_PORT; ns/tbl are the DATASETS namespace and this script's own pipeline table name
        with urllib.request.urlopen(f"http://127.0.0.1:{_port('ARTIO_CATALOG_PORT', '8182')}/v1/namespaces/{ns}/tables/{tbl}", timeout=30) as r:  # nosec B310 -- loopback catalog on $ARTIO_CATALOG_PORT; ns/tbl are the DATASETS namespace and this script's own pipeline table name
            m = json.loads(r.read())["metadata"]
    except (urllib.error.URLError, KeyError, ValueError):
        return None
    cur = m.get("current-snapshot-id")
    snap = next((s for s in m.get("snapshots", []) if s["snapshot-id"] == cur), None)
    return int(snap["summary"].get("total-records", -1)) if snap else None


def change(kind: str) -> dict[str, int]:
    """Every 20th row of each table that has updated_ts, stamped later.

    What a source system's day looks like to an incremental reader: some rows
    changed, their change time moved past everything loaded so far. Returns the
    rows changed per table so the run that follows can be checked against it.
    """
    prefix = S.PREFIX[kind]
    tables = [t for t in S.TABLES if any(c[0] == "updated_ts" for c in S.TABLES[t])]
    mod = (lambda pk: f"{pk} % 20 = 0") if kind in ("sqlserver", "sybase", "sqlite") else (lambda pk: f"MOD({pk}, 20) = 0")
    stmts = {t: f"UPDATE {prefix}_{t} SET updated_ts = '{CHANGED_TS}' WHERE {mod(S.primary_key(t))}"  # nosec B608 -- prefix, table and key from the schema PREFIX/TABLES/primary_key constants; CHANGED_TS is a literal
             for t in tables}
    counts: dict[str, int] = {}
    # The rows the WHERE above picks: keys run from 100001 up.
    picked = sum(1 for i in range(M.ROWS) if (100001 + i) % 20 == 0)
    if kind == "sybase":
        import load_sybase as Y
        out = Y.isql("".join(s + "\ngo\n" for s in stmts.values()), DS["database"])
        if Y.errors(out):
            sys.exit(f"ehr: sybase change failed: {Y.errors(out)[:3]}")
        counts = {t: picked for t in tables}
    elif kind == "hana":
        import load_hana as H
        schema = DS["database"].upper()
        out = H.hdbsql("".join(f"{s.replace('UPDATE ', f'UPDATE {schema}.', 1)};\n" for s in stmts.values()))
        if out.returncode:
            sys.exit(f"ehr: hana change failed: {(out.stdout + out.stderr)[-400:]}")
        counts = {t: picked for t in tables}
    elif kind == "mongodb":
        # No SQL: the same rows (key a multiple of 20), the same new stamp.
        counts = _mongodb().change(tables, CHANGED_TS)
    elif kind == "db2":
        import load_db2 as D
        D.CONTAINER, D.DB = "artio-src-db2", "EMR"
        out = D.db2("\n".join(s + ";" for s in stmts.values()))
        if out.returncode not in (0, 1, 2):
            sys.exit(f"ehr: db2 change failed: {out.stdout[-400:]}")
        counts = {t: len([i for i in range(M.ROWS) if i % 20 == 0]) for t in tables}
    else:
        conn = _connect(kind)
        cur = conn.cursor()
        for t, s in stmts.items():
            cur.execute(s)
            counts[t] = cur.rowcount
        conn.commit()
        conn.close()
    print(f"  {kind:<9} {sum(counts.values())} rows changed in {len(counts)} tables "
          f"({', '.join(f'{t} {n}' for t, n in counts.items())})")
    (STATE / f"changed-{kind}.json").write_text(json.dumps(counts))
    return counts


def _mongodb():
    """deploy/scale/load_mongodb.py, pointed at this set's database and
    signed in with the password env.sh hands over as a file (or, run without it, the one
    estate.sh and env.sh generated into .state/mongodb.env)."""
    import load_mongodb as L
    L.DB = DS["database"]   # a database a set, as MySQL has them
    # env.sh hands it over as a file (NAME_FILE), the way the Artio tools read it.
    pw = os.environ.get(DSN_REF["mongodb"], "")
    pw_file = os.environ.get(DSN_REF["mongodb"] + "_FILE", "")
    if not pw and pw_file and os.path.isfile(pw_file):
        pw = pathlib.Path(pw_file).read_text().strip()
    kept = DEMO / ".state" / "mongodb.env"
    if not pw and kept.exists():
        pw = next((l.split("=", 1)[1].strip() for l in kept.read_text().splitlines()
                   if l.startswith("ARTIO_MONGODB_PASSWORD=")), "")
    L.PASSWORD = pw
    return L


def _connect(kind: str):
    if kind == "sqlite":
        import sqlite3
        return sqlite3.connect(M.DATA / "sqlite" / f"{DS['database']}.db")
    if kind == "postgres":
        import psycopg
        return psycopg.connect("postgresql://artio:artiopw@127.0.0.1:" + _port("ARTIO_SRC_PG_PORT", "5433") + "/sourcedb")
    if kind in ("mysql", "mariadb"):
        import pymysql
        return pymysql.connect(host="127.0.0.1", port=55541 if kind == "mysql" else 55542,
                               user="root", password="artio", database=DS["database"])
    if kind == "oracle":
        import oracledb
        return oracledb.connect(user="system", password="artio", dsn="localhost:" + _port("ARTIO_ORACLE_PORT", "55544") + "/FREEPDB1")
    if kind == "sqlserver":
        import pymssql
        return pymssql.connect(server="localhost", port=55543, user="sa",
                               password="Artio_Passw0rd!", database="master")
    raise SystemExit(f"ehr: no connection for {kind}")


# ----------------------------------------------------------- orchestra --

API = f"http://127.0.0.1:{_port('ARTIO_ORCHESTRA_PORT', '8080')}/projects/{PROJECT}"
H = {"X-Artio-Orchestra-Project-ID": PROJECT, "X-Artio-Orchestra-Operator-ID": os.environ.get("USER") or "operator",
     "X-Artio-Orchestra-Operator-Roles": "operator,admin", "Content-Type": "application/json"}


def call(method: str, path: str, body=None):
    req = urllib.request.Request(API + path, method=method, headers=H,
                                 data=json.dumps(body).encode() if body is not None else None)
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- API is http://127.0.0.1:$ARTIO_ORCHESTRA_PORT/projects/retail-banking; paths are this script's own routes
        with urllib.request.urlopen(req, timeout=30) as r:  # nosec B310 -- API is http://127.0.0.1:$ARTIO_ORCHESTRA_PORT/projects/retail-banking; paths are this script's own routes
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:300]


def job_id(name: str) -> str:
    return "ehr-" + name


def register(kind: str) -> None:
    _ehr_only("register")
    lane = int(os.environ.get("EHR_PARALLEL", "4"))
    call("PUT", f"/resources/{LANE}", {"capacity": lane})
    binary = os.environ.get("ARTIO_BIN") or str(pathlib.Path.home() / ".artio" / "bin")
    env = {"ARTIO_BIN": binary, "ARTIO_CONTRACTS_DIR": str(CONTRACTS), "ARTIO_CONTEXT_DIR": str(CONTEXTS),
           "ARTIO_RUN_STATE": str(STATE / "runs"), "ARTIO_EVIDENCE_DIR": str(STATE / "evidence")}
    for table in S.TABLES:
        name = S.pipeline_name(kind, table)
        jid = job_id(name)
        body = {"job_id": jid, "name": f"EHR: {kind} {table} -> {S.target_table(kind, table)}", "job_type": "batch",
                "launch_spec": {"runtime_type": "SHELL", "target_environment_ref": "platform-demo",
                                "execution_mode": "LOCAL_POD", "image": "host",
                                "command": [str(DEMO / "artio-orchestra" / "run-job.sh"), "ingest", name],
                                "env": env, "resources": {"max_concurrent": 1}},
                "dependencies": [], "priority": 0, "retries": 0, "timeout_seconds": 1800,
                "extra_attributes_base64": "", "enabled": True}
        s, _ = call("POST", "/jobs", body)
        if s != 201:
            _, cur = call("GET", f"/jobs/{jid}")
            s, _ = call("PUT", f"/jobs/{jid}?expected_version={cur['version']}", body)
        # Run by hand only (ehr.sh asks), one lane each.
        sched = {"tenant_id": "xogta", "child_airflow_ref": "none", "environment_name": "platform-demo",
                 "dependencies": [], "dependency_logic": "ALL", "local_trigger_details": {}, "actions": [],
                 "misfire_policy": "SKIP", "global_resource": {"resource": LANE, "amount": 1},
                 "time_trigger": {"time_zone": "UTC", "cron": "0 0 30 2 *", "run_times": []}}
        if call("POST", f"/jobs/{jid}/schedule", sched)[0] != 201:
            _, cur = call("GET", f"/jobs/{jid}/schedule")
            v = cur.get("version") if isinstance(cur, dict) else None
            call("DELETE", f"/jobs/{jid}/schedule" + (f"?expected_version={v}" if v else ""))
            call("POST", f"/jobs/{jid}/schedule", sched)
    print(f"  {kind:<9} {len(S.TABLES)} jobs (lane of {lane})")


def run(selected: list[str]) -> int:
    _ehr_only("run")
    since = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime())
    wanted = {job_id(n): k for k in selected for n in pipelines(k)}
    for jid in wanted:
        s, b = call("POST", f"/jobs/{jid}/runs")
        if s != 202:
            sys.exit(f"ehr: {jid} could not be started ({s}): {b}")
    print(f"  {len(wanted)} pipelines requested", flush=True)
    timeout, t0, done = int(os.environ.get("EHR_TIMEOUT", "3600")), time.time(), {}
    while True:
        s, runs = call("GET", "/runs?limit=1000")
        for r in runs if s == 200 else []:
            jid = r.get("job_id")
            if jid in wanted and (r.get("started_at") or "") >= since and r.get("status") not in ("RUNNING",):
                done[jid] = r
        if len(done) == len(wanted) or time.time() - t0 > timeout:
            break
        time.sleep(5)
    print(f"\n  {'source kind':<11} {'ran':>4} {'passed':>7} {'failed':>7}")
    failed = []
    for k in selected:
        ids = [job_id(n) for n in pipelines(k)]
        ok = sum(1 for j in ids if done.get(j, {}).get("status") == "SUCCESS")
        bad = [j for j in ids if j in done and done[j].get("status") != "SUCCESS"]
        failed += bad
        print(f"  {k:<11} {sum(1 for j in ids if j in done):>4} {ok:>7} {len(bad):>7}")
    missing = [j for j in wanted if j not in done]
    print(f"\n  {len(wanted)} pipelines: {sum(1 for r in done.values() if r.get('status') == 'SUCCESS')} passed, "
          f"{len(failed)} failed" + (f", {len(missing)} did not finish in {timeout}s" if missing else ""))
    for j in failed[:20]:
        print(f"    failed: {j} (log: .state/artio-orchestra/agent-logs/{done[j].get('correlation_id')}.log)")
    return 1 if failed or missing else 0


def written(table: str, row: dict) -> dict:
    """A row as its fixed-width record holds it: text cut to its PIC and
    right-trimmed, a number as its last digits, scaled by any V."""
    import decimal
    out = {}
    for name, _, pic, _ in S.TABLES[table]:
        width, raw = M.field_width(pic), str(row[name])
        if pic.startswith("X("):
            out[name] = raw[:width].rstrip()
            continue
        right = pic.split("V", 1)[1] if "V" in pic else ""
        scale = int(right[right.index("(") + 1:right.index(")")]) if "(" in right else len(right)
        digits = "".join(ch for ch in raw if ch.isdigit())[-width:] or "0"
        out[name] = decimal.Decimal(int(digits)).scaleb(-scale)
    return out


def same(got, expect) -> bool:
    import decimal
    if isinstance(expect, str):
        return got == expect
    return got is not None and not isinstance(got, bool) and decimal.Decimal(str(got)) == expect


def mainframeconv(kind: str) -> None:
    """The kind's files read again by mainframeconv, and every value checked.

    artio-decode reads the EBCDIC files into the lake; mainframeconv, the
    standalone converter on the same gomainframe, reads them here with only
    the copybook, and what it gives must be the rows the files were written
    from: every row, every column, text trimmed, numbers as numbers.
    """
    if kind != "ebcdic":
        return
    import subprocess
    import tempfile
    tool = pathlib.Path(os.environ.get("ARTIO_BIN", pathlib.Path.home() / ".artio" / "bin")) / "mainframeconv"
    if not tool.exists():
        sys.exit(f"ehr.py: {tool} is missing; run ./setup.sh")
    d, prefix, bad, total = M.DATA / kind, S.PREFIX[kind], [], 0
    for table in S.TABLES:
        stem = d / f"{prefix}_{table}"
        with tempfile.NamedTemporaryFile(suffix=".jsonl") as out:
            r = subprocess.run([str(tool), "-copybook", f"{stem}.cpy", "-data", f"{stem}.dat",
                                "-codepage", "cp037", "-output-format", "jsonl", "-out", out.name, "-stats=false"],
                               capture_output=True, text=True)
            if r.returncode != 0:
                bad.append(f"{table}: mainframeconv failed: {r.stderr.strip()[-300:]}")
                continue
            got = [json.loads(line) for line in pathlib.Path(out.name).read_text().splitlines() if line]
        want = M.rows_for(table)
        if len(got) != len(want):
            bad.append(f"{table}: {len(got)} rows, the file was written with {len(want)}")
            continue
        for i, (g, w) in enumerate(zip(got, want)):
            wrong = next((f"{name}: {g.get(name)!r}, written as {expect!r}"
                          for name, expect in written(table, w).items()
                          if not same(g.get(name), expect)), None)
            if wrong:
                bad.append(f"{table} row {i + 1} {wrong}")
                break
        total += len(got)
        print(f"  {prefix}_{table:<16} {len(got):>6} rows: {'DIFFERENT' if bad and bad[-1].startswith(table) else 'same'}")
    for b in bad:
        print(f"  {b}", file=sys.stderr)
    if bad:
        sys.exit(f"mainframeconv: {len(bad)} tables differ from the rows their files were written from")
    print(f"mainframeconv: {len(S.TABLES)} {kind} files, {total:,} rows, every value as written")


def main() -> int:
    if len(sys.argv) < 2 or sys.argv[1] not in ("list", "data", "contracts", "register", "run",
                                                 "connect", "change", "spec", "check", "mainframeconv"):
        sys.exit(__doc__)
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "check":
        return check(args[0], args[1], args[2])
    if cmd == "list":
        for k in KINDS:
            need = ENGINE.get(k, "no engine")
            print(f"  {k:<9} {len(S.TABLES)} tables   {need}")
        return 0
    selected = kinds(args)
    if cmd == "run":
        return run(selected)
    for k in selected:
        {"data": data, "contracts": contracts, "register": register,
         "connect": connect, "change": change, "spec": spec, "mainframeconv": mainframeconv}[cmd](k)
    return 0


if __name__ == "__main__":
    sys.exit(main())
