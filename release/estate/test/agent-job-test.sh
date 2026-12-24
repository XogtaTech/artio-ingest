#!/bin/sh
# roles/agent/job.sh: the job it prints for a contract, with the host's files
# in a directory of the test's own and docker stubbed. An incremental contract
# was registered without -incremental, so every run would have read, and
# appended, the whole table again.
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
[ "$fails" = 0 ] || exit 1
