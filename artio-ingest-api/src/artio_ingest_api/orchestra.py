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
  ARTIO_BIN                    the directory of the artio-run the jobs run
                               (default ~/.artio/bin); registration records
                               its digest and version, and refuses without it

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
import re
import shlex
import shutil
import subprocess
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

# What artio-run's governance.Context accepts (bundle.go): a producer version
# that is a URI path, and a sha256 digest.
_COMPONENT_VERSION = re.compile(r"[A-Za-z0-9][A-Za-z0-9._~+/-]*")
_DIGEST = re.compile(r"sha256:[0-9a-f]{64}")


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


def _runner_binary() -> pathlib.Path:
    return pathlib.Path(os.environ.get("ARTIO_BIN") or pathlib.Path.home() / ".artio" / "bin") / "artio-run"


def runner_identity() -> dict:
    """The build the job will run: the artio-run binary's digest and the
    version it reports for itself.

    On a host agent there is no image, so the binary's digest is what
    container_image_digest pins, and the run context also carries it as
    runner_digest, which artio-run checks against itself before it moves any
    data. A registration that cannot name the build is refused: a context
    without a digest fails the evidence check only after the run, and a
    guessed version would put the wrong producer on the record.
    """
    binary = _runner_binary()
    if not binary.is_file():
        raise OrchestraError(
            f"artio-run is not at {binary}: the job's runner cannot be identified, so it is not registered "
            f"(set ARTIO_BIN to the directory holding the artio-run the job runs)")
    h = hashlib.sha256()
    try:
        with open(binary, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        out = subprocess.run([str(binary), "version"], capture_output=True, text=True, timeout=30, check=True).stdout
    except (OSError, subprocess.SubprocessError) as e:
        raise OrchestraError(f"artio-run at {binary} could not be identified: {e}") from e
    return {"digest": "sha256:" + h.hexdigest(), "component_version": _component_version(out)}


def _component_version(text: str) -> str:
    """`artio-run 1.4.0 (0123456789ab) (modified)` as a URI path the evidence
    accepts: artio-run/1.4.0+0123456789ab.modified."""
    m = re.match(r"\s*artio-run\s+(\S+)(?:\s+\(([0-9A-Za-z]+)\))?(\s+\(modified\))?", text)
    if not m:
        raise OrchestraError(f"artio-run did not report a version: {text.strip()[:200]!r}")
    v = "artio-run/" + m.group(1) + (f"+{m.group(2)}" if m.group(2) else "") + (".modified" if m.group(3) else "")
    if not _COMPONENT_VERSION.fullmatch(v):
        raise OrchestraError(f"artio-run reported a version the evidence cannot carry: {text.strip()[:200]!r}")
    return v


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


def _context_problems(ctx: dict) -> list[str]:
    """What artio-run's own check (governance.Context.Validate) would refuse,
    found before the job can point at it."""
    problems = [k for k in ("tenant_id", "project_id", "dataset_id", "correlation_id", "environment_id",
                            "identity_audit_handle", "component_version", "definition_version",
                            "container_image_digest") if not str(ctx.get(k) or "").strip()]
    problems = [f"{k} is empty" for k in problems]
    if not _COMPONENT_VERSION.fullmatch(ctx.get("component_version") or ""):
        problems.append("component_version is not a URI path")
    for k in ("container_image_digest", "runner_digest"):
        if not _DIGEST.fullmatch(ctx.get(k) or ""):
            problems.append(f"{k} is not sha256:<64 hex>")
    return problems


def _stage(d: dict[str, pathlib.Path], name: str, rev: str, yaml_text: str, context_text: str) -> tuple[pathlib.Path, pathlib.Path, bool]:
    """Write one revision's contract and context where nothing reads them yet.

    A revision is named by its content and never rewritten: each pair is put
    together in a scratch directory and renamed into place whole, so a run
    that names a revision finds both files of it or neither, and one that
    names an earlier revision keeps reading what it was registered with.
    Returns the two directories and whether this call created them.
    """
    created = False
    for kind, fname, text in (("contracts", f"{name}.yaml", yaml_text),
                              ("contexts", f"context-{name}.json", context_text)):
        final = d[kind] / name / rev
        if (final / fname).is_file():
            continue
        final.parent.mkdir(parents=True, exist_ok=True)
        tmp = pathlib.Path(tempfile.mkdtemp(dir=final.parent, prefix=f".{rev}-"))
        (tmp / fname).write_text(text)
        try:
            os.rename(tmp, final)
            created = True
        except OSError:
            # Another registration of the same content got there first: the
            # same bytes, by construction of the name.
            (tmp / fname).unlink(missing_ok=True)
            tmp.rmdir()
    return d["contracts"] / name / rev, d["contexts"] / name / rev, created


def _unstage(d: dict[str, pathlib.Path], name: str, rev: str) -> None:
    for kind in ("contracts", "contexts"):
        shutil.rmtree(d[kind] / name / rev, ignore_errors=True)


def current_revision(cfg: dict, name: str) -> str | None:
    """The revision the pipeline's job last accepted, if it has one."""
    try:
        return (dirs(cfg)["contracts"] / name / "CURRENT").read_text().strip() or None
    except OSError:
        return None


def _promote(d: dict[str, pathlib.Path], name: str, rev: str, yaml_text: str, context_text: str) -> None:
    """Orchestra has accepted the job on `rev`: make it the current revision.

    The flat <name>.yaml and context-<name>.json are kept as the current
    pair's copies, which is what a job registered before revisions reads.
    """
    _write(d["contracts"] / name / "CURRENT", rev + "\n")
    _write(d["contracts"] / f"{name}.yaml", yaml_text)
    _write(d["contexts"] / f"context-{name}.json", context_text)


def _input(view: dict, fields: tuple[str, ...]) -> dict:
    return {k: v for k, v in view.items() if k not in fields}


def register(cfg: dict, name: str, yaml_text: str, *, dataset: str, columns: list[dict],
             incremental: bool, confirmed_by: str | None, description: str,
             cron: str | None) -> dict:
    """Stage a contract revision and its run context, and make the pipeline a job on it.

    Each registration is a revision, contracts/<name>/<rev>/ and
    contexts/<name>/<rev>/, named by its content and never rewritten. The job
    is pointed at the revision in the same update Orchestra accepts or
    refuses, so until it accepts, the job runs what it ran before; only then
    does the revision become current. Registering again updates the one job
    rather than adding a second, and a schedule is created when there is none
    and otherwise updated at the version read, never deleted to make room.
    A schedule Orchestra refuses puts the job back on the revision it had.
    """
    s, out = _call(cfg, "GET", f"/resources/{LANE}")
    if s != 200:
        raise OrchestraError(
            f"Artio Orchestra's project {cfg['project']} has no {LANE} resource ({s}); "
            f"its administrator creates it, with a capacity of how many ingestions may run at once")
    runner = runner_identity()
    d = dirs(cfg)
    ctx = {
        "tenant_id": cfg["tenant"], "project_id": cfg["project"],
        "dataset_id": dataset,
        "correlation_id": str(uuid.uuid5(uuid.NAMESPACE_URL, f"artio:ingest:{name}")),
        "environment_id": cfg["environment"],
        "identity_audit_handle": confirmed_by or "unknown",
        "component_version": runner["component_version"],
        "retention_class": "standard",
        "classification": classification(columns),
        "container_image_digest": runner["digest"],
        "runner_digest": runner["digest"],
    }
    rev = hashlib.sha256((yaml_text + "\0" + json.dumps(ctx, sort_keys=True)).encode()).hexdigest()[:16]
    ctx["definition_version"] = f"{name}/{rev}"
    problems = _context_problems(ctx)
    if problems:
        raise OrchestraError(f"{name}: the run context would be refused by artio-run: {'; '.join(problems)}")
    context_text = json.dumps(ctx, indent=1)
    contracts_dir, contexts_dir, staged = _stage(d, name, rev, yaml_text, context_text)

    jid = job_id(name)
    command = shlex.split(cfg["runner"]) + [name] + (["-incremental"] if incremental else [])
    env = {"ARTIO_CONTRACTS_DIR": str(contracts_dir), "ARTIO_CONTEXT_DIR": str(contexts_dir),
           "ARTIO_RUN_STATE": str(d["runs"]), "ARTIO_EVIDENCE_DIR": str(d["evidence"])}
    if os.environ.get("ARTIO_BIN"):
        env["ARTIO_BIN"] = os.environ["ARTIO_BIN"]
    body = {"job_id": jid, "name": description[:200], "job_type": "batch",
            "launch_spec": {"runtime_type": "SHELL", "target_environment_ref": cfg["environment"],
                            "execution_mode": "LOCAL_POD", "image": "host",
                            "command": command, "env": env, "resources": {"max_concurrent": 1}},
            "dependencies": [], "priority": 0, "retries": 0, "timeout_seconds": 3600,
            "extra_attributes_base64": "", "enabled": True}

    def refused(msg: str):
        if staged and current_revision(cfg, name) != rev:
            _unstage(d, name, rev)
        return OrchestraError(msg)

    s, prev_job = _call(cfg, "GET", f"/jobs/{jid}")
    if s == 404:
        prev_job = None
        s, out = _call(cfg, "POST", "/jobs", body)
        if s != 201:
            raise refused(f"{jid}: could not be registered ({s}): {out}")
    elif s == 200 and isinstance(prev_job, dict):
        s, out = _call(cfg, "PUT", f"/jobs/{jid}?expected_version={prev_job['version']}", body)
        if s != 200:
            raise refused(f"{jid}: could not be updated ({s}): {out}")
    else:
        raise refused(f"{jid}: could not be read ({s}): {prev_job}")
    new_job_version = out.get("version") if isinstance(out, dict) else None

    sched = {"tenant_id": cfg["tenant"], "child_airflow_ref": "none",
             "environment_name": cfg["environment"], "dependencies": [], "dependency_logic": "ALL",
             "local_trigger_details": {}, "actions": [], "misfire_policy": "SKIP",
             "global_resource": {"resource": LANE, "amount": 1},
             "time_trigger": {"time_zone": "UTC", "cron": cron or NEVER, "run_times": []}}
    s, cur = _call(cfg, "GET", f"/jobs/{jid}/schedule")
    if s == 404:
        s, out = _call(cfg, "POST", f"/jobs/{jid}/schedule", sched)
        ok = s == 201
    elif s == 200 and isinstance(cur, dict) and cur.get("version"):
        s, out = _call(cfg, "PUT", f"/jobs/{jid}/schedule?expected_version={cur['version']}", sched)
        ok = s == 200
    else:
        ok, out = False, cur
    if not ok:
        msg = f"{jid}: schedule refused ({s}): {out}"
        if prev_job is None:
            # A new job with no schedule cannot be dispatched or run on
            # request; registering again picks it up.
            raise refused(msg + "; the job is registered but has no schedule, so it does not run")
        rs, rout = (None, None)
        if new_job_version is not None:
            rs, rout = _call(cfg, "PUT", f"/jobs/{jid}?expected_version={new_job_version}",
                             _input(prev_job, ("project_id", "version")))
        if rs == 200:
            raise refused(msg + "; the job is back on the revision it had, and its schedule is unchanged")
        # The job may still name this revision: keep its files.
        raise OrchestraError(msg + f"; putting the job back on its previous revision failed too ({rs}): {rout}")
    _promote(d, name, rev, yaml_text, context_text)
    return {"job_id": jid, "contract": str(contracts_dir / f"{name}.yaml"), "revision": rev,
            "definition_version": ctx["definition_version"], "component_version": ctx["component_version"],
            "incremental": incremental, "schedule": cron or "on request"}


def run(cfg: dict, name: str, operator: str) -> dict:
    jid = job_id(name)
    s, out = _call(cfg, "POST", f"/jobs/{jid}/runs", operator=operator or "artio-ingest")
    if s != 202:
        raise OrchestraError(f"{jid}: could not be started ({s}): {out}")
    return {"job_id": jid, "requested": True}


def latest_runs(cfg: dict, names: list[str]) -> dict[str, dict]:
    """Each pipeline's latest Orchestra run, and what that run read.

    The rows come from that run's own extract manifest, which is how an
    incremental run shows that it read the changed rows and not the table.
    The two are joined on artio-run's run id: artio-run prints it when it
    starts, Orchestra keeps the job's output with the run, and the run
    directory's run.json records it. A run with no such evidence here (still
    pending, failed before extracting, run elsewhere) has rows None and says
    so, rather than borrowing an earlier run's count.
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
                          "correlation_id": r.get("correlation_id"),
                          "_stdout": (r.get("outputs") or {}).get("stdout") or ""}
    runs_dir = dirs(cfg)["runs"]
    for n, r in out.items():
        ids, run_dirs = _run_refs(r.pop("_stdout"))
        native, rows = _rows_read(runs_dir / n, ids, run_dirs)
        r["native_run_id"] = native
        r["rows"] = rows
        r["rows_note"] = None if rows is not None else "not available for this run"
    return out


_STARTED = re.compile(r"^artio-run: run ([0-9a-fA-F-]{36}) started", re.M)
_SUCCEEDED = re.compile(r"^artio-run: run succeeded \S+ (.+)$", re.M)


def _run_refs(stdout: str) -> tuple[set[str], set[str]]:
    """The artio-run run ids, and run directories, an Orchestra run's output names."""
    return ({m.lower() for m in _STARTED.findall(stdout)},
            {m.strip() for m in _SUCCEEDED.findall(stdout)})


def _rows_read(pipeline_runs: pathlib.Path, ids: set[str], run_dirs: set[str]) -> tuple[str | None, int | None]:
    """Rows extracted by the artio-run run the Orchestra run named, if its
    manifest is here; (None, None) when it is not."""
    base = pipeline_runs / "runs"
    if not (ids or run_dirs) or not base.is_dir():
        return None, None
    for run_dir in sorted(base.iterdir(), reverse=True):
        try:
            native = json.loads((run_dir / "run.json").read_text()).get("native_run_id")
        except (OSError, ValueError, AttributeError):
            native = None
        if not ((native and native.lower() in ids) or str(run_dir) in run_dirs):
            continue
        try:
            doc = json.loads((run_dir / "extract.manifest.json").read_text())
        except (OSError, ValueError):
            return native, None
        n = _find(doc, ("rows", "row_count", "records"))
        return native, (int(n) if n is not None else None)
    return None, None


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
