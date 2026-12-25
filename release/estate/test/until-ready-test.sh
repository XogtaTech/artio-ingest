#!/bin/sh
# until_ready (lib.sh): a "kubectl wait" that fails because an old pod went
# away is asked again; one that never succeeds fails when the time is up.
#
#   release/estate/test/until-ready-test.sh
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is found at run time from this script's directory; CI lints without -x
. "$HERE/../lib.sh"
# shellcheck disable=SC2034 # until_ready, in lib.sh, reads it
UNTIL_READY_PAUSE=0
n=0
gone_once() { n=$((n + 1)); [ "$n" -gt 1 ]; }
never() { sleep 1; return 1; }
until_ready 30 gone_once wait || { echo "FAIL a pod that went away failed the wait"; exit 1; }
[ "$n" = 2 ] || { echo "FAIL asked $n times, want 2"; exit 1; }
echo "ok   a pod that goes away is not a failure"
# The gone pod it was still waiting for: that ask must end long before the
# time is up, or there is none left to ask again.
asked() { t=${2#--timeout=}; t=${t%s}; [ "$t" -le 30 ]; }
until_ready 600 asked wait || { echo "FAIL one ask was given all the time there is"; exit 1; }
echo "ok   one ask does not take all the time"
if until_ready 2 never wait; then echo "FAIL never ready, reported ready"; exit 1; fi
echo "ok   pods that never become ready still fail"
grep -q 'until_ready "$2" kc wait' "$HERE/../roles/orchestra/setup.sh" || { echo "FAIL the orchestra role does not use it"; exit 1; }
echo "ok   the orchestra role waits with it"
# An evicted pod stays listed for good.
grep -q 'kc wait .*--field-selector=status.phase!=Failed' "$HERE/../roles/orchestra/setup.sh" || { echo "FAIL the orchestra role waits for pods that k3s has ended"; exit 1; }
echo "ok   and not for a pod that k3s has ended"
# What "estate.sh status" says of them.
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir "$T/bin"; cd "$T"
printf 'ESTATE_NAME=lab\nVERSION=1\nTRANSPORT=vlan\nHOSTS="\nor orchestra 203.0.113.1 10.0.0.1\n"\n' >estate.inventory
printf '#!/bin/sh\ncase $* in *k3s* ) shift 3; sh -c "$*" ;; esac\n' >bin/ssh
printf '#!/bin/sh\ncat "%s/pods"\n' "$T" >bin/k3s; printf '#!/bin/sh\nprintf 200\n' >bin/curl; chmod +x bin/*; PATH=$T/bin:$PATH
printf 'm-1 Failed  \nm-2 Failed False 33, \nm-3 Running True 0, 0, \n' >pods; sh "$HERE/../estate.sh" status >out 2>&1
[ "$(grep -c 'NOT HEALTHY' out) $(grep -c '^  2 pod(s) that k3s ended' out) $(grep -c 'pod m-3 Running ready=True restarts=0$' out)" = "0 1 1" ] || { echo "FAIL status, of pods that were replaced:"; cat out; exit 1; }
printf 'm-1 Failed  \n' >pods; sh "$HERE/../estate.sh" status >out 2>&1
grep -q 'no pod is running or starting  <- NOT HEALTHY' out || { echo "FAIL status, when none runs:"; cat out; exit 1; }
echo "ok   status counts them, and says so when nothing took their place"
