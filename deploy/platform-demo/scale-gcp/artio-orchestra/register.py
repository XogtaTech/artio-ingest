"""Register the GCP scale runs in Artio Orchestra: the ingestions on this machine's agent,
the ETL on the GKE agent, released by control files and dependencies.

    python3 scale-gcp/artio-orchestra/register.py [master url]

The master runs on this machine; the bus is in the cluster (scale-gcp/gke/
bus.yaml), reached by the master and this machine's agent through a port
forward, and by the GKE agent in-cluster. The graph is the demo's day (artio-orchestra/
register.py) without the estate phases, which exist to fit Oracle, Artio Custody
and Artio Keyring into a laptop one at a time; here every service stays up for the
day, because the heavy work is in GKE. The ETL list is read from
scale-gcp/artio-orchestra/etl-jobs.json so pipelines can be added without editing this.

Idempotent: an existing job or schedule is brought to this definition.
"""
import json
import os
import sys
import urllib.error
import urllib.request

B = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8080"
P = "retail-banking"
H = {"X-Artio-Orchestra-Project-ID": P, "X-Artio-Orchestra-Operator-ID": os.environ.get("USER") or "operator", "X-Artio-Orchestra-Operator-Roles": "operator,admin",
     "Content-Type": "application/json"}
HERE = os.path.dirname(os.path.abspath(__file__))
SCALE = os.path.dirname(HERE)
DEMO = os.path.dirname(SCALE)
BIN = os.environ.get("ARTIO_BIN", os.path.expanduser("~/.local/bin"))
LANDING = os.path.join(SCALE, ".state", "landing")
GKE = "gcp-gke"
POD = f"pod-{GKE}"


def call(m, path, body=None):
    req = urllib.request.Request(B + path, method=m,
                                 data=json.dumps(body).encode() if body is not None else None, headers=H)
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- B is argv[1] or http://127.0.0.1:8080; paths are this script's own registration routes
        with urllib.request.urlopen(req, timeout=30) as r:  # nosec B310 -- B is argv[1] or http://127.0.0.1:8080; paths are this script's own registration routes
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:300]


def watch(pattern):
    # The control file releases the ingestion; its fields (business_date
    # above all) become the run's parameters, inherited by the ETL after it.
    return {"watch_path": LANDING, "file_pattern": pattern, "marker": "json",
            "event": "arrival", "stable_for": "5", "timeout": "600"}


INGEST = [
    ("ingest-customer-profile", "Ingest: KYC customer profile from Postgres, per-customer encryption through Artio Keyring (raw.customer_profile)",
     "customer-profile-kyc", "customer_profile_*.ctl"),
    ("ingest-card-txn", "Ingest: card transactions, the mainframe EBCDIC feed, PAN tokenised through Artio Custody (raw.card_txn)",
     "card-txn", "card_txn_*.ctl"),
    ("ingest-branch", "Ingest: branch lookup from Postgres (raw.branch)", "branch-lookup", "branch_*.ctl"),
    ("ingest-customer-events", "Ingest: the day's window of the digital-banking Kafka topic (raw.customer_event)",
     "customer-events", "customer_events_*.ctl"),
]

ENV_HOST = {"environment_id": "platform-demo", "name": "This Mac: the sources, Artio Custody, Artio Keyring and the extract", "kind": "K8S_CLUSTER",
            "region": "local", "runtime_identity_ref": "spiffe://xogta.local/platform-demo/mac-host",
            "serving_agents": ["mac-host-agent"], "endpoints": {"custody": "http://localhost:18081", "keyring": "http://localhost:18090"}}
ENV_GKE = {**ENV_HOST, "environment_id": GKE, "name": "GKE: artio-etl on the cluster's agent, workload identity, BigLake over GCS",
           "region": "us-central1", "runtime_identity_ref": "spiffe://xogta.local/gcp-gke/gke-agent",
           "serving_agents": ["gke-agent"], "endpoints": {}}


def schedule(job_id, deps, pattern=None, resource=None):
    s = {"tenant_id": "xogta", "child_airflow_ref": "none", "environment_name": "platform-demo",
         "dependencies": [{"condition": "SUCCESS", "job_id": d} for d in deps],
         "dependency_logic": "ALL", "local_trigger_details": {}, "actions": [], "misfire_policy": "SKIP"}
    if pattern:
        s["local_trigger_details"] = watch(pattern)
    elif not deps:
        s["time_trigger"] = {"time_zone": "UTC", "cron": "0 0 30 2 *", "run_times": []}
    if resource:
        # One ETL job in the pod at a time: each is measured alone, and two
        # at once would share one memory limit.
        s["global_resource"] = {"resource": resource, "amount": 1}
    return s


def put(jid, body, sched):
    s, _ = call("POST", f"/projects/{P}/jobs", body)
    if s != 201:
        _, cur = call("GET", f"/projects/{P}/jobs/{jid}")
        s, _ = call("PUT", f"/projects/{P}/jobs/{jid}?expected_version={cur['version']}", body)
    s2, _ = call("POST", f"/projects/{P}/jobs/{jid}/schedule", sched)
    if s2 != 201:
        _, cur = call("GET", f"/projects/{P}/jobs/{jid}/schedule")
        v = cur.get("version") if isinstance(cur, dict) else None
        call("DELETE", f"/projects/{P}/jobs/{jid}/schedule" + (f"?expected_version={v}" if v else ""))
        s2, _ = call("POST", f"/projects/{P}/jobs/{jid}/schedule", sched)
    print(f"{jid}: job {s}, schedule {s2}")


def main():
    if not os.path.exists(os.path.join(BIN, "artio-run")):
        raise SystemExit(f"ARTIO_BIN={BIN} does not hold artio-run")
    with open(os.path.join(HERE, "etl-jobs.json")) as f:
        etl = json.load(f)
    s, _ = call("PUT", f"/projects/{P}/resources/{POD}", {"capacity": 1})
    print(f"resource {POD}: capacity 1 ({s})")
    for env in (ENV_HOST, ENV_GKE):
        s, _ = call("POST", f"/projects/{P}/environments", env)
        if s != 201:
            _, cur = call("GET", f"/projects/{P}/environments/{env['environment_id']}")
            s, _ = call("PUT", f"/projects/{P}/environments/{env['environment_id']}?expected_version={cur['version']}", env)
        print(f"environment {env['environment_id']}: {s}")
    # SCALE_TARGET=local rehearses the graph against the local lake.
    target = os.environ.get("SCALE_TARGET", "gcp")
    host_env = {"ARTIO_BIN": BIN, "ARTIO_TARGET": target,
                "ARTIO_CONTRACTS_DIR": os.path.join(SCALE, "contracts", target),
                "ARTIO_RUN_STATE": os.path.join(SCALE, ".state", "runs"),
                "ARTIO_EVIDENCE_DIR": os.path.join(SCALE, "evidence")}
    for jid, name, contract, pattern in INGEST:
        body = {"job_id": jid, "name": name, "job_type": "batch",
                "launch_spec": {"runtime_type": "SHELL", "target_environment_ref": "platform-demo",
                                "execution_mode": "LOCAL_POD", "image": "host",
                                "command": [os.path.join(DEMO, "artio-orchestra", "run-job.sh"), "ingest", contract],
                                "env": host_env, "resources": {"max_concurrent": 1}},
                "dependencies": [], "priority": 0, "retries": 0, "timeout_seconds": 6 * 3600,
                "extra_attributes_base64": "", "enabled": True}
        put(jid, body, schedule(jid, [], pattern))
    for j in etl:
        jid = j["job_id"]
        body = {"job_id": jid, "name": j["name"], "job_type": "batch",
                "launch_spec": {"runtime_type": "SHELL", "target_environment_ref": GKE,
                                "execution_mode": "LOCAL_POD", "image": "host",
                                "command": ["/opt/platform-demo/artio-orchestra/run-job-eks.sh", "etl", j["pipeline"]],
                                "env": {"ARTIO_BIN": "/usr/local/bin"}, "resources": {"max_concurrent": 1}},
                "dependencies": j["after"], "priority": 0, "retries": 0, "timeout_seconds": 6 * 3600,
                "extra_attributes_base64": "", "enabled": True}
        put(jid, body, schedule(jid, j["after"], resource=POD))


if __name__ == "__main__":
    main()
