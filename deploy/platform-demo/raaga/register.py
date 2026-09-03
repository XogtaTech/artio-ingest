"""Register the platform demo in Raaga: the host environment, the eight jobs,
their manual-only schedules and their dependencies.

    python3 register.py [master url]

Idempotent: a job or schedule that already exists is left as it is.
"""
import json
import os
import sys
import urllib.request

B = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8080"
P = "retail-banking"
H = {"X-Raaga-Project-ID": P, "X-Raaga-Operator-ID": "rajesh", "Content-Type": "application/json"}
D = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("SNOOK_BIN", os.path.expanduser("~/.snook/bin"))
if not os.path.exists(os.path.join(BIN, "snook-run")) or not os.path.exists(os.path.join(BIN, "snook-etl")):
    raise SystemExit(f"SNOOK_BIN={BIN} does not hold snook-run and snook-etl; set SNOOK_BIN to the directory that does")


def call(m, path, body=None):
    req = urllib.request.Request(B + path, method=m,
                                 data=json.dumps(body).encode() if body is not None else None, headers=H)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:300]


LANDING = os.path.join(D, ".state", "landing")

# A watch instead of a clock for the feed: the Agent holds the dispatched
# job until a new file matching the pattern has sat still for stable_for
# seconds, then runs it with the file in RAAGA_WATCH_FILES. No time trigger,
# so the Master dispatches the watch whenever the job is not already
# watching or running (max_concurrent 1 below), and a watch that sees
# nothing for `timeout` seconds ends SKIPPED and is dispatched again.
# The watch is on the control file, not the data: a sender writes the data
# and then the marker, and the marker's arrival means complete. The marker
# is JSON; its fields reach the job as RAAGA_PARAM_* and snook-run reads it
# through RAAGA_MARKER_FILE (the data file it names, the digest and count it
# promises). The same shape triggers the table load: a control file that
# names the mode and the business date.
WATCH = {"ingest-card-txn": {"watch_path": LANDING, "file_pattern": "card_txn_*.ctl", "marker": "json",
                             "event": "arrival", "stable_for": "5", "timeout": "600"},
         "ingest-customer-profile": {"watch_path": LANDING, "file_pattern": "customer_profile_*.ctl", "marker": "json",
                                     "event": "arrival", "stable_for": "5", "timeout": "600"}}


# Estate transitions must never overlap — one stops what another has just
# started — so every estate job claims the same unit resource. Raaga holds
# the second until the first has ended, whatever order requests arrive in.
ESTATE_RESOURCE = "estate-transition"


def schedule(job_id, deps):
    s = {"tenant_id": "xogta", "child_airflow_ref": "none", "environment_name": "platform-demo",
         "dependencies": [{"condition": "SUCCESS", "job_id": d} for d in deps],
         "dependency_logic": "ALL", "local_trigger_details": {}, "actions": [], "misfire_policy": "SKIP"}
    if job_id in WATCH:
        s["local_trigger_details"] = WATCH[job_id]
    else:
        s["time_trigger"] = {"time_zone": "UTC", "cron": "0 0 30 2 *", "run_times": []}
    if job_id.startswith("estate-"):
        s["global_resource"] = {"resource": ESTATE_RESOURCE, "amount": 1}
    return s


ENV = {"environment_id": "platform-demo", "name": "This Mac: snook, snooketl and every service", "kind": "K8S_CLUSTER",
       "region": "local", "runtime_identity_ref": "spiffe://xogta.local/platform-demo/mac-host",
       "serving_agents": ["mac-host-agent"],
       "endpoints": {"iceberg_rest": "http://localhost:8182", "custody": "http://localhost:18081", "keyring": "http://localhost:18090"}}

# The graph carries the estate's lifecycle as well as the work. An estate job
# brings the machine to a phase — starting what that phase needs and stopping
# what it does not — and the work of the phase depends on it; the next estate
# job depends on that work, so a phase's services are stopped by the DAG the
# moment the last job that needed them has succeeded. A manual Run now on any
# job waits until its dependencies' latest runs are SUCCESS, so running the
# whole chain is one Run now on each estate job in order, or on the last.
#
#   (id, name, run-job.sh arguments, dependencies)
JOBS = [
    ("estate-phase-2", "Estate: phase 2 — Raaga, lake, metrics, Oracle, Keyring (stops the rest)", ["estate", "2"], []),
    # One job for the profile. Its first run is the full load; every later run
    # continues from the watermark; Run now with mode=full is a reload. The
    # day-2 changes and the second run are the same job run again.
    ("ingest-customer-profile", "Ingest: KYC customer profile (Oracle → raw.customer_profile; first run full, then the watermark delta; mode=full reloads)", ["ingest", "customer-profile-kyc"], ["estate-phase-2"]),
    ("oracle-day2-changes", "Source: apply the day-2 changes to 100,000 profiles in Oracle", ["oracle-day2"], ["ingest-customer-profile"]),
    ("estate-phase-3", "Estate: phase 3 — Custody up; Oracle and Keyring stopped", ["estate", "3"], ["oracle-day2-changes"]),
    # The feed is event-driven: the schedule watches the landing directory,
    # a file arriving releases one run, and the run reads the file it was
    # released for (the contract's ledger refuses one it has already taken).
    ("ingest-card-txn", "Ingest: card transactions (mainframe EBCDIC feed; a run per file that lands, PAN tokenised → raw.card_txn; the file archived by the contract at the end)", ["ingest", "card-txn"], ["estate-phase-3"]),
    ("estate-phase-4", "Estate: phase 4 — branch Postgres up; Custody stopped", ["estate", "4"], ["ingest-card-txn"]),
    ("ingest-branch", "Ingest: branch lookup (Postgres → Iceberg raw.branch)", ["ingest", "branch-lookup"], ["estate-phase-4"]),
    ("etl-customer-txn-summary", "ETL: customer transaction summary (gold.customer_txn_summary)", ["etl", "customer_txn_summary"], ["estate-phase-4"]),
    ("etl-branch-performance", "ETL: branch performance (gold.branch_performance)", ["etl", "branch_performance"], ["ingest-branch"]),
    ("etl-customer-dim-scd2-day1", "ETL: customer dimension SCD2, day 1 — every profile from the day-1 snapshot opens a version (gold.customer_dim)",
     ["etl", "customer_dim_scd2", "--param", "since=1970-01-01", "--param", "snapshot=@first-append"], ["estate-phase-4"]),
    ("etl-customer-dim-scd2-day2", "ETL: customer dimension SCD2, day 2 — the day's changed profiles close old versions and open new ones",
     ["etl", "customer_dim_scd2", "--param", "since=2026-09-02"], ["etl-customer-dim-scd2-day1"]),
    ("estate-phase-5", "Estate: phase 5 — only Raaga, the lake and metrics left up", ["estate", "5"],
     ["etl-customer-txn-summary", "etl-branch-performance", "etl-customer-dim-scd2-day2"]),
]

if __name__ == "__main__":
    s, _ = call("PUT", f"/projects/{P}/resources/{ESTATE_RESOURCE}", {"capacity": 1})
    print(f"resource {ESTATE_RESOURCE}: capacity 1 ({s})")
    s, _ = call("POST", f"/projects/{P}/environments", ENV)
    print("environment platform-demo:", "registered" if s == 201 else f"kept ({s})")
    for jid, name, args, deps in JOBS:
        body = {"job_id": jid, "name": name, "job_type": "batch",
                "launch_spec": {"runtime_type": "SHELL", "target_environment_ref": "platform-demo",
                                "execution_mode": "LOCAL_POD", "image": "host",
                                "command": [os.path.join(D, "raaga", "run-job.sh")] + args, "env": {"SNOOK_BIN": BIN},
                                "resources": {"max_concurrent": 1} if jid in WATCH else {}},
                "dependencies": deps, "priority": 0, "retries": 0, "timeout_seconds": 7200,
                "extra_attributes_base64": "", "enabled": True}
        s, _ = call("POST", f"/projects/{P}/jobs", body)
        if s != 201:
            # Already registered: bring it to this definition, dependencies
            # and all, rather than leaving yesterday's graph in place.
            _, current = call("GET", f"/projects/{P}/jobs/{jid}")
            s, _ = call("PUT", f"/projects/{P}/jobs/{jid}?expected_version={current['version']}", body)
        s2, _ = call("POST", f"/projects/{P}/jobs/{jid}/schedule", schedule(jid, deps))
        if s2 != 201:
            _, current = call("GET", f"/projects/{P}/jobs/{jid}/schedule")
            version = current.get("version") if isinstance(current, dict) else None
            call("DELETE", f"/projects/{P}/jobs/{jid}/schedule" + (f"?expected_version={version}" if version else ""))
            s2, _ = call("POST", f"/projects/{P}/jobs/{jid}/schedule", schedule(jid, deps))
        print(f"{jid}: job {'registered' if s == 201 else 'updated' if s == 200 else f'kept ({s})'}, schedule {'registered' if s2 == 201 else f'kept ({s2})'}")
