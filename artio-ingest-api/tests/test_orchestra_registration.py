"""Registration with Artio Orchestra, against a fake master.

The fake keeps jobs and schedules with versions the way the master does: a
PUT names the version it read and is refused (409) if that is no longer the
current one, a schedule it cannot accept is refused without being stored, and
nothing is deleted unless a DELETE says so. What is checked is what a refused
change leaves behind: the old schedule, the old revision, the old pair.
"""

import json
import pathlib
import stat

import pytest

from artio_ingest_api import orchestra

YAML_A = "name: onb-a\nversion: 1\n"
YAML_B = "name: onb-a\nversion: 2\n"


class FakeMaster:
    def __init__(self):
        self.jobs: dict[str, dict] = {}
        self.schedules: dict[str, dict] = {}
        self.runs: dict[str, list] = {}
        self.calls: list[tuple[str, str]] = []
        self.refuse_cron: set[str] = set()
        self.before_schedule_put = None   # simulates another operator
        self.refuse_job_put = False

    def __call__(self, cfg, method, path, body=None, operator="artio-ingest"):
        self.calls.append((method, path))
        route, _, query = path.partition("?")
        expected = int(query.split("=", 1)[1]) if query.startswith("expected_version=") else None
        parts = route.strip("/").split("/")
        if parts == ["resources", orchestra.LANE]:
            return 200, {"resource": orchestra.LANE}
        if parts == ["jobs"] and method == "POST":
            if body["job_id"] in self.jobs:
                return 409, "exists"
            self.jobs[body["job_id"]] = {**body, "project_id": "p", "version": 1}
            return 201, self.jobs[body["job_id"]]
        if len(parts) == 2 and parts[0] == "jobs":
            jid = parts[1]
            if jid not in self.jobs:
                return 404, "no job"
            if method == "GET":
                return 200, dict(self.jobs[jid])
            if method == "PUT":
                if self.refuse_job_put:
                    return 422, "launch spec refused"
                if expected != self.jobs[jid]["version"]:
                    return 409, "version conflict"
                self.jobs[jid] = {**body, "project_id": "p", "version": expected + 1}
                return 200, dict(self.jobs[jid])
        if len(parts) == 3 and parts[0] == "jobs" and parts[2] == "schedule":
            jid = parts[1]
            cur = self.schedules.get(jid)
            if method == "GET":
                return (200, dict(cur)) if cur else (404, "no schedule")
            if method == "DELETE":
                self.schedules.pop(jid, None)
                return 204, None
            if body["time_trigger"]["cron"] in self.refuse_cron:
                return 409, "invalid cron"
            if method == "POST":
                if cur:
                    return 409, "schedule exists"
                self.schedules[jid] = {**body, "version": 1, "enabled": True}
                return 201, dict(self.schedules[jid])
            if method == "PUT":
                if self.before_schedule_put:
                    self.before_schedule_put(jid)
                    cur = self.schedules.get(jid)
                if not cur:
                    return 404, "no schedule"
                if expected != cur["version"]:
                    return 409, "version conflict"
                self.schedules[jid] = {**body, "version": expected + 1, "enabled": True}
                return 200, dict(self.schedules[jid])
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
    return master.jobs["ingest-onb-a"]["launch_spec"]["env"]


def test_registration_pins_a_revision_and_the_runner(cfg, master, bin_dir):
    r = register(cfg)
    env = job_env(master)
    contract = pathlib.Path(env["ARTIO_CONTRACTS_DIR"]) / "onb-a.yaml"
    context = json.loads((pathlib.Path(env["ARTIO_CONTEXT_DIR"]) / "context-onb-a.json").read_text())
    assert contract.read_text() == YAML_A
    assert r["revision"] in env["ARTIO_CONTRACTS_DIR"] and r["revision"] in env["ARTIO_CONTEXT_DIR"]
    assert context["definition_version"] == f"onb-a/{r['revision']}"
    assert context["component_version"] == "artio-run/1.4.0+0123456789ab"
    assert context["container_image_digest"].startswith("sha256:")
    assert context["runner_digest"] == context["container_image_digest"]
    assert orchestra.current_revision(cfg, "onb-a") == r["revision"]
    # The flat pair, for jobs registered before revisions, is the current one.
    flat = orchestra.dirs(cfg)
    assert (flat["contracts"] / "onb-a.yaml").read_text() == YAML_A

    r2 = register(cfg, YAML_B)
    assert r2["revision"] != r["revision"]
    assert r2["definition_version"] != r["definition_version"]
    # The earlier revision is still there, unchanged, for anything naming it.
    assert (pathlib.Path(cfg["pipelines_dir"]) / "contracts" / "onb-a" / r["revision"] / "onb-a.yaml").read_text() == YAML_A


def test_invalid_schedule_leaves_the_old_schedule_and_revision(cfg, master, bin_dir):
    first = register(cfg)
    before_sched = dict(master.schedules["ingest-onb-a"])
    before_env = dict(job_env(master))
    master.refuse_cron.add("not a cron")
    with pytest.raises(orchestra.OrchestraError, match="schedule refused"):
        register(cfg, YAML_B, cron="not a cron")
    assert master.schedules["ingest-onb-a"] == before_sched
    assert master.schedules["ingest-onb-a"]["enabled"]
    assert not any(m == "DELETE" for m, _ in master.calls)
    # The job is back on the revision it had, reading the pair it had.
    assert job_env(master) == before_env
    assert orchestra.current_revision(cfg, "onb-a") == first["revision"]
    assert (orchestra.dirs(cfg)["contracts"] / "onb-a.yaml").read_text() == YAML_A


def test_stale_schedule_version_is_a_conflict_and_nothing_is_deleted(cfg, master, bin_dir):
    first = register(cfg)

    def another_operator(jid):
        s = master.schedules[jid]
        master.schedules[jid] = {**s, "time_trigger": {**s["time_trigger"], "cron": "0 5 * * *"},
                                 "version": s["version"] + 1}

    master.before_schedule_put = another_operator
    with pytest.raises(orchestra.OrchestraError, match="409"):
        register(cfg, YAML_B, cron="0 3 * * *")
    sched = master.schedules["ingest-onb-a"]
    assert sched["time_trigger"]["cron"] == "0 5 * * *"   # the other change stands
    assert not any(m == "DELETE" for m, _ in master.calls)
    assert orchestra.current_revision(cfg, "onb-a") == first["revision"]


def test_failed_job_update_leaves_the_previous_revision_current(cfg, master, bin_dir):
    first = register(cfg)
    before_env = dict(job_env(master))
    master.refuse_job_put = True
    with pytest.raises(orchestra.OrchestraError, match="could not be updated"):
        register(cfg, YAML_B)
    assert job_env(master) == before_env
    assert orchestra.current_revision(cfg, "onb-a") == first["revision"]
    d = orchestra.dirs(cfg)
    assert (d["contracts"] / "onb-a.yaml").read_text() == YAML_A
    ctx = json.loads((d["contexts"] / "context-onb-a.json").read_text())
    assert ctx["definition_version"] == f"onb-a/{first['revision']}"
    # The refused revision is not left lying about as if it were usable.
    assert sorted(p.name for p in (d["contracts"] / "onb-a").iterdir() if p.is_dir()) == [first["revision"]]


def test_missing_runner_refuses_registration(cfg, master, tmp_path, monkeypatch):
    monkeypatch.setenv("ARTIO_BIN", str(tmp_path / "nowhere"))
    with pytest.raises(orchestra.OrchestraError, match="artio-run is not at"):
        register(cfg)
    assert "ingest-onb-a" not in master.jobs
    assert not (pathlib.Path(cfg["pipelines_dir"]) / "contracts").exists()


def test_a_runner_that_cannot_say_its_version_refuses_registration(cfg, master, bin_dir):
    (bin_dir / "artio-run").write_text("#!/bin/sh\nexit 3\n")
    with pytest.raises(orchestra.OrchestraError, match="could not be identified"):
        register(cfg)
    assert "ingest-onb-a" not in master.jobs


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
