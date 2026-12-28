#!/bin/sh
# estate.sh install over an estate with an Agent from before v1.7.0: Orchestra's host is not touched while such an Agent has a job at work, as the upgrade
# would have it run twice. Two Agents' hosts, with ssh and each host's docker stubbed; what runs on a host is lib.sh's own, given by estate.sh.
# How real containers look to that is in agent-stop-test.sh.
#
#   release/estate/test/agent-upgrade-test.sh
#
# Needs sh and openssl.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d); trap 'rm -r "${T:?}"' EXIT
cd "$T"
estate() { sh "$HERE/../estate.sh" "$@"; }
cat >estate.inventory <<'INV'
ESTATE_NAME=lab
VERSION=1.0.0
TRANSPORT=vlan
HOSTS="
tgt   target        203.0.113.11  10.0.0.11
src-1 source,agent  203.0.113.13  10.0.0.13
src-2 source,agent  203.0.113.14  10.0.0.14
or    orchestra     203.0.113.15  10.0.0.15
"
INV
mkdir bin hostbin h13 h14
# Each host: "early", "new" or nothing for its Agent, its jobs, and "silent", "no-docker" or "ended" for what can go wrong.
cat >bin/ssh <<'STUB'
#!/bin/sh
for a in "$@"; do last=$a; case $a in root@203.0.113.* ) h=${a#root@203.0.113.} ;; esac; done
case $last in
	"sh -s" ) echo "asked $h" >>"$FAKE/log"; [ ! -e "$FAKE/h$h/silent" ] || { echo "ssh: connect to host 203.0.113.$h port 22: No route to host" >&2; exit 255; }
		HOST_DIR="$FAKE/h$h" PATH="$FAKE/hostbin:$PATH" sh -s; exit ;;
	*"install.sh --role "* ) r=${last#*--role }; r=${r%% *}; echo "installed $h $r" >>"$FAKE/log"; [ "$r" != "$(cat "$FAKE/begins-at" 2>/dev/null)" ] || echo "early orders" >"$FAKE/h13/agent"; exit 0 ;;
	* ) cat >/dev/null 2>&1 </dev/null; exit 0 ;;
esac
STUB
cat >hostbin/docker <<'STUB'
#!/bin/sh
[ ! -e "$HOST_DIR/no-docker" ] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
read -r is jobs <"$HOST_DIR/agent" 2>/dev/null || exit 0
case $1 in
	ps ) [ -z "$is" ] || echo 0a1b2c ;;
	container )
		[ ! -e "$HOST_DIR/restarts" ] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
		echo PATH=/usr/bin; [ "$is" != new ] || echo ARTIO_ORCHESTRA_STOP_LIMIT_SECONDS=600 ;;
	top )
		[ ! -e "$HOST_DIR/ended" ] || { : >"$HOST_DIR/agent"; echo "Error response from daemon: container 0a1b2c is not running" >&2; exit 1; }
		[ ! -e "$HOST_DIR/odd" ] || { printf 'PID PPID COMMAND\n5 1 something else\n'; exit; }
		echo "PID PPID COMMAND"; echo "100 1 python -m artio_orchestra_agent"; n=101
		for j in $jobs; do echo "$n 100 /opt/xogta/source/current/bin/artio-run run /etc/xogta/contracts/$j.yaml -state /x"; n=$((n + 1)); done ;;
esac
STUB
# systemd starts the Agent again after a few looks, when it is "between" two starts, or never does.
cat >hostbin/systemctl <<'STUB'
#!/bin/sh
case "$1 $2" in "stop xogta-orchestra-agent" ) rm "$HOST_DIR/between"; exit ;; esac
[ ! -e "$HOST_DIR/mute" ] || exit 1
[ -e "$HOST_DIR/between" ] || { echo inactive; exit 3; }
echo x >>"$HOST_DIR/between"; [ "$(grep -c x "$HOST_DIR/between")" -lt 3 ] || [ ! -e "$HOST_DIR/then" ] || { mv "$HOST_DIR/then" "$HOST_DIR/agent"; rm "$HOST_DIR/between"; }
[ ! -e "$HOST_DIR/active" ] || { echo active; exit; }
echo activating; exit 3
STUB
printf '#!/bin/sh\nexit 0\n' | tee bin/ssh-keyscan >hostbin/sleep; chmod +x bin/* hostbin/*
export FAKE="$T" HOME="$T"
estate init >out 2>&1 || { cat out; exit 1; }
PATH="$T/bin:$PATH"; export PATH
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; { tail -n 6 out; cat log; } | sed 's/^/     /' | cut -c1-300; fails=$((fails + 1)); }
has() { : >"h$1/agent"; rm -f "h$1/silent" "h$1/no-docker" "h$1/ended" "h$1/odd" "h$1/restarts" "h$1/between" "h$1/then" "h$1/active" "h$1/mute"; echo "$2" >"h$1/agent"; }
goes() { : >log; estate install >out 2>&1; }
installed() { grep '^installed' log | paste -sd, - || true; }
# stops <what> <why> [<what was installed>]
stops() { if goes; then bad "$1: it went through"; elif [ "$(installed)" = "${3:-}" ] && grep -q "$2" out; then ok "$1"; else bad "$1: installed '$(installed)'"; fi; }

has 13 "early orders cards"; has 14 "new parts"
stops "an early Agent has jobs at work: nothing is installed, and they are named" "a job is at work: cards, orders on src-1[.] .*second time from its start.* Nothing has been installed[.] Run sh estate.sh pause, again until none runs"
grep -q "parts" out && bad "a job of a later Agent is named" || ok "  one of a later Agent is not in the way, which lets its job end by itself"
ONLY=or; export ONLY; stops "  the same with ONLY on Orchestra's host" "a job is at work: cards, orders on src-1"
ONLY=tgt; goes && [ "$(installed)" = "installed 11 target" ] && ! grep -q asked log && ok "  an install without Orchestra's host does not ask" || bad "ONLY on another host"
unset ONLY
has 14 "early parts"; stops "jobs on both hosts are named" "cards, orders on src-1; parts on src-2"
has 13 ""; has 14 "early"; : >h14/silent
stops "an Agent's host that does not answer is not one without a job" "src-2, which has an Agent, does not say whether a job runs there: .*No route to host. Nothing has been installed"
has 14 "early"; : >h14/no-docker; stops "  nor is one whose Docker does not answer" "src-2, .*Cannot connect to the Docker daemon. Nothing has been installed"
has 14 "early"; : >h14/odd; stops "  nor one in whose container no Agent is seen" "src-2, .*no Agent is seen in it. Nothing has been installed"
has 14 "early parts"; : >h14/restarts; stops "  nor one whose container Docker lists and does not describe" "src-2, .*Cannot connect to the Docker daemon. Nothing has been installed"
has 14 ""; : >h14/between; echo "early parts" >h14/then; stops "an Agent that systemd is about to start again is waited for, and has its job again" "parts on src-2"
has 14 ""; : >h14/between; : >h14/active; echo "early parts" >h14/then; stops "  also when systemd has begun and its container is not there yet" "parts on src-2"
has 14 ""; : >h14/mute; stops "a systemd that says nothing is no answer" "src-2, .*systemd says of it: nothing[.]"
has 14 ""; : >h14/between; stops "one that is starting all the time and is never seen is not one without a job" "src-2, .*systemd says of it: activating[.] When it cannot start, run on that host: systemctl stop xogta-orchestra-agent[.]"
# shellcheck disable=SC2046 # its words
HOST_DIR="$T/h14" "$T/hostbin/systemctl" $(sed -n 's/.*run on that host: systemctl \([a-z -]*\)[.].*/\1/p' out)
goes && [ "$(grep -c '^installed' log)" = 6 ] && ok "  and once it is stopped as that says, the install goes through" || bad "an Agent that was stopped"
has 14 "early ????"; stops "a job whose name cannot be shown is a job" "a job is at work: one whose name cannot be shown on src-2"
has 14 "early $(printf '\346\263\250\346\226\207')"; stops "  also in other letters" "a job is at work: one whose name cannot be shown on src-2"
has 13 ""; has 14 "early"
goes && [ "$(grep -c '^installed' log)" = 6 ] && grep -q "no job is at work on src-2. .*unless you have paused the jobs, .*estate.sh pause, before the install, prevents that" out && ok "an early Agent without a job: it goes through, and says what the pause is for" || bad "no job"
has 14 "early parts"; : >h14/ended; goes && [ "$(grep -c '^installed' log)" = 6 ] && ok "a container that ends at that moment is asked for again" || bad "a container that ends"
has 13 "new orders"; has 14 "new"; goes && [ "$(grep -c '^installed' log)" = 6 ] && ! grep -q "estate.sh pause, before" out && ok "later Agents, also with a job at work: it goes through" || bad "later Agents"
# One that begins while the hosts before Orchestra's are installed.
has 13 "early"; has 14 ""; echo target >begins-at
stops "a job that began since: Orchestra's host is not touched, and it says what is installed" "orders on src-1[.] .*Orchestra and the Agents are as they were; the hosts that came before them are installed" "installed 11 target"
grep -q "Nothing has been installed" out && bad "  it says that nothing was installed" || ok "  and not that nothing was"
[ "$fails" = 0 ]
