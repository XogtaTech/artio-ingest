"""Register the platform demo in Artio Orchestra: the host environment, the eight jobs,
their manual-only schedules and their dependencies.

    python3 register.py [master url]

Idempotent: a job or schedule that already exists is left as it is.
"""
import json
import os
import shutil
import sys
import urllib.request

def _port(name, default):
    # A host port as ports.sh recorded it (.state/ports.env), unless this
    # shell says otherwise.
    if os.environ.get(name):
        return os.environ[name]
    kept = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), ".state", "ports.env")
    if os.path.exists(kept):
        for line in open(kept):
            if line.startswith(name + "="):
                return line.split("=", 1)[1].strip()
    return default


B = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:" + _port("ARTIO_ORCHESTRA_PORT", "8080")
P = "retail-banking"
# Registering environments and resources is a settings change, which needs the
# administrator role that artio-orchestra/up.sh grants to the role header.
H = {"X-Artio-Orchestra-Project-ID": P, "X-Artio-Orchestra-Operator-ID": os.environ.get("USER") or "operator",
     "X-Artio-Orchestra-Operator-Roles": "operator,admin", "Content-Type": "application/json"}
D = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# The jobs run the tools from one directory: ARTIO_BIN, else ~/.artio/bin
# (what ./setup.sh builds into), else wherever an installed release put them on PATH.
def _holds_tools(d):
    return all(os.path.exists(os.path.join(d, t)) for t in ("artio-run", "artio-etl"))
BIN = os.environ.get("ARTIO_BIN") or os.path.expanduser("~/.artio/bin")
if "ARTIO_BIN" not in os.environ and not _holds_tools(BIN) and shutil.which("artio-run"):
    BIN = os.path.dirname(os.path.realpath(shutil.which("artio-run")))
if not _holds_tools(BIN):
    raise SystemExit(f"{BIN} does not hold artio-run and artio-etl: build them with ./setup.sh, "
                     "or set ARTIO_BIN to the directory an installed release put them in")


def call(m, path, body=None):
    req = urllib.request.Request(B + path, method=m,
                                 data=json.dumps(body).encode() if body is not None else None, headers=H)
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- B is argv[1] or http://127.0.0.1:$ARTIO_ORCHESTRA_PORT (ports.env); paths are this script's own registration routes
        with urllib.request.urlopen(req, timeout=30) as r:  # nosec B310 -- B is argv[1] or http://127.0.0.1:$ARTIO_ORCHESTRA_PORT (ports.env); paths are this script's own registration routes
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:300]


LANDING = os.path.join(D, ".state", "landing")

# A watch instead of a clock for the feed: the Agent holds the dispatched
# job until a new file matching the pattern has sat still for stable_for
# seconds, then runs it with the file in ARTIO_ORCHESTRA_WATCH_FILES. No time trigger,
# so the Master dispatches the watch whenever the job is not already
# watching or running (max_concurrent 1 below), and a watch that sees
# nothing for `timeout` seconds ends SKIPPED and is dispatched again.
# The watch is on the control file, not the data: a sender writes the data
# and then the marker, and the marker's arrival means complete. The marker
# is JSON; its fields reach the job as ARTIO_ORCHESTRA_PARAM_* and artio-run reads it
# through ARTIO_ORCHESTRA_MARKER_FILE (the data file it names, the digest and count it
# promises). The same shape triggers the table load: a control file that
# names the mode and the business date.
def watch(pattern):
    return {"watch_path": LANDING, "file_pattern": pattern, "marker": "json",
            "event": "arrival", "stable_for": "5", "timeout": "600"}


WATCH = {"ingest-card-txn": watch("card_txn_*.ctl"),
         "ingest-customer-profile": watch("customer_profile_*.ctl"),
         "ingest-branch": watch("branch_*.ctl"),
         "ingest-customer-events": watch("customer_events_*.ctl")}


# Estate transitions must never overlap — one stops what another has just
# started — so every estate job claims the same unit resource. Artio Orchestra holds
# the second until the first has ended, whatever order requests arrive in.
ESTATE_RESOURCE = "estate-transition"
# The pipelines the Onboard schema page registers each claim one unit of this:
# its capacity is how many of them run at once. A settings change, so it is
# made here, by the administrator, and not by Artio Ingest.
INGEST_RESOURCE = "ingest-lane"
INGEST_LANE = int(os.environ.get("ARTIO_ORCHESTRA_INGEST_LANE", "4"))


def schedule(job_id, deps, resource=None):
    s = {"tenant_id": "xogta", "child_airflow_ref": "none", "environment_name": "platform-demo",
         "dependencies": [{"condition": "SUCCESS", "job_id": d} for d in deps],
         "dependency_logic": "ALL", "local_trigger_details": {}, "actions": [], "misfire_policy": "SKIP"}
    if resource:
        # One pod, one job at a time: a cluster agent runs every dispatch it
        # is handed at once, and three ETL jobs in a 6.8 GiB pod were killed
        # together. The scheduler holds the others until the resource frees.
        s["global_resource"] = {"resource": resource, "amount": 1}
    if job_id in WATCH:
        s["local_trigger_details"] = WATCH[job_id]
    elif not deps:
        # Started by hand from the console (Run now): the never-cron keeps
        # the schedule valid without ever firing.
        s["time_trigger"] = {"time_zone": "UTC", "cron": "0 0 30 2 *", "run_times": []}
    # A job with dependencies and no watch has no clock at all: Artio Orchestra runs
    # it once each time the jobs it waits for complete, with their run
    # parameters — the business date above all — as its own.
    if job_id.startswith("estate-"):
        s["global_resource"] = {"resource": ESTATE_RESOURCE, "amount": 1}
    return s


# Where the ETL jobs run: this machine by default; a cluster's agent when
# ARTIO_ORCHESTRA_ETL_ENVIRONMENT names one (aws-eks, gcp-gke). The ingestion and the
# estate always run here, where the sources and the control files are. The
# job definitions do not change between the two — only the environment a
# dispatch lands on, which is the point the cloud runs make.
ETL_ENVIRONMENT = os.environ.get("ARTIO_ORCHESTRA_ETL_ENVIRONMENT", "platform-demo")
# A second cloud's ETL, beside the first: ARTIO_ORCHESTRA_ETL_ALSO="gcp-gke:gcp"; a third
# as well: ARTIO_ORCHESTRA_ETL_ALSO="gcp-gke:gcp azure-aks:azure"
# registers every ETL job again as <job>-gcp in environment gcp-gke, its
# dependencies the same ingestion jobs (which land in every cloud at once)
# and the suffixed builds of its own kind. The estate's phases wait on the
# first cloud's gold; the second cloud's runs beside, on its own pod.
ETL_ALSO = [tuple(x.split(":", 1)) for x in os.environ.get("ARTIO_ORCHESTRA_ETL_ALSO", "").split() if ":" in x]
# Which cloud's ETL is primary today: ARTIO_ORCHESTRA_ETL_PRIMARY names an environment
# (aws-eks, gcp-gke). Its ETL jobs are enabled and every other cloud's are
# disabled, so the day's silver and gold are built once, in one cloud, and
# replicated to the others by the Artio DR daemon that runs beside each of
# them, which finds the new snapshots itself; the ingestion lands in every
# cloud regardless. Replication is deliberately not a job here: a replicator
# that only runs when the scheduler says so inherits the scheduler's outages
# and misses every writer the scheduler does not dispatch.
ETL_PRIMARY = os.environ.get("ARTIO_ORCHESTRA_ETL_PRIMARY", "")
CLOUD_ENVS = {
    # Served by the agent that runs inside that cluster (cloud/*/agent-values.yaml);
    # the endpoints are the cloud's own services, reached with the pod's identity.
    # The identity reference's scheme must be one the master's broker knows
    # (irsa, gke-wi, azure-wi, spiffe) or the scheduler cannot dispatch; the
    # EKS role is granted through Pod Identity, and named under irsa.
    "aws-eks": {"environment_id": "aws-eks", "name": "EKS: artio-etl on the cluster's agent, Pod Identity, Glue over S3", "kind": "K8S_CLUSTER",
                "region": "us-east-1", "runtime_identity_ref": "irsa:arn:aws:iam::749771281141:role/artio-demo-artio-orchestra-agent",
                "serving_agents": ["eks-agent"], "endpoints": {"catalog": "glue://us-east-1", "lake": "s3://"}},
    "gcp-gke": {"environment_id": "gcp-gke", "name": "GKE: artio-etl on the cluster's agent, workload identity, BigLake over GCS", "kind": "K8S_CLUSTER",
                "region": "us-central1", "runtime_identity_ref": "gke-wi:artio-orchestra-agent@artio-demo.iam.gserviceaccount.com",
                "serving_agents": ["gke-agent"], "endpoints": {"catalog": "biglake://us-central1", "lake": "gs://"}},
    "azure-aks": {"environment_id": "azure-aks", "name": "AKS: artio-etl on the cluster's agent, a service principal, Polaris over ADLS", "kind": "K8S_CLUSTER",
                  "region": "eastus", "runtime_identity_ref": "azure-wi:artio-demo-runner",
                  "serving_agents": ["aks-agent"], "endpoints": {"catalog": "http://polaris.artio-orchestra.svc.cluster.local:8181/api/catalog", "lake": "abfss://"}},
}

ENV = {"environment_id": "platform-demo", "name": "This Mac: artio, artio-etl and every service", "kind": "K8S_CLUSTER",
       "region": "local", "runtime_identity_ref": "spiffe://xogta.local/platform-demo/mac-host",
       "serving_agents": ["mac-host-agent"],
       "endpoints": {"iceberg_rest": "http://localhost:" + _port("ARTIO_CATALOG_PORT", "8182"), "custody": "http://localhost:" + _port("ARTIO_CUSTODY_BATCH_PORT", "18081"), "keyring": "http://localhost:" + _port("ARTIO_KEYRING_PORT", "18090")}}

# The graph carries the estate's lifecycle as well as the work. An estate job
# brings the machine to a phase — starting what that phase needs and stopping
# what it does not — and the work of the phase depends on it; the next estate
# job depends on that work, so a phase's services are stopped by the DAG the
# moment the last job that needed them has succeeded. A manual Run now on any
# job waits until its dependencies' latest runs are SUCCESS, so running the
# whole chain is one Run now on each estate job in order, or on the last.
#
#   (id, name, run-job.sh arguments, dependencies)
# The bank's core database, where the KYC profile lives: Oracle, or Postgres
# for a run whose chosen databases leave Oracle out (run-all.sh records it in
# .state/core-db). The job ids stay as they were; what they say follows it.
def _core_db():
    if os.environ.get("ARTIO_CORE_DB"):
        return os.environ["ARTIO_CORE_DB"]
    kept = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), ".state", "core-db")
    return open(kept).read().strip() if os.path.exists(kept) else "oracle"


CORE = {"oracle": "Oracle", "postgres": "Postgres"}.get(_core_db(), "Oracle")

JOBS = [
    # One business day, driven by control files and dependencies. The operator
    # starts the day with estate-phase-2 (and, from day 2, the day's source
    # changes); everything after that is Artio Orchestra's: each control file releases
    # its ingestion, each ingestion releases the ETL that depends on it, and
    # the estate moves between phases as the work that needs them completes.
    ("estate-phase-2", f"Estate: phase 2 — Artio Orchestra, lake, metrics, {CORE}, Artio Keyring (stops the rest)", ["estate", "2"], []),
    ("oracle-day-changes", f"Source: apply a day's changes to 1% of the KYC profiles in {CORE} (business_date=YYYY-MM-DD)", ["oracle-day2"], []),
    ("oracle-schema-change", "Source: the KYC table's schema changes — LOYALTY_TIER added, PREFERRED_LANG retired (day 4)", ["oracle-schema"], []),
    ("ingest-customer-profile", f"Ingest: KYC customer profile — the day's full snapshot from {CORE}, one partition per business_date (raw.customer_profile)",
     ["ingest", "customer-profile-kyc"], ["estate-phase-2"]),
    ("etl-customer-dim-scd2", "Silver: customer dimension SCD2 from the day's snapshot, versions dated by the ingested business_date (silver.customer_dim)",
     ["etl", "customer_dim_scd2"], ["ingest-customer-profile"]),
    ("estate-phase-3", f"Estate: phase 3 — Artio Custody up; {CORE} and Artio Keyring stopped", ["estate", "3"], ["etl-customer-dim-scd2"]),
    ("ingest-card-txn", "Ingest: card transactions — the day's mainframe EBCDIC feed, PAN tokenised, one partition per business_date (raw.card_txn)",
     ["ingest", "card-txn"], ["estate-phase-3"]),
    ("estate-phase-4", "Estate: phase 4 — branch Postgres and the Kafka broker up, Artio Keyring kept for the contracts' encryption; Artio Custody stopped", ["estate", "4"], ["ingest-card-txn"]),
    ("ingest-branch", "Ingest: branch lookup — the day's full snapshot from Postgres, one partition per business_date (raw.branch)",
     ["ingest", "branch-lookup"], ["estate-phase-4"]),
    ("ingest-customer-events", "Ingest: digital-banking customer events — the day's window of the Kafka topic, one partition per business_date (raw.customer_event)",
     ["ingest", "customer-events"], ["estate-phase-4"]),
    ("etl-digital-engagement", "Gold: the day's digital activity per segment and channel, the customer's segment from the dimension (gold.digital_engagement)",
     ["etl", "digital_engagement"], ["ingest-customer-events", "etl-customer-dim-scd2"]),
    ("etl-customer-txn-summary", "Gold: the day's card activity per customer with the customer's current segment (gold.customer_txn_summary)",
     ["etl", "customer_txn_summary"], ["ingest-card-txn", "etl-customer-dim-scd2"]),
    ("etl-branch-performance", "Gold: the day's branch performance from the bronze snapshots (gold.branch_performance)",
     ["etl", "branch_performance"], ["ingest-branch", "ingest-card-txn"]),
    ("estate-phase-5", "Estate: phase 5 — only Artio Orchestra, the lake and metrics left up", ["estate", "5"],
     ["etl-customer-txn-summary", "etl-branch-performance", "etl-digital-engagement"]),
]

# Reverse pipelines (reverse/*.yaml): the lake read back, values revealed
# under a vault grant and delivered on site. Each job's identity is a vault
# workload profile (identity-profiles.json): Artio Orchestra mints a token
# per run whose sub is retail-banking/<job> and whose artio_purpose is the
# profile's, and hands it to the job as ARTIO_REVEAL_TOKEN_FILE. The grants
# that admit these principals are reverse/grants.json. They run in estate
# phase 6 (./estate.sh 6: Custody, Keyring and the settlement Postgres up).
#
#   (id, name, contract, identity profile, cron or None for Run now only)
# The chargeback grant is rate-limited (400 card numbers a second, 400 a
# request), so that job reveals in batches of 400, one at a time.
REVERSE_ENV = {"reverse-chargeback-pg": {"ARTIO_REVEAL_BATCH": "400", "ARTIO_REVEAL_CONCURRENCY": "1"}}
# Run now only, unless ARTIO_REVERSE_CRON gives the first two a clock: outside phase 6
# what they need is not there, and on a clock they would fail each time.
REVERSE_CRON = os.environ.get("ARTIO_REVERSE_CRON") or None
REVERSE = [
    ("reverse-chargeback-pg", "Reverse: the day's returns with card numbers, into the settlement Postgres (purpose chargeback)",
     "chargeback-pg", "reveal-chargeback", REVERSE_CRON),
    ("reverse-kyc-file", "Reverse: names of a branch's customers from Keyring, as a CSV file on site (purpose kyc-review)",
     "kyc-review-file", "reveal-kyc-review", REVERSE_CRON),
    ("reverse-settlement-sealed", "Reverse: the acquirer's settlement file, card numbers sealed to the acquirer's key (purpose settlement)",
     "settlement-sealed", "reveal-settlement", None),
    ("reverse-settlement-unsealed", "Reverse: the settlement data with card numbers revealed per batch; refused above Custody's per-run threshold",
     "settlement-unsealed", "reveal-settlement", None),
    ("reverse-chargeback-nogrant", "Reverse: the chargeback contract run by a job no grant names; refused by the vault",
     "chargeback-pg", "reveal-chargeback", None),
    ("reverse-chargeback-marketing", "Reverse: the chargeback contract under an identity pinned to the purpose marketing; refused by the vault",
     "chargeback-pg", "reveal-marketing", None),
]


def register_reverse():
    for profile in sorted({r[3] for r in REVERSE}):
        ref = f"oidc-exchange:{profile}"
        s, _ = call("POST", f"/projects/{P}/environments/platform-demo/delegation-grants", {"identity_ref": ref})
        print(f"identity {ref}: {'granted to platform-demo' if s in (200, 201, 204) else f'not granted ({s})'}")
    for jid, name, contract, profile, cron in REVERSE:
        body = {"job_id": jid, "name": name, "job_type": "batch",
                "launch_spec": {"runtime_type": "SHELL", "target_environment_ref": "platform-demo",
                                "execution_mode": "LOCAL_POD", "image": "host",
                                "command": [os.path.join(D, "artio-orchestra", "run-job.sh"), "reverse", contract],
                                "env": {"ARTIO_BIN": BIN, **REVERSE_ENV.get(jid, {})},
                                "runtime_identity_ref": f"oidc-exchange:{profile}",
                                "resources": {"max_concurrent": 1}},
                "dependencies": [], "priority": 0, "retries": 0, "timeout_seconds": 3600,
                "extra_attributes_base64": "", "enabled": True}
        s, _ = call("POST", f"/projects/{P}/jobs", body)
        if s != 201:
            _, current = call("GET", f"/projects/{P}/jobs/{jid}")
            s, _ = call("PUT", f"/projects/{P}/jobs/{jid}?expected_version={current['version']}", body)
        sched = schedule(jid, [])
        if cron:
            sched["time_trigger"] = {"time_zone": "UTC", "cron": cron, "run_times": []}
        s2, _ = call("POST", f"/projects/{P}/jobs/{jid}/schedule", sched)
        if s2 != 201:
            _, current = call("GET", f"/projects/{P}/jobs/{jid}/schedule")
            version = current.get("version") if isinstance(current, dict) else None
            call("DELETE", f"/projects/{P}/jobs/{jid}/schedule" + (f"?expected_version={version}" if version else ""))
            s2, _ = call("POST", f"/projects/{P}/jobs/{jid}/schedule", sched)
        print(f"{jid}: job {'registered' if s == 201 else 'updated' if s == 200 else f'kept ({s})'}, "
              f"schedule {'registered' if s2 == 201 else f'kept ({s2})'}{' (' + cron + ')' if cron else ''}, identity {profile}")


if __name__ == "__main__":
    s, _ = call("PUT", f"/projects/{P}/resources/{ESTATE_RESOURCE}", {"capacity": 1})
    print(f"resource {ESTATE_RESOURCE}: capacity 1 ({s})")
    s, _ = call("PUT", f"/projects/{P}/resources/{INGEST_RESOURCE}", {"capacity": INGEST_LANE})
    print(f"resource {INGEST_RESOURCE}: capacity {INGEST_LANE} ({s})")
    for env_id in [ETL_ENVIRONMENT] + [e for e, _ in ETL_ALSO]:
        if env_id != "platform-demo":
            s, _ = call("PUT", f"/projects/{P}/resources/pod-{env_id}", {"capacity": 1})
            print(f"resource pod-{env_id}: capacity 1 ({s})")
    s, _ = call("POST", f"/projects/{P}/environments", ENV)
    print("environment platform-demo:", "registered" if s == 201 else f"kept ({s})")
    for env_id, env in CLOUD_ENVS.items():
        body = {**ENV, **env}
        s, _ = call("POST", f"/projects/{P}/environments", body)
        if s == 201:
            print(f"environment {env_id}: registered")
        else:  # already there: bring it to this file
            _, cur = call("GET", f"/projects/{P}/environments/{env_id}")
            s, _ = call("PUT", f"/projects/{P}/environments/{env_id}?expected_version={cur['version']}", body)
            print(f"environment {env_id}:", "updated" if s == 200 else f"kept ({s})")
    print(f"ETL jobs dispatch to: {ETL_ENVIRONMENT}" + (f"; primary today: {ETL_PRIMARY}" if ETL_PRIMARY else ""))
    for jid, name, args, deps in JOBS:
        body = {"job_id": jid, "name": name, "job_type": "batch",
                "launch_spec": {"runtime_type": "SHELL",
                                "target_environment_ref": (ETL_ENVIRONMENT if args[0] == "etl" else "platform-demo"),
                                "execution_mode": "LOCAL_POD", "image": "host",
                                # On a cluster the same job runs from the paths inside the agent's image.
                                "command": (["/opt/platform-demo/artio-orchestra/run-job-eks.sh"] + args
                                            if args[0] == "etl" and ETL_ENVIRONMENT != "platform-demo"
                                            else [os.path.join(D, "artio-orchestra", "run-job.sh")] + args),
                                "env": ({"ARTIO_BIN": "/opt/artio/bin"} if args[0] == "etl" and ETL_ENVIRONMENT != "platform-demo"
                                        else {"ARTIO_BIN": BIN}),
                                "resources": {"max_concurrent": 1}},
                "dependencies": deps, "priority": 0, "retries": 0, "timeout_seconds": 7200,
                "extra_attributes_base64": "",
                "enabled": (ETL_PRIMARY in ("", ETL_ENVIRONMENT) if args[0] == "etl" and ETL_ENVIRONMENT != "platform-demo" else True)}
        s, _ = call("POST", f"/projects/{P}/jobs", body)
        if s != 201:
            # Already registered: bring it to this definition, dependencies
            # and all, rather than leaving yesterday's graph in place.
            _, current = call("GET", f"/projects/{P}/jobs/{jid}")
            s, _ = call("PUT", f"/projects/{P}/jobs/{jid}?expected_version={current['version']}", body)
        pod = f"pod-{ETL_ENVIRONMENT}" if args[0] == "etl" and ETL_ENVIRONMENT != "platform-demo" else None
        s2, _ = call("POST", f"/projects/{P}/jobs/{jid}/schedule", schedule(jid, deps, pod))
        if s2 != 201:
            _, current = call("GET", f"/projects/{P}/jobs/{jid}/schedule")
            version = current.get("version") if isinstance(current, dict) else None
            call("DELETE", f"/projects/{P}/jobs/{jid}/schedule" + (f"?expected_version={version}" if version else ""))
            s2, _ = call("POST", f"/projects/{P}/jobs/{jid}/schedule", schedule(jid, deps, pod))
        print(f"{jid}: job {'registered' if s == 201 else 'updated' if s == 200 else f'kept ({s})'}, schedule {'registered' if s2 == 201 else f'kept ({s2})'}")
    etl_ids = {jid for jid, _, args, _ in JOBS if args[0] == "etl"}
    # The estate's phases wait on the primary cloud's builds: when the
    # primary is a second cloud, an estate job's ETL dependencies are that
    # cloud's suffixed jobs, or the day would never move past phase 3.
    primary_suffix = {env: suf for env, suf in ETL_ALSO}.get(ETL_PRIMARY)
    if primary_suffix and ETL_PRIMARY != ETL_ENVIRONMENT:
        for jid, name, args, deps in JOBS:
            if args[0] != "estate" or not any(d in etl_ids for d in deps):
                continue
            deps2 = [f"{d}-{primary_suffix}" if d in etl_ids else d for d in deps]
            _, current = call("GET", f"/projects/{P}/jobs/{jid}/schedule")
            version = current.get("version") if isinstance(current, dict) else None
            call("DELETE", f"/projects/{P}/jobs/{jid}/schedule" + (f"?expected_version={version}" if version else ""))
            s2, _ = call("POST", f"/projects/{P}/jobs/{jid}/schedule", schedule(jid, deps2))
            print(f"{jid}: waits on {deps2} ({s2})")
    for env_id, suffix in ETL_ALSO:
        print(f"ETL jobs also dispatch to: {env_id} (as *-{suffix})")
        for jid, name, args, deps in JOBS:
            if args[0] != "etl":
                continue
            jid2 = f"{jid}-{suffix}"
            deps2 = [f"{d}-{suffix}" if d in etl_ids else d for d in deps]
            body = {"job_id": jid2, "name": f"{name} — on {env_id}", "job_type": "batch",
                    "launch_spec": {"runtime_type": "SHELL", "target_environment_ref": env_id,
                                    "execution_mode": "LOCAL_POD", "image": "host",
                                    "command": ["/opt/platform-demo/artio-orchestra/run-job-eks.sh"] + args,
                                    "env": {"ARTIO_BIN": "/opt/artio/bin"},
                                    "resources": {"max_concurrent": 1}},
                    "dependencies": deps2, "priority": 0, "retries": 0, "timeout_seconds": 7200,
                    "extra_attributes_base64": "", "enabled": ETL_PRIMARY in ("", env_id)}
            s, _ = call("POST", f"/projects/{P}/jobs", body)
            if s != 201:
                _, current = call("GET", f"/projects/{P}/jobs/{jid2}")
                s, _ = call("PUT", f"/projects/{P}/jobs/{jid2}?expected_version={current['version']}", body)
            s2, _ = call("POST", f"/projects/{P}/jobs/{jid2}/schedule", schedule(jid2, deps2, f"pod-{env_id}"))
            if s2 != 201:
                _, current = call("GET", f"/projects/{P}/jobs/{jid2}/schedule")
                version = current.get("version") if isinstance(current, dict) else None
                call("DELETE", f"/projects/{P}/jobs/{jid2}/schedule" + (f"?expected_version={version}" if version else ""))
                s2, _ = call("POST", f"/projects/{P}/jobs/{jid2}/schedule", schedule(jid2, deps2, f"pod-{env_id}"))
            print(f"{jid2}: job {'registered' if s == 201 else 'updated' if s == 200 else f'kept ({s})'}, schedule {'registered' if s2 == 201 else f'kept ({s2})'}")
    register_reverse()
