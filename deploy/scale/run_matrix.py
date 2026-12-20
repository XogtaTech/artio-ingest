"""Drive 180 pipelines through the platform the way the platform is used.

Nothing here hand-writes a contract. Every pipeline goes the route a person
would take through the UI, over the same HTTP API the UI calls:

    register connection -> discover schema -> classify -> accept -> save draft
    -> render and validate the contract -> provision the table -> artio-run run

That matters more than it sounds. Hand-authoring 180 contracts would test the
YAML parser and nothing else; going through the API exercises the schema
readers, the Presidio classifier, the draft store, contract rendering, and
artio-run's own validation — which is where the failures actually are.

The one step that is not the platform's is provisioning the destination table:
`artio-run provision` is designed and not built, so the table is created
directly against the Iceberg REST catalog. That is recorded as a gap rather
than hidden, because it is exactly the sort of thing a scale run should surface.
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

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import emr_schema as S

API = os.environ.get("ARTIO_API", "http://localhost:8081")
CATALOG = os.environ.get("ARTIO_CATALOG", "http://localhost:8181")
ROOT = pathlib.Path(os.environ.get("SCALE_ROOT", pathlib.Path.home() / ".artio" / "scale"))
DATA = ROOT / "data"
OUT = ROOT / "out"
CONTRACTS = OUT / "contracts"
RESULTS = OUT / "results"
BIN = pathlib.Path.home() / ".artio" / "bin"
STATE = ROOT / "runstate"

# The names a connection's dsn_env carries. Each is a secret, read as every
# Artio secret is: from the owner-only file SCALE_DSN_PG_FILE (and so on)
# names, in the authoring API and in artio-run alike; the plain variable only
# where ARTIO_ALLOW_ENV_SECRETS=1 was set for both.
DSN_ENV = {
    "postgres": "SCALE_DSN_PG",
    "mysql": "SCALE_DSN_MYSQL",
    "mariadb": "SCALE_DSN_MARIA",
    "sqlserver": "SCALE_DSN_MSSQL",
    "oracle": "SCALE_DSN_ORACLE",
    "db2": "SCALE_DSN_DB2",
}


def api(method: str, path: str, payload=None, timeout=300):
    req = urllib.request.Request(
        API + path, method=method,
        data=json.dumps(payload).encode() if payload is not None else None,
        headers={"content-type": "application/json"})
    # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- URL is ARTIO_API (default http://localhost:8081) set by whoever runs the matrix; paths are this script's own API routes
    with urllib.request.urlopen(req, timeout=timeout) as r:  # nosec B310 -- URL is ARTIO_API (default http://localhost:8081) set by whoever runs the matrix; paths are this script's own API routes
        body = r.read()
        return json.loads(body) if body else None


def connection_for(stype: str, table: str) -> dict:
    """The connection a person would register for this source."""
    prefix = S.PREFIX[stype]
    name = f"{prefix}-{table.replace('_', '-')}-src"
    base = {"name": name, "environment": "dev"}

    if stype in DSN_ENV:
        # mariadb speaks the MySQL protocol; everything else names itself.
        kind = "mysql" if stype == "mariadb" else stype
        return {**base, "kind": kind,
                "dsn_env": DSN_ENV[stype], "table": f"{prefix}_{table}"}
    if stype == "sqlite":
        # sqlite reads its database path out of the DSN, and credential_state
        # treats sqlite as needing a credential — so a file path has to be
        # supplied the way a password would be. Worth noting: it is not one.
        return {**base, "kind": "sqlite", "dsn_env": "SCALE_DSN_SQLITE",
                "path": str(DATA / "sqlite" / "emr.db"), "table": f"{prefix}_{table}"}
    if stype in ("csv", "jsonl", "parquet", "avro"):
        ext = stype
        return {**base, "kind": stype, "path": str(DATA / stype / f"{prefix}_{table}.{ext}")}
    if stype == "ebcdic":
        return {**base, "kind": "copybook", "encoding": "ebcdic", "code_page": "cp037",
                "path": str(DATA / "ebcdic" / f"{prefix}_{table}.dat"),
                "copybook": str(DATA / "ebcdic" / f"{prefix}_{table}.cpy")}
    if stype == "fixed":
        return {**base, "kind": "fixed", "encoding": "ascii",
                "path": str(DATA / "fixed" / f"{prefix}_{table}.dat"),
                "copybook": str(DATA / "fixed" / f"{prefix}_{table}.cpy")}
    raise ValueError(stype)


def iceberg_type_for(field: dict) -> str:
    return field.get("iceberg_type") or "string"


def provision(target: str, fields: list[dict]) -> str:
    """Create the destination table. Returns 'created', 'exists', or an error."""
    namespace, name = target.split(".", 1)
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- URL is ARTIO_CATALOG (default http://localhost:8181); namespace from emr_schema.target_table()
        urllib.request.urlopen(urllib.request.Request(  # nosec B310 -- URL is ARTIO_CATALOG (default http://localhost:8181); namespace from emr_schema.target_table()
            f"{CATALOG}/v1/namespaces", method="POST",
            data=json.dumps({"namespace": [namespace]}).encode(),
            headers={"content-type": "application/json"}), timeout=30)
    except urllib.error.HTTPError as e:
        if e.code not in (409, 200):
            pass  # namespace already there is the common case

    schema = {"type": "struct", "schema-id": 0, "fields": [
        {"id": i + 1, "name": f["name"], "required": False,
         "type": iceberg_type_for(f)}
        for i, f in enumerate(fields)]}
    body = {"name": name, "schema": schema}
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- URL is ARTIO_CATALOG (default http://localhost:8181); namespace/table from emr_schema.target_table()
        urllib.request.urlopen(urllib.request.Request(  # nosec B310 -- URL is ARTIO_CATALOG (default http://localhost:8181); namespace/table from emr_schema.target_table()
            f"{CATALOG}/v1/namespaces/{namespace}/tables", method="POST",
            data=json.dumps(body).encode(),
            headers={"content-type": "application/json"}), timeout=60)
        return "created"
    except urllib.error.HTTPError as e:
        if e.code == 409:
            return "exists"
        return f"error {e.code}: {e.read()[:200].decode(errors='replace')}"


def write_sidecar(path: str, contract_name: str, fields: list[dict]) -> str:
    """Write the input manifest an ingest-only run expects beside the data.

    The schema is taken from the contract's own field list rather than re-read
    from the file: the run compares the two, and deriving them separately is how
    they end up disagreeing.
    """
    import hashlib

    data = pathlib.Path(path)
    digest = hashlib.sha256(data.read_bytes()).hexdigest()
    rows = 0
    try:
        import pyarrow.parquet as pq
        rows = pq.ParquetFile(data).metadata.num_rows
    except Exception:  # noqa: BLE001 - row count is informational here
        pass

    manifest = {
        "manifest_version": "1",
        "tool": "scale-run-landing",
        "tool_version": "1",
        "mode": "files",
        "table": contract_name,
        "source": {"data_path": str(data), "data_sha256": "sha256:" + digest},
        "output": {"path": str(data), "bytes": data.stat().st_size,
                   "sha256": "sha256:" + digest, "rows": rows},
        "schema": {"fields": fields, "fingerprint": fingerprint(fields)},
        "started_at": "1970-01-01T00:00:00Z",
        "completed_at": "1970-01-01T00:00:00Z",
        "chain": {"self_sha256": "sha256:" + digest},
    }
    out = data.with_name(data.name + ".manifest.json")
    out.write_text(json.dumps(manifest, indent=2) + "\n")
    return str(out)


def fingerprint(fields: list[dict]) -> str:
    """The platform's schema fingerprint, byte-for-byte.

    sha256 over json.Marshal of sorted [NAME_UPPER, type, "true"/"false"]
    triples — the same construction artio-extract and artio-run both use. It has
    to match exactly or the run reports drift on its first execution.
    """
    import hashlib

    canon = sorted(
        [[f["name"].upper(), f.get("type", "string"),
          "true" if f.get("nullable", True) else "false"] for f in fields],
        key=lambda t: (t[0], t[1]))
    blob = json.dumps(canon, separators=(",", ":"))
    return "sha256:" + hashlib.sha256(blob.encode()).hexdigest()


def run_one(stype: str, table: str) -> dict:
    """One pipeline, end to end, recording what happened at every step."""
    started = time.time()
    name = S.pipeline_name(stype, table)
    target = S.target_table(stype, table)
    result = {"pipeline": name, "source_type": stype, "table": table,
              "target": target, "steps": {}}

    def step(key, value):
        result["steps"][key] = value

    try:
        # 1. Register the source, as the Sources page does.
        conn = connection_for(stype, table)
        api("POST", "/v1/connections", conn)
        step("connection", conn["name"])

        # 2. Read the schema through the platform's own reader.
        disc = api("POST", f"/v1/discoveries?connection={conn['name']}&limit=200")
        fields = disc["fields"]
        step("discovered_fields", len(fields))
        if not fields:
            raise RuntimeError("discovery returned no fields")

        # 3. Classify with Presidio, as the Classify page does.
        cls = api("POST", "/v1/classifications",
                  {"connection": conn["name"], "regions": ["CA", "US"]})
        proposals = [c for c in cls["columns"] if c.get("class")]
        step("classified_columns", len(proposals))

        # 4. Accept the proposals. A person does this; the contract records it.
        accepted = []
        for p in proposals:
            entry = {"name": p["column"], "class": p["class"],
                     "mode": p.get("mode") or "none",
                     "classified_by": p.get("basis") or "values"}
            if entry["mode"] == "fpe":
                entry["tweak_scope"] = "column"
            accepted.append(entry)

        # 5. Save the draft and render the contract through the API.
        draft = {
            "name": name,
            "connection": conn["name"],
            # parquet is already the target format and is committed by
            # reference; csv, jsonl and avro are converted first.
            "flow": "ingest-only" if stype == "parquet" else "extract-ingest",
            "fields": fields,
            "tokenization_columns": accepted,
            "vault": "vault-prod",
            "dest_format": "iceberg",
            "dest_table": target,
            "catalog_provider": "rest",
            "catalog_uri": CATALOG,
            "load_mode": "upsert",
            "load_keys": [S.primary_key(table)],
            "policy_schema_check": "fingerprint",
            "policy_on_drift": "fail",
            "dq_rules": [{"check": "row_count_min", "value": 1, "on_fail": "fail"}],
            "accepted_by": "scale-run",
        }
        api("PUT", f"/v1/drafts/{name}", draft)
        rendered = api("GET", f"/v1/drafts/{name}/contract")
        yaml_text = rendered.get("yaml") or ""
        if not yaml_text:
            raise RuntimeError(f"contract render returned nothing: {rendered}")
        CONTRACTS.mkdir(parents=True, exist_ok=True)
        contract_path = CONTRACTS / f"{name}.yaml"
        contract_path.write_text(yaml_text)
        step("contract", str(contract_path))
        step("validation", rendered.get("validation"))
        step("warnings", rendered.get("warnings"))

        # 6. Provision the destination — the one step the platform cannot do.
        step("provision", provision(target, fields))

        # An ingest-only flow adds the source files to the table as they are,
        # so the source has to already be Parquet. csv, jsonl and avro can be
        # read by the authoring API — discovery and classification both work —
        # and then have nowhere to go, because nothing in the platform converts
        # them. Recorded here rather than run into a confusing failure.
        # ingest-only reads a manifest written beside the source files — the
        # handover a landing process would produce. Nothing in the platform
        # writes one for pre-existing files, so it is built here from the
        # contract's own schema, which is what keeps the fingerprints equal.
        if draft["flow"] == "ingest-only":
            step("sidecar_manifest", write_sidecar(conn["path"], name, fields))

        # 7. Execute.
        env = dict(os.environ)
        env["PATH"] = f"{BIN}:{env.get('PATH', '')}"
        # The lab's lake is this box's REST catalog over a local warehouse: on
        # site, so the classified columns the EMR set carries in the clear may
        # land in it. Nothing in an inline REST contract can show that, so the
        # run says it; a lake elsewhere is held to protected.
        env["ARTIO_EGRESS"] = "permitted"
        proc = subprocess.run(
            [str(BIN / "artio-run"), "run", str(contract_path),
             "-state", str(STATE)],
            capture_output=True, text=True, timeout=900, env=env, cwd=str(ROOT))
        step("exit_code", proc.returncode)
        step("stdout", proc.stdout[-1500:])
        step("stderr", proc.stderr[-1500:])
        result["ok"] = proc.returncode == 0

    except Exception as exc:  # noqa: BLE001 - one pipeline must not end the run
        result["ok"] = False
        result["error"] = f"{type(exc).__name__}: {exc}"
        if isinstance(exc, urllib.error.HTTPError):
            try:
                result["error"] += " | " + exc.read()[:400].decode(errors="replace")
            except Exception:  # noqa: BLE001
                pass

    result["seconds"] = round(time.time() - started, 2)
    return result


def main():
    only = os.environ.get("SCALE_ONLY_TYPES")
    types = only.split(",") if only else (S.FILE_TYPES + S.DB_TYPES)
    limit = int(os.environ.get("SCALE_TABLE_LIMIT", "0"))
    tables = list(S.TABLES)
    if limit:
        tables = tables[:limit]

    RESULTS.mkdir(parents=True, exist_ok=True)
    tag = os.environ.get("SCALE_TAG", "full")
    out = RESULTS / f"{tag}.jsonl"
    done = 0
    total = len(types) * len(tables)
    with out.open("a") as fh:
        for stype in types:
            for table in tables:
                r = run_one(stype, table)
                fh.write(json.dumps(r) + "\n")
                fh.flush()
                done += 1
                mark = "ok " if r.get("ok") else "FAIL"
                print(f"[{done:>3}/{total}] {mark} {r['pipeline']:<24} {r['seconds']:>6.1f}s "
                      f"{'' if r.get('ok') else r.get('error') or r['steps'].get('stderr', '')[:160]}",
                      flush=True)
    print(f"written: {out}")


if __name__ == "__main__":
    main()
