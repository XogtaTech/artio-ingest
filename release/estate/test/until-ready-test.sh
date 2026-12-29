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
# The Master's image is brought here before anything that runs is touched.
R="$HERE/../roles/orchestra/setup.sh"; I=$(mktemp -d)
[ "$(grep -n '^image_here "' "$R" | cut -d: -f1)" -lt "$(grep -n '^helm upgrade' "$R" | head -n 1 | cut -d: -f1)" ] || { echo "FAIL the image is asked for after a chart was changed"; exit 1; }
sed -n '/^image_here() {/,/^}/p' "$R" >"$I/part"; [ "$(wc -l <"$I/part")" -gt 10 ] || { echo "FAIL image_here is gone"; exit 1; }
image() { # image <pull secret> <what the pod says, a line for each time>
	printf '%s\n' "$2" >"$I/says"; : >"$I/asked"
	# shellcheck disable=SC2034,SC2154 # read and set by image_here
	(pull_secret=$1 IMAGE_PAUSE=0 IMAGE_TRIES=20; export IMAGE_PAUSE IMAGE_TRIES
		kc() { echo "$*" >>"$I/asked"; case $1 in get ) sed -n 1p "$I/says"; [ "$(wc -l <"$I/says")" -lt 2 ] || { sed 1d "$I/says" >"$I/s"; mv "$I/s" "$I/says"; } ;; esac; }
		. "$I/part"; image_here "ghcr.io/x/master:1" && echo here || echo "not here: $ih_wait $ih_why") >"$I/out" 2>&1
	cat "$I/out"
}
[ "$(image ghcr "$(printf 'Pending||||\nPending||ContainerCreating||\nPending|sha256:1|CrashLoopBackOff||')")" = here ] && grep -q '"imagePullSecrets":\[{"name":"ghcr"}\]' "$I/asked" && [ "$(tail -n 1 "$I/asked" | cut -d' ' -f1)" = delete ] || { echo "FAIL an image that is there: $(cat "$I/out" "$I/asked")"; exit 1; }
[ "$(image "" "$(printf 'Pending||ErrImagePull|a moment|\nPending||ImagePullBackOff|a moment|\nSucceeded|sha256:1|||')")" = here ] && grep -q '"imagePullSecrets":\[\]' "$I/asked" || { echo "FAIL an image that comes at the second try: $(cat "$I/out")"; exit 1; }
[ "$(image "" 'Pending||ImagePullBackOff|no route to ghcr.io|')" = "not here: no no route to ghcr.io" ] || { echo "FAIL an image that cannot be had: $(cat "$I/out")"; exit 1; }
# A pod that does not get as far says nothing of the image.
[ "$(image "" 'Pending||||0/1 nodes are available: 1 node(s) had untolerated taint {node.kubernetes.io/disk-pressure: }.')" = "not here: yes 0/1 nodes are available: 1 node(s) had untolerated taint {node.kubernetes.io/disk-pressure: }." ] || { echo "FAIL a pod that finds no node: $(cat "$I/out")"; exit 1; }
[ "$(image "" 'Pending||ContainerCreating||')" = "not here: yes ContainerCreating " ] || { echo "FAIL a pod that does not start: $(cat "$I/out")"; exit 1; }
grep -A3 '^image_here "' "$R" | grep -q '/opt/xogta/images' || { echo "FAIL it does not say where else the image can come from"; exit 1; }
rm -r "$I"; echo "ok   the image is brought here before the running Master is touched, and why it cannot be is said"
# On a new host the namespace's account comes some moments after the namespace.
account() ( # account <at which look it is there>
	# shellcheck disable=SC2034 # read by account_here
	at=$1 s=0 ACCOUNT_TRIES=5 ARTIO_ORCHESTRA_NS=orch
	eval "$(sed -n '/^account_here() {$/,/^}$/p' "$R")"
	sleep() { s=$((s + 1)); }; fail() { echo "error: $*"; exit 1; }
	kc() { [ "$*" = "get serviceaccount default" ] || return 1; [ "$s" -ge "$at" ] || { echo 'Error from server (NotFound): serviceaccounts "default" not found' >&2; return 1; }; }
	account_here; echo "there after $s"
)
[ "$(account 3)" = "there after 3" ] && account 9 | grep -q 'no service account "default" after 5 seconds.*NotFound' || { echo "FAIL the wait for a namespace's account: $(account 3), $(account 9)"; exit 1; }
[ "$(grep -n '^account_here$' "$R" | cut -d: -f1)" -lt "$(grep -n '^image_here "' "$R" | cut -d: -f1)" ] || { echo "FAIL a pod is asked for before the namespace has its account"; exit 1; }
echo "ok   the first pod waits until its namespace has its account"
# custody's tokenize ends when the standby is not in sync at its start, and is tried again at once when that is, here for one second alone, and not before.
(
	# shellcheck disable=SC2034 # read by tokenize_comes
	THIS_BIND_IP=h PG_PORT=1 CONF=/c s=0 up=no log=""
	eval "$(sed -n '/^tokenize_comes() {$/,/^}$/p' "$HERE/../roles/custody/setup.sh")"
	sleep() { s=$((s + 1)); }
	curl() { [ "$up" = no ] || printf 200; }
	local_db() { [ "$s" != 3 ] || echo "standby1: streaming, sync IN SYNC"; }
	systemctl() { case $1 in is-active ) [ "$up" = yes ] && echo active || echo activating ;; restart ) log="$log$s:$2,$3"; [ "$s" != 3 ] || echo up >"$T_UP" ;; esac; }
	T_UP=$(mktemp); curl() { ! grep -q up "$T_UP" || printf 200; }
	tokenize_comes
	rm -f "$T_UP"; [ "$log/$s" = "3:xogta-tok-tokenize.service,xogta-tok-gateway.service/4" ] || { echo "FAIL tokenize and a standby that is in sync for a second: $log/$s"; exit 1; }
) || exit 1
grep -q '^tokenize_comes$' "$HERE/../roles/custody/setup.sh" || { echo "FAIL the custody role does not wait for tokenize"; exit 1; }
# The same right after the step that can start Postgres again, before anything else of the install.
R="$HERE/../roles/custody/setup.sh"; at=$(grep -n '^\[ .*xogta-tok-tokenize.service.* activating \].*systemctl restart xogta-tok-tokenize.service' "$R" | cut -d: -f1)
[ -n "$at" ] && [ "$at" -gt "$(grep -n 'pg_wait_sync "$PG_PORT"' "$R" | tail -n 1 | cut -d: -f1)" ] && [ "$at" -lt "$(grep -n '^step "schema and shards"' "$R" | cut -d: -f1)" ] || { echo "FAIL tokenize waits for systemd after Postgres was started again"; exit 1; }
for is in activating active inactive; do
	did=$(systemctl() { if [ "$1" = is-active ]; then echo $is; else echo "$1 $2" >&2; fi; }; eval "$(sed -n "${at}p" "$R")" 2>&1) || { echo "FAIL the role ends when tokenize is $is"; exit 1; }
	[ "$is/$did" = "activating/restart xogta-tok-tokenize.service" ] || [ "$is/$did" = "$is/" ] && [ "$is/$did" != activating/ ] || { echo "FAIL tokenize that is $is: $did"; exit 1; }
done
echo "ok   custody's tokenize is started again as soon as the standby is in sync"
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
