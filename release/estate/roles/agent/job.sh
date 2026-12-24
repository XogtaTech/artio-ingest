#!/bin/sh
# Print the Orchestra job that runs one of this host's contracts, with its
# schedule, as the Master's registration API takes the pair. "estate.sh job"
# puts the contract in place, runs this and registers what it prints: on the
# first line the dataset the contract writes, on the second the pair.
#
#   job.sh <contract name> <who asks> [cron] <the registration there is now
#
# The contract is validated first, by artio-run in the Agent's container, so
# what cannot run there is refused here. The job's environment is source.env's
# (endpoints and the names of files, no secret) and its evidence names the
# contract by digest. A contract that names an extract.watermark_column is an
# incremental load: each run continues from the last, and the first reads
# everything. What this writes is the command, the image, the environment and
# the evidence's account of itself. The rest of a job already registered is
# kept (its recovery policy, time limit, resources, whether it is enabled), and
# so is its schedule, but for its time when a cron line (UTC) is given; a first
# one runs only when asked.
set -eu
usage="usage: job.sh <contract name> <who asks> [cron]"
name=${1:?$usage} who=${2:?$usage} cron=${3:-}
# shellcheck disable=SC1091 # the agent role writes it on the host
. /etc/xogta/agent/agent.env
# shellcheck disable=SC1091 # estate.sh writes it on the host
. /etc/xogta/estate.conf
contract=/etc/xogta/contracts/$name.yaml
bin=/opt/xogta/source/current/bin
catalogs=/etc/xogta/contracts/catalogs.json
[ -e "$catalogs" ] || catalogs=""
docker exec -e ARTIO_CATALOGS_FILE="$catalogs" xogta-orchestra-agent "$bin/artio-run" validate "$contract" >&2
python3 - "$name" "$who" "$contract" "$bin" "$OUT" "$IMAGE_DIGEST" "$THIS_NAME" "$(cat /opt/xogta/source/current/VERSION)" "$cron" "$ESTATE_NAME" "$(cat)" "$catalogs" <<'PY'
import base64, hashlib, json, re, shlex, sys, uuid

name, who, contract, binaries, out, digest, host, version, cron, estate, registered, catalogs = sys.argv[1:]
registered = json.loads(registered)
text = open(contract, encoding="utf-8").read()
# The destination table, as the contract's own block names it.
block = re.search(r"^destination:[ \t]*\n((?:[ \t]+.*\n|\s*\n)*)", text + "\n", re.M)
table = block and re.search(r"^\s+table:\s*[\"']?([^\"'\s#]+)", block.group(1), re.M)
if not table:
    sys.exit("error: %s has no destination.table" % contract)
block = re.search(r"^extract:[ \t]*\n((?:[ \t]+.*\n|\s*\n)*)", text + "\n", re.M)
watermark = block and re.search(r"^\s+watermark_column:\s*[\"']?([^\"'\s#]+)", block.group(1), re.M)
if watermark:
    print("  incremental: each run continues from the last, by " + watermark.group(1), file=sys.stderr)
env = {}
for path in ("/etc/xogta/source.env", "/opt/xogta/source/current/etc/artio-production.env"):
    for line in open(path, encoding="utf-8"):
        found = re.match(r"([A-Z][A-Z0-9_]*)=(.*)$", line.strip())
        if found and not found.group(1).startswith("XOGTA_"):
            env[found.group(1)] = "".join(shlex.split(found.group(2)))
if catalogs:
    env["ARTIO_CATALOGS_FILE"] = catalogs
governance = {
    "dataset_id": table.group(1),
    "identity_audit_handle": who,
    "component_version": "artio-ingest/" + version,
    "container_image_digest": digest,
    "definition_version": "sha256:" + hashlib.sha256(text.encode()).hexdigest(),
}
# What is registered now, kept but for what is written over it below. A new job
# starts from the first three settings.
now = registered["job"] or {}
job = {"name": "%s on %s" % (name, host), "job_type": "batch", "timeout_seconds": 21600}
job.update({k: v for k, v in now.items() if k not in ("project_id", "version", "retries")})
spec = dict({"resources": {"max_concurrent": 1}}, **now.get("launch_spec", {}))
dropped = sorted(set(spec.get("env") or {}) - set(env))
if dropped:
    print("  the job's environment is source.env's; no longer set: " + ", ".join(dropped), file=sys.stderr)
spec.update({
    "runtime_type": "SHELL",
    "target_environment_ref": host,
    "execution_mode": "LOCAL_POD",
    "image": "host",
    "command": [binaries + "/artio-run", "run", contract, "-state", out + "/state", "-bin-dir", binaries]
    + (["-incremental"] if watermark else []),
    "env": env,
})
try:
    extra = json.loads(base64.b64decode(now.get("extra_attributes_base64") or "e30="))
except ValueError:
    extra = {}
if not isinstance(extra, dict):
    extra = {}
described = extra.get("artio_orchestra_governance")
extra["artio_orchestra_governance"] = dict(described if isinstance(described, dict) else {}, **governance)
job.update({
    "job_id": name,
    "launch_spec": spec,
    "extra_attributes_base64": base64.b64encode(json.dumps(extra).encode()).decode(),
})
# The Master takes evidence only about a dataset it knows. Whoever registers the
# job answers for a new one, until its entry in Orchestra says otherwise.
print(json.dumps({"dataset_id": table.group(1), "tenant_id": estate, "name": table.group(1),
                  "owner_id": who, "steward_id": who, "lifecycle_state": "ACTIVE"}))
answer = {"registration_id": str(uuid.uuid4()), "job": job}
if registered["job"]:
    answer["expected_job_version"] = registered["job"]["version"]
schedule = registered["schedule"]
if schedule:
    answer["expected_schedule_version"] = schedule["version"]
    schedule = {k: v for k, v in schedule.items() if k not in ("project_id", "job_id", "version")}
else:
    # A date that never comes: the Master wants a schedule before it takes
    # "run now", and this one never fires.
    schedule = {"tenant_id": estate, "child_airflow_ref": "none", "environment_name": estate,
                "time_trigger": {"time_zone": "UTC", "cron": "0 0 30 2 *"}}
if cron:
    schedule["time_trigger"] = {"time_zone": "UTC", "cron": cron}
answer["schedule"] = schedule
json.dump(answer, sys.stdout)
PY
