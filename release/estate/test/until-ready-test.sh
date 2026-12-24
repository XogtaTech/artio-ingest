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
