"""The EHR set: eighteen EMR tables in every source kind the platform reads.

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
SCALE = DEMO.parent / "scale"
STATE = DEMO / ".state" / "ehr"
CONTRACTS, CONTEXTS = STATE / "contracts", STATE / "contexts"
# The generator reads its output root and row count when imported.
os.environ.setdefault("SCALE_ROOT", str(STATE))
os.environ.setdefault("SCALE_ROWS", os.environ.get("EHR_ROWS", "2000"))
sys.path.insert(0, str(SCALE))
import emr_schema as S  # noqa: E402
import make_sources as M  # noqa: E402

FILES = ["csv", "jsonl", "parquet", "avro", "fixed", "ebcdic"]
DATABASES = ["sqlite", "postgres", "mysql", "mariadb", "oracle", "sqlserver", "db2"]
KINDS = FILES + DATABASES
# The engine each database kind needs up, as estate.sh names it.
ENGINE = {"postgres": "src-pg", "mysql": "mysql", "mariadb": "mariadb",
          "oracle": "oracle", "sqlserver": "mssql", "db2": "db2"}
DSN_REF = {"postgres": "EHR_DSN_PG", "mysql": "EHR_DSN_MYSQL", "mariadb": "EHR_DSN_MARIA",
           "sqlserver": "EHR_DSN_MSSQL", "oracle": "EHR_DSN_ORACLE", "db2": "EHR_DSN_DB2",
           "sqlite": "EHR_DSN_SQLITE"}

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
        db = M.DATA / "sqlite" / "emr.db"
        db.parent.mkdir(parents=True, exist_ok=True)
        M.load_sqlite(db, prefix)
    elif kind == "postgres":
        M.load_via_dsn("postgresql://artio:artiopw@127.0.0.1:5433/sourcedb", prefix, "postgres")
    elif kind in ("mysql", "mariadb"):
        port = 55541 if kind == "mysql" else 55542
        M.load_via_dsn(f"mysql://root:artio@127.0.0.1:{port}/emr", prefix, "mysql")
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
        made = D.db2("SELECT COUNT(*) FROM SYSCAT.TABLES WHERE TABSCHEMA = 'DB2INST1' AND TABNAME LIKE 'DB2\\_%' ESCAPE '\\';")
        # The count is the line under the column's dashes; "1 record(s)
        # selected" comes after it and is not the answer.
        lines = [l.strip() for l in made.stdout.splitlines()]
        dash = next((i for i, l in enumerate(lines) if l and set(l) == {"-"}), None)
        n = int(lines[dash + 1]) if dash is not None and dash + 1 < len(lines) and lines[dash + 1].isdigit() else -1
        if n != len(S.TABLES):
            raise SystemExit(f"db2: {n} of {len(S.TABLES)} tables exist after the load")
    print(f"  {kind:<9} {len(S.TABLES)} tables x {M.ROWS} rows")


# ------------------------------------------------------------- contracts --

def contract_doc(kind: str, table: str) -> dict:
    """The authored contract, made this demo's: bank-lake, this checkout's
    files, this demo's credentials. Everything a person decided in the UI
    (classification, protection, keys, rules) is kept as it was."""
    import yaml
    name = S.pipeline_name(kind, table)
    c = yaml.safe_load((SCALE / "artifacts" / "contracts" / f"{name}.yaml").read_text())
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


def _toolchain_digest() -> str:
    import hashlib
    binary = pathlib.Path(os.environ.get("ARTIO_BIN") or pathlib.Path.home() / ".artio" / "bin") / "artio-run"
    h = hashlib.sha256()
    with open(binary, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return "sha256:" + h.hexdigest()


def contracts(kind: str) -> None:
    import yaml
    CONTRACTS.mkdir(parents=True, exist_ok=True)
    CONTEXTS.mkdir(parents=True, exist_ok=True)
    for table in S.TABLES:
        name = S.pipeline_name(kind, table)
        doc = contract_doc(kind, table)
        (CONTRACTS / f"{name}.yaml").write_text(
            f"# From deploy/scale/artifacts/contracts/{name}.yaml by ehr/ehr.py; do not edit.\n"
            + yaml.safe_dump(doc, sort_keys=False, width=100))
        (CONTEXTS / f"context-{name}.json").write_text(json.dumps({
            "tenant_id": "xogta", "project_id": PROJECT,
            "dataset_id": doc["destination"]["table"],
            "correlation_id": str(uuid.uuid5(uuid.NAMESPACE_URL, "artio:ehr:" + name)),
            "environment_id": "platform-demo",
            "identity_audit_handle": "ehr@platform-demo",
            "component_version": "artio-run/0.1.0",
            "definition_version": f"{name}/1",
            "retention_class": "standard",
            "classification": "phi",
            # What ran it: on this machine no image, so the digest of the
            # artio-run binary the job runs, which is what the field pins.
            "container_image_digest": _toolchain_digest(),
        }, indent=1))
    print(f"  {kind:<9} {len(S.TABLES)} contracts")


# ----------------------------------------------------------- orchestra --

def _port() -> str:
    if os.environ.get("ARTIO_ORCHESTRA_PORT"):
        return os.environ["ARTIO_ORCHESTRA_PORT"]
    kept = DEMO / ".state" / "ports.env"
    for line in (kept.read_text().splitlines() if kept.exists() else []):
        if line.startswith("ARTIO_ORCHESTRA_PORT="):
            return line.split("=", 1)[1].strip()
    return "8080"


API = f"http://127.0.0.1:{_port()}/projects/{PROJECT}"
H = {"X-Artio-Orchestra-Project-ID": PROJECT, "X-Artio-Orchestra-Operator-ID": os.environ.get("USER") or "operator",
     "X-Artio-Orchestra-Operator-Roles": "operator,admin", "Content-Type": "application/json"}


def call(method: str, path: str, body=None):
    req = urllib.request.Request(API + path, method=method, headers=H,
                                 data=json.dumps(body).encode() if body is not None else None)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:300]


def job_id(name: str) -> str:
    return "ehr-" + name


def register(kind: str) -> None:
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


def main() -> int:
    if len(sys.argv) < 2 or sys.argv[1] not in ("list", "data", "contracts", "register", "run"):
        sys.exit(__doc__)
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "list":
        for k in KINDS:
            need = ENGINE.get(k, "no engine")
            print(f"  {k:<9} {len(S.TABLES)} tables   {need}")
        return 0
    selected = kinds(args)
    if cmd == "run":
        return run(selected)
    for k in selected:
        {"data": data, "contracts": contracts, "register": register}[cmd](k)
    return 0


if __name__ == "__main__":
    sys.exit(main())
