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

Registration needs an Orchestra with PUT /jobs/{job_id}/registration, which
writes a job and its schedule in one transaction, each at the version read.
An older Orchestra is refused with a message saying so; there is no fallback
to writing them one after the other.

Revisions and their retention. Each registration publishes
contracts/<name>/<rev>/ (the contract and its run context, named by their
content) with one rename, and the job names that directory. A revision is
never rewritten and never removed because a registration was refused or its
outcome is unknown. After Orchestra accepts a new revision, older ones are
removed only when Orchestra reports no dispatch of the job still without an
outcome, and the revision the job ran just before (always kept, with the new
one) had been current for PRUNE_GRACE_SECONDS; otherwise a later registration
removes them. See _prune.

Concurrent registrations of one pipeline. Staging, the change in Orchestra,
CURRENT and the removal of old revisions run under one lock per pipeline
(locks/<name>.lock beside contracts/, an exclusive flock), so two API workers
registering the same pipeline take turns: neither can remove a revision the
other has staged and is about to activate, nor write CURRENT after the other's
newer change. Within the lock, CURRENT and what is kept are decided from the
job Orchestra holds when it is read back after the change, not from what this
caller sent: if anything else changed the job meanwhile, CURRENT names what the
job names and nothing is removed.
"""

from __future__ import annotations

import contextlib
import errno
import fcntl
import hashlib
import json
import os
import pathlib
import re
import shlex
import shutil
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
import uuid

from .endpoints import check_artio_endpoint
from .secretref import opener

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
    try:
        check_artio_endpoint("ARTIO_ORCHESTRA_URL", cfg["url"])
    except ValueError as e:
        raise OrchestraError(str(e)) from None
    req = urllib.request.Request(
        f"{cfg['url']}/projects/{cfg['project']}{path}", method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"X-Artio-Orchestra-Project-ID": cfg["project"],
                 "X-Artio-Orchestra-Operator-ID": operator,
                 "X-Artio-Orchestra-Operator-Roles": "operator",
                 "Content-Type": "application/json"})
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- URL is ARTIO_ORCHESTRA_URL from the API's environment (config()), set by the deployer; path is a fixed /projects/{project}/jobs route
        with opener().open(req, timeout=30) as r:  # nosec B310 -- URL is ARTIO_ORCHESTRA_URL from the API's environment (config()), set by the deployer; fixed /projects/{project}/jobs route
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
    return {"contracts": root / "contracts", "runs": root / "runs", "evidence": root / "evidence",
            "locks": root / "locks"}


# How long a registration waits for another registration of the same
# pipeline to finish: longer than one takes (its Orchestra calls time out at
# 30 seconds each).
LOCK_WAIT_SECONDS = 300


@contextlib.contextmanager
def _pipeline_lock(d: dict[str, pathlib.Path], name: str, wait: float | None = None):
    """Hold the pipeline's registration lock: an exclusive flock on
    locks/<name>.lock, taken by every API worker that registers the pipeline,
    released when the block ends or the process dies."""
    wait = LOCK_WAIT_SECONDS if wait is None else wait
    try:
        d["locks"].mkdir(parents=True, exist_ok=True)
        fd = os.open(d["locks"] / f"{name}.lock", os.O_RDWR | os.O_CREAT, 0o600)
    except OSError as e:
        raise OrchestraError(f"{name}: its registration lock could not be opened: {e}; nothing is registered") from e
    try:
        deadline = time.monotonic() + wait
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise OrchestraError(
                        f"{name}: another registration of this pipeline has held its lock for {wait:.0f}s; "
                        f"nothing is registered, try again") from None
                time.sleep(0.05)
        yield
    finally:
        os.close(fd)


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


def _revision_files(name: str, yaml_text: str, context_text: str) -> dict[str, str]:
    return {f"{name}.yaml": yaml_text, f"context-{name}.json": context_text}


def _holds(directory: pathlib.Path, files: dict[str, str]) -> bool:
    """Whether a published revision directory holds exactly this pair."""
    try:
        return (sorted(p.name for p in directory.iterdir()) == sorted(files)
                and all((directory / f).read_text() == text for f, text in files.items()))
    except OSError:
        return False


def _stage(d: dict[str, pathlib.Path], name: str, rev: str, yaml_text: str,
           context_text: str) -> pathlib.Path:
    """Publish one revision, contracts/<name>/<rev>/, holding its contract
    and its run context, where nothing reads it until a job names it.

    Both files are written and synced in a scratch directory that is then
    renamed into place in one step, so a reader finds the whole pair or no
    directory. A revision is named by its content and never rewritten: an
    existing one (a registration of the same content got there first) is
    accepted only after checking that it holds this very pair. Every other
    failure is raised here, before Orchestra is asked to run anything.

    Returns the directory the job's ARTIO_CONTRACTS_DIR and
    ARTIO_CONTEXT_DIR both name.
    """
    files = _revision_files(name, yaml_text, context_text)
    final = d["contracts"] / name / rev
    if final.exists():
        if _holds(final, files):
            return final
        raise OrchestraError(f"{name}: revision {rev} at {final} does not hold this contract and context; "
                             f"it is left as it is and nothing is registered")
    tmp = None
    try:
        final.parent.mkdir(parents=True, exist_ok=True)
        tmp = pathlib.Path(tempfile.mkdtemp(dir=final.parent, prefix=f".{rev}-"))
        for fname, text in files.items():
            with open(tmp / fname, "w") as f:
                f.write(text)
                f.flush()
                os.fsync(f.fileno())
        try:
            os.rename(tmp, final)
            tmp = None
        except OSError as e:
            # Only "it is already there" can be a concurrent registration
            # of the same revision, and only if what is there is this pair.
            if e.errno not in (errno.EEXIST, errno.ENOTEMPTY) or not _holds(final, files):
                raise
        _fsync_dir(final.parent)
    except OSError as e:
        raise OrchestraError(f"{name}: revision {rev} could not be written to {final}: {e}; "
                             f"nothing is registered") from e
    finally:
        if tmp is not None:
            shutil.rmtree(tmp, ignore_errors=True)
    if not _holds(final, files):
        raise OrchestraError(f"{name}: revision {rev} at {final} is incomplete after publishing; nothing is registered")
    return final


def _fsync_dir(path: pathlib.Path) -> None:
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def current_revision(cfg: dict, name: str) -> str | None:
    """The revision the pipeline's job last accepted, if it has one."""
    try:
        return (dirs(cfg)["contracts"] / name / "CURRENT").read_text().strip() or None
    except OSError:
        return None


def _promote(d: dict[str, pathlib.Path], name: str, rev: str) -> None:
    """Orchestra has accepted the job on `rev`: make it the current revision."""
    _write(d["contracts"] / name / "CURRENT", rev + "\n")


# How long a revision must have been current before the ones older than it
# may be removed: far longer than a scheduler pass takes between reading a
# job and recording its dispatch.
PRUNE_GRACE_SECONDS = 15 * 60


def _job_revision(job: dict | None, name: str) -> str | None:
    """The revision a job's launch spec names, if it names one."""
    env = ((job or {}).get("launch_spec") or {}).get("env") or {}
    path = pathlib.PurePath(env.get("ARTIO_CONTRACTS_DIR") or "")
    return path.name if path.parent.name == name else None


def _prune(d: dict[str, pathlib.Path], name: str, *, current: str, before: str | None,
           previous: str | None, previous_since: float | None, inflight: int | None,
           now: float, held: str | None = None) -> list[str]:
    """Remove the revisions no dispatched or running run can still read.

    Called only after Orchestra has accepted the job on `current`, under the
    pipeline's registration lock, with `held` the revision the job named when
    read back after the change. Nothing is removed unless all of these hold:

      - `held` is `current`: Orchestra's own record still names the revision
        this registration made current, so nothing else changed the job;
      - the revision is not `current`, not the one the job named just before
        (`before`, as Orchestra reported it), and not the one CURRENT named
        (`previous`);
      - Orchestra reported no dispatch of the job without a final outcome,
        read after the change committed: anything dispatched on an older
        revision and not finished is counted there;
      - `previous` is the revision the job named before and had been current
        for PRUNE_GRACE_SECONDS: a scheduler pass that read the job before
        that, and had not yet recorded its dispatch, is not still pending.

    Otherwise nothing is removed this time, and a later registration does
    it. A refused or uncertain registration never removes anything.
    Returns the revisions removed.
    """
    if (held != current or inflight != 0 or previous is None or before != previous
            or previous_since is None or now - previous_since < PRUNE_GRACE_SECONDS):
        return []
    keep = {current, previous}
    removed = []
    base = d["contracts"] / name
    if base.is_dir():
        for entry in base.iterdir():
            if not entry.is_dir() or entry.name in keep:
                continue
            if entry.name.startswith("."):
                # A scratch directory a staging left behind: only if no
                # staging could still be using it.
                try:
                    if now - entry.stat().st_mtime < PRUNE_GRACE_SECONDS:
                        continue
                except OSError:
                    continue
            shutil.rmtree(entry, ignore_errors=True)
            if not entry.name.startswith("."):
                removed.append(entry.name)
    return sorted(set(removed))


REGISTRATION = "/jobs/{jid}/registration"


def _registration(cfg: dict, jid: str) -> dict:
    """The job, its schedule and their registration id, as Orchestra holds them.

    Orchestra's job-and-schedule endpoint writes both in one transaction.
    """
    s, out = _call(cfg, "GET", REGISTRATION.format(jid=jid))
    if s != 200 or not isinstance(out, dict):
        raise OrchestraError(f"{jid}: its registration could not be read ({s}): {out}")
    return out


def register(cfg: dict, name: str, yaml_text: str, *, dataset: str, columns: list[dict],
             incremental: bool, confirmed_by: str | None, description: str,
             cron: str | None) -> dict:
    """Publish a contract revision and its run context, and make the pipeline a job on it.

    Each registration is a revision, contracts/<name>/<rev>/ holding the
    contract and the context, named by its content and never rewritten. The
    job and its schedule are then written to Orchestra in one request, which
    compares each at the version read and applies both or neither: until it
    is accepted the job runs what it ran before, with the schedule it had.
    Only then does the revision become current, and revisions that nothing
    can still read are removed (see _prune).

    Each request carries a registration id. If its response is lost, the
    pair is read back: the id there means it was applied; another means it
    was not; no answer means it is not known, which is said, and nothing is
    removed or marked current.
    """
    s, out = _call(cfg, "GET", f"/resources/{LANE}")
    if s != 200:
        raise OrchestraError(
            f"Artio Orchestra's project {cfg['project']} has no {LANE} resource ({s}); "
            f"its administrator creates it, with a capacity of how many ingestions may run at once")
    jid = job_id(name)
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
    with _pipeline_lock(d, name):
        return _register_locked(cfg, d, name, jid, rev, yaml_text, ctx, context_text,
                                incremental=incremental, description=description, cron=cron)


def _register_locked(cfg: dict, d: dict[str, pathlib.Path], name: str, jid: str, rev: str,
                     yaml_text: str, ctx: dict, context_text: str, *, incremental: bool,
                     description: str, cron: str | None) -> dict:
    """register's staging, change, CURRENT and removal, under the pipeline's
    lock: what Orchestra holds is read here, so the versions compared are
    the ones no other registration of this pipeline can change meanwhile."""
    existing = _registration(cfg, jid)
    rev_dir = _stage(d, name, rev, yaml_text, context_text)

    command = shlex.split(cfg["runner"]) + [name] + (["-incremental"] if incremental else [])
    env = {"ARTIO_CONTRACTS_DIR": str(rev_dir), "ARTIO_CONTEXT_DIR": str(rev_dir),
           "ARTIO_RUN_STATE": str(d["runs"]), "ARTIO_EVIDENCE_DIR": str(d["evidence"])}
    if os.environ.get("ARTIO_BIN"):
        env["ARTIO_BIN"] = os.environ["ARTIO_BIN"]
    job = {"job_id": jid, "name": description[:200], "job_type": "batch",
           "launch_spec": {"runtime_type": "SHELL", "target_environment_ref": cfg["environment"],
                           "execution_mode": "LOCAL_POD", "image": "host",
                           "command": command, "env": env, "resources": {"max_concurrent": 1}},
           "dependencies": [], "priority": 0, "retries": 0, "timeout_seconds": 3600,
           "extra_attributes_base64": "", "enabled": True}
    sched = {"tenant_id": cfg["tenant"], "child_airflow_ref": "none",
             "environment_name": cfg["environment"], "dependencies": [], "dependency_logic": "ALL",
             "local_trigger_details": {}, "actions": [], "misfire_policy": "SKIP",
             "global_resource": {"resource": LANE, "amount": 1},
             "time_trigger": {"time_zone": "UTC", "cron": cron or NEVER, "run_times": []}}
    prior_job, prior_schedule = existing.get("job"), existing.get("schedule")
    registration_id = str(uuid.uuid4())
    body = {"registration_id": registration_id, "job": job, "schedule": sched,
            "expected_job_version": (prior_job or {}).get("version"),
            "expected_schedule_version": (prior_schedule or {}).get("version")}
    unchanged = f"nothing changed: the job runs revision {_job_revision(prior_job, name) or '(none)'} as before"
    try:
        s, out = _call(cfg, "PUT", REGISTRATION.format(jid=jid), body)
    except OrchestraError as e:
        s, out = None, str(e)
    if s is not None and 400 <= s < 500:
        raise OrchestraError(f"{jid}: Orchestra refused the job and schedule ({s}): {out}; {unchanged}")
    if s != 200 or not isinstance(out, dict) or out.get("registration_id") != registration_id:
        # No answer, a server error, or an answer that is not this change:
        # what Orchestra holds now says whether it was applied.
        try:
            out = _registration(cfg, jid)
        except OrchestraError as e:
            raise OrchestraError(
                f"{jid}: whether Orchestra applied revision {rev} is not known ({s}: {out}; reading it back: {e}); "
                f"revision {rev} is kept and not made current: register again to settle it") from e
        if out.get("registration_id") != registration_id:
            raise OrchestraError(f"{jid}: Orchestra did not apply revision {rev} ({s}); {unchanged}")

    # Applied. CURRENT and what may be removed follow the job as Orchestra
    # holds it now, read after the change: the authority on what runs.
    try:
        held_view = _registration(cfg, jid)
        held = _job_revision(held_view.get("job"), name)
        inflight = held_view.get("inflight")
    except OrchestraError:
        held, inflight = None, None   # applied, so made current; nothing removed
    previous = current_revision(cfg, name)
    try:
        previous_since = (d["contracts"] / name / "CURRENT").stat().st_mtime
    except OSError:
        previous_since = None
    if held is None or held == rev:
        _promote(d, name, rev)
    elif (d["contracts"] / name / held).is_dir():
        # Something else changed the job after this registration: CURRENT
        # names what the job now runs.
        _promote(d, name, held)
    pruned = _prune(d, name, current=rev, before=_job_revision(prior_job, name), previous=previous,
                    previous_since=previous_since, inflight=inflight, now=time.time(), held=held)
    return {"job_id": jid, "contract": str(rev_dir / f"{name}.yaml"), "revision": rev,
            "definition_version": ctx["definition_version"], "component_version": ctx["component_version"],
            "incremental": incremental, "schedule": cron or "on request", "pruned": pruned}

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

    Each run also carries what artio-run recorded about it beyond the
    Orchestra status: ``delivery`` (data, checkpoint and evidence states, and
    whether the rows must not be resent — a FAILED run whose rows committed
    says so here) and ``dq`` (each verdict with its reason, so a check that
    did not apply or could not compare is not shown as a pass).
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
        native, rows, record = _rows_read(runs_dir / n, ids, run_dirs)
        r["native_run_id"] = native
        r["rows"] = rows
        r["rows_note"] = None if rows is not None else "not available for this run"
        r["delivery"] = record.get("delivery")
        r["dq"] = record.get("dq") or []
    return out


_STARTED = re.compile(r"^artio-run: run ([0-9a-fA-F-]{36}) started", re.M)
_SUCCEEDED = re.compile(r"^artio-run: run succeeded \S+ (.+)$", re.M)


def _run_refs(stdout: str) -> tuple[set[str], set[str]]:
    """The artio-run run ids, and run directories, an Orchestra run's output names."""
    return ({m.lower() for m in _STARTED.findall(stdout)},
            {m.strip() for m in _SUCCEEDED.findall(stdout)})


_DELIVERY_KEYS = ("data", "checkpoint", "evidence", "rows_must_not_be_resent", "guidance")


def _run_record(run_dir: pathlib.Path, manifest: dict) -> dict:
    """What artio-run recorded about a run beyond its row count.

    run-state.json is the live record (it moves on after run.json is sealed,
    for instance when evidence is delivered by ``artio-run evidence retry``);
    run.json's ``delivery`` is the fallback."""
    delivery = None
    try:
        state = json.loads((run_dir / "run-state.json").read_text())
        if isinstance(state, dict):
            delivery = state
    except (OSError, ValueError):
        sealed = manifest.get("delivery")
        delivery = sealed if isinstance(sealed, dict) else None
    dq = manifest.get("dq")
    return {
        "delivery": {k: delivery.get(k) for k in _DELIVERY_KEYS} if delivery else None,
        "dq": [d for d in dq if isinstance(d, dict)] if isinstance(dq, list) else [],
    }


def _rows_read(pipeline_runs: pathlib.Path, ids: set[str],
               run_dirs: set[str]) -> tuple[str | None, int | None, dict]:
    """Rows extracted by the artio-run run the Orchestra run named, if its
    manifest is here, and what the run recorded about itself; (None, None, {})
    when it is not here."""
    base = pipeline_runs / "runs"
    if not (ids or run_dirs) or not base.is_dir():
        return None, None, {}
    for run_dir in sorted(base.iterdir(), reverse=True):
        try:
            manifest = json.loads((run_dir / "run.json").read_text())
            if not isinstance(manifest, dict):
                manifest = {}
        except (OSError, ValueError):
            manifest = {}
        native = manifest.get("native_run_id")
        if not ((native and native.lower() in ids) or str(run_dir) in run_dirs):
            continue
        record = _run_record(run_dir, manifest)
        try:
            doc = json.loads((run_dir / "extract.manifest.json").read_text())
        except (OSError, ValueError):
            return native, None, record
        n = _find(doc, ("rows", "row_count", "records"))
        return native, (int(n) if n is not None else None), record
    return None, None, {}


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
