"""Run the whole EMR set through direct-ingest, and time it against the staged path.

Takes the contracts the matrix already authored, switches them to
direct-ingest, and runs them. Reusing the authored contract is deliberate: the
comparison is of the execution shape, and re-authoring would drag Presidio's
sixty seconds into a measurement about I/O.
"""

from __future__ import annotations

import json
import os
import pathlib
import subprocess
import sys
import time
import urllib.error
import urllib.request

import yaml

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import emr_schema as S

ROOT = pathlib.Path.home() / ".artio" / "scale"
CONTRACTS = ROOT / "out" / "contracts"
DIRECT = ROOT / "out" / "direct-contracts"
RESULTS = ROOT / "out" / "results" / "direct.jsonl"
BIN = pathlib.Path.home() / ".artio" / "bin"
WAREHOUSE = pathlib.Path.home() / ".artio" / "warehouse"
CATALOG = "http://localhost:8181"

# Only the engines artio-extract actually has a driver for. sqlite is absent
# because it has none — the matrix found that by having 18 contracts validate
# happily and then fail at execution.
ENGINES = ["postgres", "mysql", "mariadb"]


def provision(name: str, fields: list[dict]) -> str:
    schema = {"type": "struct", "schema-id": 0, "fields": [
        {"id": i + 1, "name": f["name"], "required": False,
         "type": f.get("iceberg_type") or "string"}
        for i, f in enumerate(fields)]}
    # nosemgrep: python.lang.security.audit.insecure-transport.urllib.insecure-request-object.insecure-request-object -- plain http to the CATALOG constant http://localhost:8181, the loopback-only local catalog
    req = urllib.request.Request(
        f"{CATALOG}/v1/namespaces/emr/tables", method="POST",
        data=json.dumps({"name": name, "schema": schema}).encode(),
        headers={"content-type": "application/json"})
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- CATALOG is the constant http://localhost:8181; body names the table from the matrix's authored contract
        urllib.request.urlopen(req, timeout=60)  # nosec B310 -- CATALOG is the constant http://localhost:8181; body names the table from the matrix's authored contract
        return "created"
    except urllib.error.HTTPError as e:
        return "exists" if e.code == 409 else f"error {e.code}"


def run_one(engine: str, table: str) -> dict:
    prefix = S.PREFIX[engine]
    src = CONTRACTS / f"{S.pipeline_name(engine, table)}.yaml"
    if not src.exists():
        return {"pipeline": f"direct-{prefix}-{table}", "ok": False,
                "error": f"no authored contract at {src}"}

    doc = yaml.safe_load(src.read_text())
    name = f"direct-{prefix}-{table.replace('_', '-')}"
    target = f"direct_{prefix}_{table}"
    doc["name"] = name
    doc["run"] = {"flow": "direct-ingest"}
    doc["destination"]["table"] = f"emr.{target}"
    doc["destination"]["load"] = {"mode": "append"}
    doc["destination"]["landed_prefix"] = f"file://{WAREHOUSE}/emr/{target}/data"

    DIRECT.mkdir(parents=True, exist_ok=True)
    path = DIRECT / f"{name}.yaml"
    path.write_text(yaml.safe_dump(doc, sort_keys=False))

    (WAREHOUSE / "emr" / target / "data").mkdir(parents=True, exist_ok=True)
    prov = provision(target, doc["schema"]["fields"])

    env = dict(os.environ)
    env["PATH"] = f"{BIN}:{env.get('PATH', '')}"
    # The lab's lake is this box's REST catalog over a local warehouse: on
    # site, so the classified columns the EMR set carries in the clear may
    # land in it. Nothing in an inline REST contract can show that, so the
    # run says it; a lake elsewhere is held to protected.
    env["ARTIO_EGRESS"] = "permitted"
    started = time.time()
    proc = subprocess.run([str(BIN / "artio-run"), "run", str(path)],
                          capture_output=True, text=True, timeout=900,
                          env=env, cwd=str(ROOT))
    elapsed = round(time.time() - started, 2)

    # The measurement that matters: did anything get staged locally?
    staged = list((ROOT / "state" / name).glob("runs/*/extract.parquet"))

    return {"pipeline": name, "engine": engine, "table": table,
            "target": f"emr.{target}", "provision": prov,
            "ok": proc.returncode == 0, "seconds": elapsed,
            "locally_staged_files": len(staged),
            "stderr": proc.stderr[-600:] if proc.returncode else ""}


def main():
    RESULTS.parent.mkdir(parents=True, exist_ok=True)
    total = len(ENGINES) * len(S.TABLES)
    done = 0
    with RESULTS.open("a") as fh:
        for engine in ENGINES:
            for table in S.TABLES:
                r = run_one(engine, table)
                fh.write(json.dumps(r) + "\n")
                fh.flush()
                done += 1
                print(f"[{done:>3}/{total}] {'ok ' if r.get('ok') else 'FAIL'} "
                      f"{r['pipeline']:<28} {r.get('seconds', 0):>6.1f}s "
                      f"staged={r.get('locally_staged_files', '?')} "
                      f"{'' if r.get('ok') else (r.get('error') or r.get('stderr', ''))[:140]}",
                      flush=True)
    print(f"written: {RESULTS}")


if __name__ == "__main__":
    main()
