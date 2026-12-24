#!/bin/sh
# roles/agent/job.sh: the job it prints for a contract, with the host's files
# in a directory of the test's own and docker stubbed. An incremental contract
# was registered without -incremental, so every run would have read, and
# appended, the whole table again; and registering a job again dropped the
# recovery policy its operator had given it in Orchestra.
#
#   release/estate/test/agent-job-test.sh
#
# Needs sh and python3.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/etc/agent" "$T/etc/contracts" "$T/opt/source/current/etc" "$T/bin"
sed "s|/etc/xogta|$T/etc|g; s|/opt/xogta|$T/opt|g" "$HERE/../roles/agent/job.sh" >"$T/job.sh"
printf '#!/bin/sh\necho "valid" \n' >"$T/bin/docker"; chmod +x "$T/bin/docker"; PATH=$T/bin:$PATH
printf 'IMAGE_DIGEST=sha256:1\nOUT=/srv/out\n' >"$T/etc/agent/agent.env"
printf 'THIS_NAME=src1\nESTATE_NAME=lab\n' >"$T/etc/estate.conf"
printf "ARTIO_VAULT_AUTH_FILE='/etc/xogta/source-secrets/vault-auth'\nXOGTA_WORK_DIR='/srv'\n" >"$T/etc/source.env"
: >"$T/opt/source/current/etc/artio-production.env"; echo 1.0 >"$T/opt/source/current/VERSION"

NONE='{"job":null,"schedule":null}'
fails=0
job() { # job <contract body> [<registered>]: its command, its schedule's time, its environment's names
	printf 'contract: 1\nname: c\n%s\ndestination:\n  table: raw.t\n' "$1" >"$T/etc/contracts/c.yaml"
	printf '%s' "${2:-$NONE}" | sh "$T/job.sh" c me ${3:+"$3"} 2>"$T/err" | sed 1d | python3 -c '
import json, sys
r = json.load(sys.stdin)
spec = r["job"]["launch_spec"]
print("-incremental" in spec["command"], r["schedule"]["time_trigger"]["cron"], ",".join(sorted(spec["env"])), r.get("expected_job_version"))'
}
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
WM='extract:
  # which rows are new
  parallel: 2
  watermark_column: updated_at'
check "a contract with a watermark is an incremental job" "$(job "$WM")" "True 0 0 30 2 * ARTIO_VAULT_AUTH_FILE None"
check "and says so" "$(grep -c 'incremental: each run continues from the last, by updated_at' "$T/err")" 1
check "one without is not" "$(job 'extract:
  parallel: 2')" "False 0 0 30 2 * ARTIO_VAULT_AUTH_FILE None"
check "nor one whose watermark is a comment" "$(job 'extract:
  # watermark_column: updated_at
  parallel: 2')" "False 0 0 30 2 * ARTIO_VAULT_AUTH_FILE None"
check "a job registered again keeps its schedule" "$(job "$WM" '{"job":{"version":4},"schedule":{"version":2,"project_id":"src1","job_id":"c","time_trigger":{"time_zone":"UTC","cron":"0 6 * * *"}}}')" "True 0 6 * * * ARTIO_VAULT_AUTH_FILE 4"
check "but for a new time" "$(job "$WM" '{"job":{"version":4},"schedule":{"version":2,"time_trigger":{"time_zone":"UTC","cron":"0 6 * * *"}}}' '0 7 * * *')" "True 0 7 * * * ARTIO_VAULT_AUTH_FILE 4"

# What an operator set in Orchestra, and what a new edit writes over it.
NOW=$(python3 - <<'PY'
import base64, json
extra = {"artio_orchestra_governance": {"dataset_id": "raw.old", "owner_note": "mine"}, "cost_centre": "42"}
print(json.dumps({"schedule": None, "job": {
    "project_id": "src1", "version": 4, "job_id": "c", "name": "Cards, nightly", "job_type": "batch", "priority": 7,
    "enabled": False, "timeout_seconds": 600, "dependencies": ["b"],
    "recovery_policy": {"restart": True, "escalation_channels": ["ops"]},
    "extra_attributes_base64": base64.b64encode(json.dumps(extra).encode()).decode(),
    "launch_spec": {"runtime_type": "SHELL", "command": ["old"], "args": [], "env": {"MINE": "1"},
                    "resources": {"max_concurrent": 3}}}}))
PY
)
field() { # field <expression over job, spec and extra>
	printf '%s' "$NOW" | sh "$T/job.sh" c me 2>"$T/err" | sed 1d | python3 -c '
import base64, json, sys
job = json.load(sys.stdin)["job"]
spec, extra = job["launch_spec"], json.loads(base64.b64decode(job["extra_attributes_base64"]))
print(eval(sys.argv[1]))' "$1"
}
check "a recovery policy set in Orchestra is kept" "$(field 'job["recovery_policy"]')" "{'restart': True, 'escalation_channels': ['ops']}"
check "and the job's name, time limit, priority, dependencies and being off" \
	"$(field '[job[k] for k in ("name", "timeout_seconds", "priority", "dependencies", "enabled")]')" "['Cards, nightly', 600, 7, ['b'], False]"
check "and its resources" "$(field 'spec["resources"]')" "{'max_concurrent': 3}"
check "and what else it says of itself" "$(field '(extra["cost_centre"], extra["artio_orchestra_governance"]["owner_note"])')" "('42', 'mine')"
check "but the command, the table and the environment are the contract's" \
	"$(field '(spec["command"][1], extra["artio_orchestra_governance"]["dataset_id"], sorted(spec["env"]))')" "('run', 'raw.t', ['ARTIO_VAULT_AUTH_FILE'])"
check "a variable that goes is named" "$(grep -c 'no longer set: MINE' "$T/err")" 1
check "what only the Master writes is not sent back" "$(field '[k for k in ("project_id", "version") if k in job]')" "[]"
[ "$fails" = 0 ] || exit 1
