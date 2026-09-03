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


def schedule(deps):
    return {"tenant_id": "xogta", "child_airflow_ref": "none", "environment_name": "platform-demo",
            "time_trigger": {"time_zone": "UTC", "cron": "0 0 30 2 *", "run_times": []},
            "dependencies": [{"condition": "SUCCESS", "job_id": d} for d in deps],
            "dependency_logic": "ALL", "local_trigger_details": {}, "actions": [], "misfire_policy": "SKIP"}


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
    ("ingest-customer-profile", "Ingest: KYC customer profile (Oracle, 10M rows, protected → raw.customer_profile)", ["ingest", "customer-profile-kyc"], ["estate-phase-2"]),
    ("oracle-day2-changes", "Source: apply the day-2 changes to 100,000 profiles in Oracle", ["oracle-day2"], ["ingest-customer-profile"]),
    ("ingest-customer-profile-daily", "Ingest: KYC customer profile, daily incremental (watermark UPDATED_TS → raw.customer_profile)", ["ingest", "customer-profile-kyc", "-incremental"], ["oracle-day2-changes"]),
    ("estate-phase-3", "Estate: phase 3 — Custody up; Oracle and Keyring stopped", ["estate", "3"], ["ingest-customer-profile-daily"]),
    ("ingest-card-txn-day1", "Ingest: card transactions day 1 (mainframe EBCDIC, PAN tokenised → raw.card_txn)", ["ingest", "card-txn-day1"], ["estate-phase-3"]),
    ("ingest-card-txn-day2", "Ingest: card transactions day 2 (append)", ["ingest", "card-txn-day2"], ["ingest-card-txn-day1"]),
    ("estate-phase-4", "Estate: phase 4 — branch Postgres up; Custody stopped", ["estate", "4"], ["ingest-card-txn-day2"]),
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
    s, _ = call("POST", f"/projects/{P}/environments", ENV)
    print("environment platform-demo:", "registered" if s == 201 else f"kept ({s})")
    for jid, name, args, deps in JOBS:
        body = {"job_id": jid, "name": name, "job_type": "batch",
                "launch_spec": {"runtime_type": "SHELL", "target_environment_ref": "platform-demo",
                                "execution_mode": "LOCAL_POD", "image": "host",
                                "command": [os.path.join(D, "raaga", "run-job.sh")] + args, "env": {"SNOOK_BIN": BIN}},
                "dependencies": deps, "priority": 0, "retries": 0, "timeout_seconds": 7200,
                "extra_attributes_base64": "", "enabled": True}
        s, _ = call("POST", f"/projects/{P}/jobs", body)
        s2, _ = call("POST", f"/projects/{P}/jobs/{jid}/schedule", schedule(deps))
        print(f"{jid}: job {'registered' if s == 201 else 'kept'}, schedule {'registered' if s2 == 201 else 'kept'}")
