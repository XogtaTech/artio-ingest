"""Registration with Artio Orchestra, against a fake master.

The fake keeps a job and its schedule with versions the way the master does,
and writes them through PUT /jobs/{job_id}/registration as the master does:
each compared at the version given (absent: must not exist), both or neither.
A run is "dispatched" by reading the job and the schedule as the scheduler
would. What is checked is what a refused, lost or half-seen change leaves
behind: the old pair, the old revision, and which revision files remain.
"""

import errno
import json
import os
import pathlib
import stat
import threading
import time

import pytest

from artio_ingest_api import orchestra

YAML_A = "name: onb-a\nversion: 1\n"
YAML_B = "name: onb-a\nversion: 2\n"
YAML_C = "name: onb-a\nversion: 3\n"
JID = "ingest-onb-a"


class FakeMaster:
    def __init__(self):
        self.job: dict | None = None
        self.schedule: dict | None = None
        self.registration_id: str | None = None
        self.inflight = 0
        self.runs: dict[str, list] = {}
        self.calls: list[tuple[str, str]] = []
        self.refuse_cron: set[str] = set()
        self.during_put = None        # runs while the master handles the PUT
        self.after_put = None         # runs once a PUT is applied, before it answers
        self.lose_response = False    # apply the PUT, then drop the answer
        self.drop_request = False     # drop the PUT before it is applied
        self.reads_fail = False       # reads fail
        self.fail_readback = False    # reads start failing once a PUT is applied
        self.dispatches: list[tuple[str, str]] = []

    def dispatch(self):
        """What a scheduler pass reads: the job's contract dir and the cron."""
        self.dispatches.append((self.job["launch_spec"]["env"]["ARTIO_CONTRACTS_DIR"],
                                self.schedule["time_trigger"]["cron"]))

    def view(self):
        return {"job": dict(self.job) if self.job else None,
                "schedule": dict(self.schedule) if self.schedule else None,
                "registration_id": self.registration_id, "inflight": self.inflight}

    def __call__(self, cfg, method, path, body=None, operator="artio-ingest"):
        self.calls.append((method, path))
        route, _, _ = path.partition("?")
        parts = route.strip("/").split("/")
        if parts == ["resources", orchestra.LANE]:
            return 200, {"resource": orchestra.LANE}
        if parts == ["jobs", JID, "registration"]:
            if method == "GET":
                if self.reads_fail:
                    raise orchestra.OrchestraError("Artio Orchestra did not answer: timed out")
                return 200, self.view()
            if self.drop_request:
                raise orchestra.OrchestraError("Artio Orchestra did not answer: connection reset")
            if self.during_put:
                self.during_put()
            if body["expected_job_version"] != (self.job or {}).get("version"):
                return 409, "job version conflict"
            if body["expected_schedule_version"] != (self.schedule or {}).get("version"):
                return 409, "schedule version conflict"
            if body["schedule"]["time_trigger"]["cron"] in self.refuse_cron:
                return 409, "invalid cron"
            self.job = {**body["job"], "project_id": "p", "version": (self.job or {}).get("version", 0) + 1}
            self.schedule = {**body["schedule"], "project_id": "p", "job_id": JID,
                             "version": (self.schedule or {}).get("version", 0) + 1}
            self.registration_id = body["registration_id"]
            if self.fail_readback:
                self.reads_fail = True
            if self.after_put:
                hook, self.after_put = self.after_put, None
                hook()
            if self.lose_response:
                raise orchestra.OrchestraError("Artio Orchestra did not answer: connection reset")
            return 200, self.view()
        if len(parts) == 3 and parts[0] == "jobs" and parts[2] == "runs":
            return 200, self.runs.get(parts[1], [])
        raise AssertionError(f"unexpected call {method} {path}")


@pytest.fixture()
def bin_dir(tmp_path, monkeypatch):
    d = tmp_path / "bin"
    d.mkdir()
    runner = d / "artio-run"
    runner.write_text("#!/bin/sh\necho 'artio-run 1.4.0 (0123456789ab)'\n")
    runner.chmod(runner.stat().st_mode | stat.S_IXUSR)
    monkeypatch.setenv("ARTIO_BIN", str(d))
    return d


@pytest.fixture()
def master(monkeypatch):
    m = FakeMaster()
    monkeypatch.setattr(orchestra, "_call", m)
    return m


@pytest.fixture()
def cfg(tmp_path):
    return {"url": "http://orchestra.invalid", "project": "p", "tenant": "t", "environment": "e",
            "runner": "/opt/artio/run-job.sh ingest", "pipelines_dir": str(tmp_path / "pipelines"),
            "missing": []}


def register(cfg, yaml_text=YAML_A, cron="0 2 * * *"):
    return orchestra.register(cfg, "onb-a", yaml_text, dataset="raw.a", columns=[],
                              incremental=True, confirmed_by="tester", description="Ingest a",
                              cron=cron)


def job_env(master):
    return master.job["launch_spec"]["env"]


def revisions(cfg):
    base = orchestra.dirs(cfg)["contracts"] / "onb-a"
    return sorted(p.name for p in base.iterdir() if p.is_dir()) if base.is_dir() else []


def age_current(cfg, seconds=orchestra.PRUNE_GRACE_SECONDS + 60):
    current = orchestra.dirs(cfg)["contracts"] / "onb-a" / "CURRENT"
    t = time.time() - seconds
    os.utime(current, (t, t))


def test_registration_pins_a_revision_and_the_runner(cfg, master, bin_dir):
    r = register(cfg)
    env = job_env(master)
    # One directory holds the revision's contract and its context.
    assert env["ARTIO_CONTRACTS_DIR"] == env["ARTIO_CONTEXT_DIR"]
    rev_dir = pathlib.Path(env["ARTIO_CONTRACTS_DIR"])
    assert rev_dir.name == r["revision"]
    assert sorted(p.name for p in rev_dir.iterdir()) == ["context-onb-a.json", "onb-a.yaml"]
    assert (rev_dir / "onb-a.yaml").read_text() == YAML_A
    context = json.loads((rev_dir / "context-onb-a.json").read_text())
    assert context["definition_version"] == f"onb-a/{r['revision']}"
    assert context["component_version"] == "artio-run/1.4.0+0123456789ab"
    assert context["container_image_digest"].startswith("sha256:")
    assert context["runner_digest"] == context["container_image_digest"]
    assert orchestra.current_revision(cfg, "onb-a") == r["revision"]
    assert master.schedule["time_trigger"]["cron"] == "0 2 * * *"
    # Job and schedule went in one request; nothing wrote them separately.
    assert [m for m, p in master.calls if m in ("POST", "PUT")] == ["PUT"]

    r2 = register(cfg, YAML_B)
    assert r2["revision"] != r["revision"]
    assert (master.job["version"], master.schedule["version"]) == (2, 2)
    # The earlier revision is still there, unchanged, for anything naming it.
    assert (orchestra.dirs(cfg)["contracts"] / "onb-a" / r["revision"] / "onb-a.yaml").read_text() == YAML_A


def test_a_refused_schedule_leaves_the_old_pair_and_revision(cfg, master, bin_dir):
    first = register(cfg)
    before = master.view()
    master.refuse_cron.add("not a cron")
    with pytest.raises(orchestra.OrchestraError, match=f"nothing changed: the job runs revision {first['revision']}"):
        register(cfg, YAML_B, cron="not a cron")
    assert master.view() == before
    assert orchestra.current_revision(cfg, "onb-a") == first["revision"]
    assert (orchestra.dirs(cfg)["contracts"] / "onb-a" / first["revision"] / "onb-a.yaml").read_text() == YAML_A
    # Refused, not deleted: the files of a revision are never removed on a refusal.
    assert len(revisions(cfg)) == 2


def test_a_dispatch_during_a_refused_registration_runs_the_old_job_on_the_old_schedule(cfg, master, bin_dir):
    first = register(cfg)
    old_dir = job_env(master)["ARTIO_CONTRACTS_DIR"]
    master.refuse_cron.add("not a cron")
    master.during_put = master.dispatch
    with pytest.raises(orchestra.OrchestraError):
        register(cfg, YAML_B, cron="not a cron")
    master.dispatch()   # and after it
    assert master.dispatches == [(old_dir, "0 2 * * *")] * 2
    assert pathlib.Path(old_dir, "onb-a.yaml").read_text() == YAML_A
    assert orchestra.current_revision(cfg, "onb-a") == first["revision"]


def test_a_stale_version_is_a_conflict_and_the_other_change_stands(cfg, master, bin_dir):
    first = register(cfg)

    def another_operator():
        master.schedule = {**master.schedule, "time_trigger": {**master.schedule["time_trigger"], "cron": "0 5 * * *"},
                           "version": master.schedule["version"] + 1}

    master.during_put = another_operator
    with pytest.raises(orchestra.OrchestraError, match="409"):
        register(cfg, YAML_B, cron="0 3 * * *")
    assert master.schedule["time_trigger"]["cron"] == "0 5 * * *"
    assert orchestra.current_revision(cfg, "onb-a") == first["revision"]


def test_a_lost_response_after_the_master_applied_it_is_reconciled(cfg, master, bin_dir):
    register(cfg)
    master.lose_response = True
    r = register(cfg, YAML_B)
    master.lose_response = False
    assert orchestra.current_revision(cfg, "onb-a") == r["revision"]
    assert pathlib.Path(job_env(master)["ARTIO_CONTRACTS_DIR"]).name == r["revision"]
    assert (orchestra.dirs(cfg)["contracts"] / "onb-a" / r["revision"] / "onb-a.yaml").read_text() == YAML_B


def test_a_lost_request_the_master_never_applied_changes_nothing(cfg, master, bin_dir):
    first = register(cfg)
    before = master.view()
    master.drop_request = True
    with pytest.raises(orchestra.OrchestraError, match="did not apply"):
        register(cfg, YAML_B)
    assert master.view() == before
    assert orchestra.current_revision(cfg, "onb-a") == first["revision"]


def test_an_outcome_that_cannot_be_read_back_is_unknown_and_keeps_everything(cfg, master, bin_dir):
    first = register(cfg)
    master.lose_response = True
    master.fail_readback = True
    with pytest.raises(orchestra.OrchestraError, match="is not known"):
        register(cfg, YAML_B)
    # Applied, as it happens; the next registration settles it.
    master.lose_response = master.reads_fail = master.fail_readback = False
    assert orchestra.current_revision(cfg, "onb-a") == first["revision"]
    assert len(revisions(cfg)) == 2
    new = pathlib.Path(job_env(master)["ARTIO_CONTRACTS_DIR"])
    assert (new / "onb-a.yaml").read_text() == YAML_B


def test_a_storage_error_while_publishing_stops_before_orchestra(cfg, master, bin_dir, monkeypatch):
    def no_space(src, dst):
        raise OSError(errno.ENOSPC, "No space left on device")

    monkeypatch.setattr(orchestra.os, "rename", no_space)
    with pytest.raises(orchestra.OrchestraError, match="could not be written.*No space left"):
        register(cfg)
    assert not any(m in ("POST", "PUT") for m, _ in master.calls)
    assert master.job is None
    # Neither the revision nor its scratch directory is left behind.
    base = orchestra.dirs(cfg)["contracts"] / "onb-a"
    assert list(base.iterdir()) == []


def test_a_write_error_while_publishing_stops_before_orchestra(cfg, master, bin_dir, monkeypatch):
    def denied(*a, **k):
        raise PermissionError(errno.EACCES, "Permission denied")

    monkeypatch.setattr(orchestra.tempfile, "mkdtemp", denied)
    with pytest.raises(orchestra.OrchestraError, match="Permission denied"):
        register(cfg)
    assert not any(m in ("POST", "PUT") for m, _ in master.calls)


def test_a_collision_with_a_different_pair_is_refused(cfg, master, bin_dir, monkeypatch):
    """A rename that finds the revision already there is accepted only when
    what is there is this pair."""
    real = os.rename

    def someone_else_got_there(src, dst):
        os.makedirs(dst)
        pathlib.Path(dst, "onb-a.yaml").write_text("tampered\n")
        real(src, dst)

    monkeypatch.setattr(orchestra.os, "rename", someone_else_got_there)
    with pytest.raises(orchestra.OrchestraError, match="could not be written"):
        register(cfg)
    assert master.job is None


def test_two_registrations_of_the_same_revision_share_it(cfg, master, bin_dir, monkeypatch):
    first = register(cfg)
    # The same content again: the published revision is checked and reused.
    again = register(cfg)
    assert again["revision"] == first["revision"]
    assert revisions(cfg) == [first["revision"]]

    # And racing: the other registration publishes between our check and our rename.
    real = os.rename
    d = orchestra.dirs(cfg)

    def raced(src, dst):
        tmp2 = pathlib.Path(str(src) + "-other")
        tmp2.mkdir()
        for f in pathlib.Path(src).iterdir():
            (tmp2 / f.name).write_text(f.read_text())
        real(tmp2, dst)
        real(src, dst)   # ours now finds it there

    monkeypatch.setattr(orchestra.os, "rename", raced)
    r = register(cfg, YAML_B)
    monkeypatch.setattr(orchestra.os, "rename", real)
    rev_dir = d["contracts"] / "onb-a" / r["revision"]
    assert sorted(p.name for p in rev_dir.iterdir()) == ["context-onb-a.json", "onb-a.yaml"]
    assert (rev_dir / "onb-a.yaml").read_text() == YAML_B
    assert not [p for p in (d["contracts"] / "onb-a").iterdir() if p.name.startswith(".")]


def test_old_revisions_are_pruned_only_when_nothing_can_still_read_them(cfg, master, bin_dir):
    a = register(cfg)["revision"]
    b = register(cfg, YAML_B)["revision"]
    # B became current moments ago: a scheduler pass that read A may not
    # have recorded its dispatch yet, so A stays.
    c = register(cfg, YAML_C)
    assert c["pruned"] == [] and a in revisions(cfg)

    # B had been current long enough, but a dispatch is still without an outcome.
    age_current(cfg)
    master.inflight = 1
    a2 = register(cfg)   # back to A's content: A is current again
    assert a2["revision"] == a and a2["pruned"] == []
    assert sorted(revisions(cfg)) == sorted({a, b, c["revision"]})

    # Nothing in flight and the previous revision old enough: everything but
    # the new current one and the one just before it goes.
    age_current(cfg)
    master.inflight = 0
    r = register(cfg, YAML_B)
    assert r["revision"] == b
    assert r["pruned"] == [c["revision"]]
    assert sorted(revisions(cfg)) == sorted({a, b})


def test_a_refusal_never_prunes(cfg, master, bin_dir):
    register(cfg)
    register(cfg, YAML_B)
    age_current(cfg)
    master.refuse_cron.add("not a cron")
    with pytest.raises(orchestra.OrchestraError):
        register(cfg, YAML_C, cron="not a cron")
    assert len(revisions(cfg)) == 3


def test_two_concurrent_publishers_leave_current_and_the_job_on_an_existing_pair(cfg, master, bin_dir):
    """Publisher A's change is applied; before A has made it current, B
    registers another revision. Afterwards the job names a pair that exists
    and CURRENT agrees, whatever the order the two finished in."""
    stable = register(cfg)["revision"]          # a previously stable revision
    age_current(cfg)
    done = {}

    def publisher_b():
        done["b"] = register(cfg, YAML_C)

    b = threading.Thread(target=publisher_b)

    def b_starts_while_a_is_between_put_and_current():
        b.start()
        # Without the pipeline lock B would run to the end here, then A
        # would write a stale CURRENT, or remove B's revision.
        b.join(timeout=1.0)
        done["b_waited"] = b.is_alive()

    master.after_put = b_starts_while_a_is_between_put_and_current
    a = register(cfg, YAML_B)
    b.join(timeout=30)
    assert not b.is_alive()
    assert done["b_waited"], "B was not held while A finished its registration"

    job_dir = pathlib.Path(job_env(master)["ARTIO_CONTRACTS_DIR"])
    assert job_dir.name == done["b"]["revision"]
    assert sorted(p.name for p in job_dir.iterdir()) == ["context-onb-a.json", "onb-a.yaml"]
    assert (job_dir / "onb-a.yaml").read_text() == YAML_C
    assert orchestra.current_revision(cfg, "onb-a") == job_dir.name
    # A's revision is the one the job ran just before B's, and the stable
    # one the one before that: both kept.
    assert sorted(revisions(cfg)) == sorted({stable, a["revision"], done["b"]["revision"]})


def test_current_follows_the_job_orchestra_holds_not_the_one_sent(cfg, master, bin_dir):
    """Something outside this API's lock (another host, a script) changes the
    job between our change and its read-back: CURRENT names what the job
    runs, and nothing is removed."""
    first = register(cfg)["revision"]
    second = register(cfg, YAML_B)["revision"]
    age_current(cfg)
    other_dir = job_env(master)["ARTIO_CONTRACTS_DIR"]

    def after():
        # After our PUT: another writer puts the job back on `second`.
        master.job = {**master.job, "launch_spec": {**master.job["launch_spec"],
                      "env": {**master.job["launch_spec"]["env"], "ARTIO_CONTRACTS_DIR": other_dir}},
                      "version": master.job["version"] + 1}

    master.after_put = after
    r = register(cfg, YAML_C)
    assert r["pruned"] == []
    assert orchestra.current_revision(cfg, "onb-a") == second
    assert sorted(revisions(cfg)) == sorted({first, second, r["revision"]})


def test_a_registration_waits_for_the_pipeline_lock_and_gives_up(cfg, master, bin_dir, monkeypatch):
    d = orchestra.dirs(cfg)
    with orchestra._pipeline_lock(d, "onb-a"):
        monkeypatch.setattr(orchestra, "LOCK_WAIT_SECONDS", 0.2)
        with pytest.raises(orchestra.OrchestraError, match="another registration of this pipeline"):
            register(cfg)
    assert master.job is None
    monkeypatch.setattr(orchestra, "LOCK_WAIT_SECONDS", 300)
    register(cfg)
    assert master.job is not None


def test_missing_runner_refuses_registration(cfg, master, tmp_path, monkeypatch):
    monkeypatch.setenv("ARTIO_BIN", str(tmp_path / "nowhere"))
    with pytest.raises(orchestra.OrchestraError, match="artio-run is not at"):
        register(cfg)
    assert master.job is None
    assert not (pathlib.Path(cfg["pipelines_dir"]) / "contracts").exists()


def test_a_runner_that_cannot_say_its_version_refuses_registration(cfg, master, bin_dir):
    (bin_dir / "artio-run").write_text("#!/bin/sh\nexit 3\n")
    with pytest.raises(orchestra.OrchestraError, match="could not be identified"):
        register(cfg)
    assert master.job is None


def _run_dir(cfg, name, ts, native, rows):
    d = orchestra.dirs(cfg)["runs"] / name / "runs" / ts
    d.mkdir(parents=True)
    (d / "run.json").write_text(json.dumps({"native_run_id": native}))
    (d / "extract.manifest.json").write_text(json.dumps({"rows": rows}))
    return d


RUN_A = "0190a0a0-0000-7000-8000-00000000000a"
RUN_B = "0190a0a0-0000-7000-8000-00000000000b"


def test_a_run_without_its_manifest_shows_no_rows_from_another_run(cfg, master):
    a_dir = _run_dir(cfg, "onb-a", "20261218T010000Z", RUN_A, 1234)
    master.runs["ingest-onb-a"] = [
        {"status": "SUCCESS", "started_at": "2026-12-18T01:00:00Z", "correlation_id": "c-a",
         "outputs": {"stdout": f"artio-run: run {RUN_A} started — {a_dir}\n"
                               f"artio-run: run succeeded — {a_dir}\n"}},
        {"status": "FAILED", "started_at": "2026-12-18T02:00:00Z", "correlation_id": "c-b",
         "outputs": {"stdout": "run-job.sh: could not reach the source\n"}},
    ]
    r = orchestra.latest_runs(cfg, ["onb-a"])["onb-a"]
    assert r["correlation_id"] == "c-b"
    assert r["rows"] is None
    assert r["rows_note"] == "not available for this run"

    # Run B starts and extracts: its own count, not A's.
    _run_dir(cfg, "onb-a", "20261218T020000Z", RUN_B, 17)
    master.runs["ingest-onb-a"][1]["outputs"]["stdout"] = f"artio-run: run {RUN_B} started — x\n"
    r = orchestra.latest_runs(cfg, ["onb-a"])["onb-a"]
    assert (r["rows"], r["native_run_id"]) == (17, RUN_B)


def test_a_pending_run_shows_no_rows(cfg, master):
    _run_dir(cfg, "onb-a", "20261218T010000Z", RUN_A, 1234)
    master.runs["ingest-onb-a"] = [{"status": "PENDING", "started_at": None, "created_at": "2026-12-18T03:00:00Z",
                                    "correlation_id": "c-c", "outputs": {}}]
    r = orchestra.latest_runs(cfg, ["onb-a"])["onb-a"]
    assert r["rows"] is None


def test_a_run_from_an_older_runner_matches_on_its_run_directory(cfg, master):
    a_dir = _run_dir(cfg, "onb-a", "20261218T010000Z", RUN_A, 1234)
    master.runs["ingest-onb-a"] = [
        {"status": "SUCCESS", "started_at": "2026-12-18T01:00:00Z", "correlation_id": "c-a",
         "outputs": {"stdout": f"artio-run: run succeeded — {a_dir}\n"}}]
    assert orchestra.latest_runs(cfg, ["onb-a"])["onb-a"]["rows"] == 1234


def test_a_failed_run_whose_rows_committed_says_not_to_resend_them(cfg, master):
    # artio-run exits 3 when the rows committed and the evidence did not, so
    # Orchestra records FAILED; what artio-run recorded is shown beside it.
    a_dir = _run_dir(cfg, "onb-a", "20261218T010000Z", RUN_A, 1234)
    manifest = {"native_run_id": RUN_A, "outcome": "succeeded",
                "delivery": {"data": "committed", "checkpoint": "published", "evidence": "pending",
                             "rows_must_not_be_resent": True},
                "dq": [{"check": "row_count_delta_pct_max", "verdict": "indeterminate",
                        "reason": "zero_baseline", "on_fail": "warn"}]}
    (a_dir / "run.json").write_text(json.dumps(manifest))
    (a_dir / "run-state.json").write_text(json.dumps(
        {"run_id": RUN_A, "data": "committed", "checkpoint": "published", "evidence": "failed",
         "rows_must_not_be_resent": True, "guidance": "Do not run this window again."}))
    master.runs["ingest-onb-a"] = [
        {"status": "FAILED", "started_at": "2026-12-18T01:00:00Z", "correlation_id": "c-a",
         "outputs": {"stdout": f"artio-run: run {RUN_A} started — {a_dir}\n"
                               f"artio-run: data committed — {a_dir}; pending: evidence\n"}}]
    r = orchestra.latest_runs(cfg, ["onb-a"])["onb-a"]
    assert r["status"] == "FAILED"
    assert r["delivery"] == {"data": "committed", "checkpoint": "published", "evidence": "failed",
                             "rows_must_not_be_resent": True, "guidance": "Do not run this window again."}
    assert r["dq"][0]["verdict"] == "indeterminate" and r["dq"][0]["reason"] == "zero_baseline"

    # Without the live state, run.json's sealed record stands in.
    (a_dir / "run-state.json").unlink()
    r = orchestra.latest_runs(cfg, ["onb-a"])["onb-a"]
    assert r["delivery"]["evidence"] == "pending" and r["delivery"]["rows_must_not_be_resent"] is True
