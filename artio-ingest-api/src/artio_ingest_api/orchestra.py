"""Handing confirmed pipelines to Artio Orchestra.

A contract on disk is not yet an ingestion: something has to run it, on a
schedule or on request, record each run and stop two from overlapping. That is
Orchestra's job, and until now the step between the two was done by hand — a
context file written per pipeline, a job registered per pipeline, a runner
command typed out. This module does that step, for the pipelines an onboarding
generated, with nothing about the deployment hard-coded:

  ARTIO_ORCHESTRA_URL          Orchestra's API, e.g. http://127.0.0.1:8080
  ARTIO_ORCHESTRA_PROJECT      the project the jobs belong to
  ARTIO_ORCHESTRA_TENANT       the tenant the run context names
  ARTIO_ORCHESTRA_ENVIRONMENT  the environment whose agent runs the jobs
  ARTIO_ORCHESTRA_RUNNER       the command an ingestion job runs, before the
                               pipeline's name: e.g. "/opt/artio/run-job.sh ingest"
  ARTIO_PIPELINES_DIR          where registered contracts, contexts, run state
                               and evidence live

Unset, registration says what is missing rather than guessing.

Every job claims one unit of the project's ingest-lane resource, so the lane's
capacity is how many ingestions run at once. Creating it is a settings change
for Orchestra's administrator (the demo's register.py does it), not something
this operator may do; a missing lane is refused at registration, because a run
whose schedule names one would otherwise wait for it forever.

Every job that names a watermark runs with -incremental. artio-run treats the
first such run, with nothing loaded yet, as the full load, and every later one
as the rows past the watermark the destination records — so one job is the
initial load and the daily delta both, and nobody has to remember to switch it.
"""

from __future__ import annotations

import hashlib
import json
import os
import pathlib
import shlex
import tempfile
import urllib.error
import urllib.request
import uuid

# Orders the run context's classification: the table is as sensitive as its
# most sensitive column.
_RANK = {"pci": 3, "phi": 2, "pii": 1}

# A cron that never fires: a job run on request only, until a schedule is set.
NEVER = "0 0 30 2 *"
LANE = "ingest-lane"


class OrchestraError(Exception):
    pass


def config() -> dict:
    c = {
        "url": os.environ.get("ARTIO_ORCHESTRA_URL", "").rstrip("/"),
        "project": os.environ.get("ARTIO_ORCHESTRA_PROJECT", ""),
        "tenant": os.environ.get("ARTIO_ORCHESTRA_TENANT", ""),
        "environment": os.environ.get("ARTIO_ORCHESTRA_ENVIRONMENT", ""),
        "runner": os.environ.get("ARTIO_ORCHESTRA_RUNNER", ""),
        "pipelines_dir": os.environ.get("ARTIO_PIPELINES_DIR", ""),
    }
    c["missing"] = [f"ARTIO_ORCHESTRA_{k.upper()}" if k != "pipelines_dir" else "ARTIO_PIPELINES_DIR"
                    for k in ("url", "project", "tenant", "environment", "runner", "pipelines_dir")
                    if not c[k]]
    return c


def _call(cfg: dict, method: str, path: str, body=None, operator: str = "artio-ingest"):
    req = urllib.request.Request(
        f"{cfg['url']}/projects/{cfg['project']}{path}", method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"X-Artio-Orchestra-Project-ID": cfg["project"],
                 "X-Artio-Orchestra-Operator-ID": operator,
                 "X-Artio-Orchestra-Operator-Roles": "operator",
                 "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace")[:400]
    except (urllib.error.URLError, OSError) as e:
        raise OrchestraError(f"Artio Orchestra at {cfg['url']} did not answer: {e}") from e


def job_id(name: str) -> str:
    return f"ingest-{name}"


def classification(columns: list[dict]) -> str:
    best = max((_RANK.get(c.get("class", ""), 0) for c in columns), default=0)
    return {3: "pci", 2: "phi", 1: "pii"}.get(best, "internal")


def _toolchain_digest() -> str:
    """What runs the job: on a host agent there is no image, so the digest of
    the artio-run binary the job will execute, which is what the field pins."""
    binary = pathlib.Path(os.environ.get("ARTIO_BIN") or pathlib.Path.home() / ".artio" / "bin") / "artio-run"
    if not binary.is_file():
        return ""
    h = hashlib.sha256()
    with open(binary, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return "sha256:" + h.hexdigest()


def _write(path: pathlib.Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}-")
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.replace(tmp, path)


def dirs(cfg: dict) -> dict[str, pathlib.Path]:
    root = pathlib.Path(cfg["pipelines_dir"]).expanduser()
    return {"contracts": root / "contracts", "contexts": root / "contexts",
            "runs": root / "runs", "evidence": root / "evidence"}


def register(cfg: dict, name: str, yaml_text: str, *, dataset: str, columns: list[dict],
             incremental: bool, confirmed_by: str | None, description: str,
             cron: str | None) -> dict:
    """Write the contract and its run context, and make the pipeline a job.

    Registering again replaces all three: the contract a confirmed edit
    regenerated, and the job that runs it, rather than a second job.
    """
    s, out = _call(cfg, "GET", f"/resources/{LANE}")
    if s != 200:
        raise OrchestraError(
            f"Artio Orchestra's project {cfg['project']} has no {LANE} resource ({s}); "
            f"its administrator creates it, with a capacity of how many ingestions may run at once")
    d = dirs(cfg)
    contract_path = d["contracts"] / f"{name}.yaml"
    _write(contract_path, yaml_text)
    _write(d["contexts"] / f"context-{name}.json", json.dumps({
        "tenant_id": cfg["tenant"], "project_id": cfg["project"],
        "dataset_id": dataset,
        "correlation_id": str(uuid.uuid5(uuid.NAMESPACE_URL, f"artio:ingest:{name}")),
        "environment_id": cfg["environment"],
        "identity_audit_handle": confirmed_by or "unknown",
        "component_version": "artio-run/0.1.0",
        "definition_version": f"{name}/1",
        "retention_class": "standard",
        "classification": classification(columns),
        "container_image_digest": _toolchain_digest(),
    }, indent=1))

    jid = job_id(name)
    command = shlex.split(cfg["runner"]) + [name] + (["-incremental"] if incremental else [])
    env = {"ARTIO_CONTRACTS_DIR": str(d["contracts"]), "ARTIO_CONTEXT_DIR": str(d["contexts"]),
           "ARTIO_RUN_STATE": str(d["runs"]), "ARTIO_EVIDENCE_DIR": str(d["evidence"])}
    if os.environ.get("ARTIO_BIN"):
        env["ARTIO_BIN"] = os.environ["ARTIO_BIN"]
    body = {"job_id": jid, "name": description[:200], "job_type": "batch",
            "launch_spec": {"runtime_type": "SHELL", "target_environment_ref": cfg["environment"],
                            "execution_mode": "LOCAL_POD", "image": "host",
                            "command": command, "env": env, "resources": {"max_concurrent": 1}},
            "dependencies": [], "priority": 0, "retries": 0, "timeout_seconds": 3600,
            "extra_attributes_base64": "", "enabled": True}
    s, out = _call(cfg, "POST", "/jobs", body)
    if s != 201:
        s0, cur = _call(cfg, "GET", f"/jobs/{jid}")
        if s0 != 200 or not isinstance(cur, dict):
            raise OrchestraError(f"{jid}: could not be registered ({s}): {out}")
        s, out = _call(cfg, "PUT", f"/jobs/{jid}?expected_version={cur['version']}", body)
        if s != 200:
            raise OrchestraError(f"{jid}: could not be updated ({s}): {out}")
    sched = {"tenant_id": cfg["tenant"], "child_airflow_ref": "none",
             "environment_name": cfg["environment"], "dependencies": [], "dependency_logic": "ALL",
             "local_trigger_details": {}, "actions": [], "misfire_policy": "SKIP",
             "global_resource": {"resource": LANE, "amount": 1},
             "time_trigger": {"time_zone": "UTC", "cron": cron or NEVER, "run_times": []}}
    s, out = _call(cfg, "POST", f"/jobs/{jid}/schedule", sched)
    if s != 201:
        _, cur = _call(cfg, "GET", f"/jobs/{jid}/schedule")
        v = cur.get("version") if isinstance(cur, dict) else None
        _call(cfg, "DELETE", f"/jobs/{jid}/schedule" + (f"?expected_version={v}" if v else ""))
        s, out = _call(cfg, "POST", f"/jobs/{jid}/schedule", sched)
        if s != 201:
            raise OrchestraError(f"{jid}: schedule refused ({s}): {out}")
    return {"job_id": jid, "contract": str(contract_path), "incremental": incremental,
            "schedule": cron or "on request"}


def run(cfg: dict, name: str, operator: str) -> dict:
    jid = job_id(name)
    s, out = _call(cfg, "POST", f"/jobs/{jid}/runs", operator=operator or "artio-ingest")
    if s != 202:
        raise OrchestraError(f"{jid}: could not be started ({s}): {out}")
    return {"job_id": jid, "requested": True}


def latest_runs(cfg: dict, names: list[str]) -> dict[str, dict]:
    """Each pipeline's latest Orchestra run, and what that run read.

    The rows come from the run's own extract manifest, which is how an
    incremental run shows that it read the changed rows and not the table.
    """
    out: dict[str, dict] = {}
    for n in names:
        # Per job: a project-wide listing is capped, and a busy project's
        # newest runs would push these out of it.
        s, runs = _call(cfg, "GET", f"/jobs/{job_id(n)}/runs?limit=20")
        for r in runs if s == 200 and isinstance(runs, list) else []:
            key = r.get("started_at") or r.get("created_at") or ""
            if n not in out or key > (out[n].get("started_at") or ""):
                out[n] = {"status": r.get("status"), "started_at": key,
                          "finished_at": r.get("ended_at") or r.get("finished_at"),
                          "correlation_id": r.get("correlation_id")}
    runs_dir = dirs(cfg)["runs"]
    for n, r in out.items():
        r["rows"] = _rows_read(runs_dir / n)
    return out


def _rows_read(pipeline_runs: pathlib.Path) -> int | None:
    """Rows the newest finished run of this pipeline extracted."""
    base = pipeline_runs / "runs"
    if not base.is_dir():
        return None
    for run_dir in sorted(base.iterdir(), reverse=True):
        m = run_dir / "extract.manifest.json"
        if not m.is_file():
            continue
        try:
            doc = json.loads(m.read_text())
        except (OSError, ValueError):
            continue
        n = _find(doc, ("rows", "row_count", "records"))
        if n is not None:
            return int(n)
    return None


def _find(o, keys):
    if isinstance(o, dict):
        for k, v in o.items():
            if k in keys and isinstance(v, int):
                return v
        for v in o.values():
            r = _find(v, keys)
            if r is not None:
                return r
    elif isinstance(o, list):
        for v in o:
            r = _find(v, keys)
            if r is not None:
                return r
    return None
