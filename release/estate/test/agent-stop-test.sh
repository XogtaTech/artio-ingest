#!/bin/sh
# roles/agent/setup.sh: how an Agent that is replaced, stopped or started again treats the jobs that run. With real containers, by the lines of the role: an
# Agent from v1.7.0 on lets its jobs end when it gets the signal, and one before does not. Its stand-in here does as the one or the other, and its job is a
# program of its own, as a load is.
#
#   release/estate/test/agent-stop-test.sh
#
# Needs Docker. What systemd makes of the unit is looked at with "systemd-analyze verify"; its times are compared here.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$HERE/cut.sh"
ROLE=$HERE/../roles/agent/setup.sh
N=agent-stop-test-$$ T=$(mktemp -d)
trap 'docker rm -f -v "$N" "$N-look" >/dev/null 2>&1; docker volume rm "$N" >/dev/null 2>&1; docker rmi -f "$N" >/dev/null 2>&1; rm -rf "$T"' EXIT
fails=0; ok() { echo "ok   $1"; }; bad() { echo "FAIL $1"; tail -n 6 "$T/out" | sed 's/^/     /'; fails=$((fails + 1)); }
docker build -q -t "$N" - >/dev/null <<'X'
FROM python:3.11-slim
RUN mkdir -p /app/artio_orchestra_agent /opt/xogta/source/current/bin /out && printf '#!/bin/sh\nn=0; while [ $n -lt "${LASTS:-6}" ]; do sleep 1; n=$((n + 1)); done; echo ended >>/out/said\n' >/opt/xogta/source/current/bin/artio-run && chmod +x /opt/xogta/source/current/bin/artio-run && printf '%s\n' \
  'import os, signal, subprocess, sys, time' \
  'job = subprocess.Popen(["/opt/xogta/source/current/bin/artio-run", "run", "/etc/xogta/contracts/orders.yaml", "-state", "/out"], start_new_session=True)' \
  'asked = []' \
  'def stop(*_): asked.append(1); (len(asked) > 1 or os.environ.get("OLD")) and (job.kill(), sys.exit(1))' \
  'signal.signal(signal.SIGTERM, stop)' \
  'while not asked: time.sleep(0.1)' \
  'job.wait(timeout=float(os.environ.get("ARTIO_ORCHESTRA_STOP_LIMIT_SECONDS", 60)))' >/app/artio_orchestra_agent/__main__.py
WORKDIR /app
CMD ["python", "-m", "artio_orchestra_agent"]
X
docker volume create "$N" >/dev/null
said() { docker run --rm --name "$N-look" -v "$N:/out" "$N" sh -c 'cat /out/said 2>/dev/null; rm -f /out/said'; }
begins() { docker run --rm --name "$N" --log-driver none -v "$N:/out" -e "LASTS=${LASTS:-6}" -e "${OLD:+NOT_}ARTIO_ORCHESTRA_STOP_LIMIT_SECONDS=60" -e "OLD=${OLD:-}" "$N" >/dev/null 2>&1 & client=$!; n=0; until docker top "$N" -eo pid,args 2>/dev/null | grep -q artio-run || [ $n -gt 100 ]; do n=$((n + 1)); sleep 0.1; done; }
here() { docker container inspect "$N" >/dev/null 2>&1; }
gone() { g=0; while here; do g=$((g + 1)); [ $g -lt 50 ] || return 1; sleep 0.2; done; } # Docker removes it a moment after it has ended

# ---- the unit's own lines, for this container
STOP_LIMIT=$(sed -n 's/^STOP_LIMIT=\([0-9]*\)$/\1/p' "$ROLE")
{ echo "STOP_LIMIT=$STOP_LIMIT; cat <<UNIT"; sed -n '/^install_unit xogta-orchestra-agent.service <<UNIT$/,/^UNIT$/p' "$ROLE" | sed 1d; } | sh >"$T/unit"
lines() { sed -n "s/^$1=-*//p" "$T/unit" | sed "s/xogta-orchestra-agent/$N/; s#/usr/bin/docker#docker#"; }
[ "$(lines ExecStartPre | wc -l)" -eq 2 ] && [ -n "$(lines ExecStop)" ] || bad "the unit's lines are not where the test looks"
docker_waits=$(lines ExecStop | sed -n 's/.* -t \([0-9]*\) .*/\1/p') stops=$(sed -n 's/^TimeoutStopSec=//p' "$T/unit") starts=$(sed -n 's/^TimeoutStartSec=//p' "$T/unit")
[ "$STOP_LIMIT" -lt "$docker_waits" ] && [ "$docker_waits" -lt "$stops" ] && [ "$docker_waits" -lt "$starts" ] && ok "the Agent has $STOP_LIMIT s for its jobs, Docker waits $docker_waits, and systemd $stops at a stop and $starts at a start" || bad "the times: $STOP_LIMIT, $docker_waits, $stops, $starts"
! grep -q '^KillMode' "$T/unit" && ok "  and systemd is told nothing of the container's processes" || bad "KillMode"
if command -v systemd-analyze >/dev/null 2>&1; then cp "$T/unit" "$T/xogta-orchestra-agent.service"; systemd-analyze verify "$T/xogta-orchestra-agent.service" >"$T/out" 2>&1 || true; ! grep "xogta-orchestra-agent.service:" "$T/out" && ok "  systemd takes it" || bad "systemd and the unit"; else echo "NOT TESTED: no systemd-analyze here"; fi

begins; sh -c "$(lines ExecStop)" >"$T/out" 2>&1 || true; wait $client || true
[ "$(said)" = ended ] && gone && ok "a stop lets the job end" || bad "a stop ends the job"
begins; kill -9 $client; wait $client 2>/dev/null || true; here || bad "the test: the container ended with its client"
lines ExecStartPre >"$T/pre"; sh "$T/pre" >"$T/out" 2>&1 || true; [ "$(said)" = ended ] && gone && ok "a start after the client was killed lets the job of the container that stayed end first" || bad "a start after the client was killed"
LASTS=1; gone; begins; here && ok "  and then a new one starts" || bad "a new one"; sh -c "$(lines ExecStop)" >/dev/null 2>&1; wait $client || true; said >/dev/null; LASTS=6

# ---- an install over an earlier Agent
{ sed -n '/^agent_jobs() {$/,/^}$/p; /^agent_early() {$/,/^}$/p; /^agent_says() {$/,/^}$/p; /^agent_idle() {$/,/^}$/p' "$HERE/../lib.sh"; echo 'agent_idle && echo went on'; } >"$T/idle.sh"
idle() { { echo "AGENT=$N STOP_LIMIT=$1; say() { echo \"\$*\"; }; fail() { echo \"error: \$*\"; exit 1; }"; cat "$T/idle.sh"; } >"$T/run.sh"; shift; sh "$T/run.sh" "$@" >"$T/out" 2>&1; }
idle 600 && ok "no Agent runs: an install goes on" || bad "no Agent"
OLD=yes; begins; docker exec -d "$N" sleep 30
idle 600 && [ "$(grep -c "waiting for a job to end before its Agent is replaced: orders$" "$T/out")" -ge 1 ] && [ "$(said)" = ended ] && ok "over an Agent before v1.7.0 it waits for the job, and names it" || bad "over an earlier Agent"
docker rm -f "$N" >/dev/null 2>&1 || true; wait $client || true
LASTS=60; begins; idle 5 && bad "it stopped an earlier Agent with a job at work" || { grep -q "still running, or a new one began: orders. .*It goes on. .*estate.sh pause" "$T/out" && here && [ -z "$(said)" ] && ok "  not for ever: then it refuses, and says to pause" || bad "a refusal over an earlier Agent"; }
docker rm -f "$N" >/dev/null 2>&1 || true; wait $client || true
OLD=""; gone; begins; idle 5 && ok "  one from v1.7.0 on waits for its jobs itself" || bad "over a newer Agent"
docker rm -f "$N" >/dev/null 2>&1 || true; wait $client || true
gone; docker run -d --rm --name "$N" "$N" sh -c 'sleep 60; true' >/dev/null; idle 5 && bad "a container in which no Agent is seen was taken for one without a job" || { grep -q "could not be told" "$T/out" && ok "  and one in which no Agent is seen is not taken for one without a job" || bad "no Agent in it"; }
[ "$fails" = 0 ]
