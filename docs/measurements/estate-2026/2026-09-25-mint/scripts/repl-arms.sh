#!/bin/sh
# Size the synchronous-replication ceiling for parallel minting.
#
# Three custody-side settings, two pipelines of 2M rows each. Runs are
# synchronous — an earlier version launched them over ssh with setsid/nohup and
# the ssh channel still would not close, so the measurement window sampled an
# idle box. Small slices make a blocking run cheap enough not to need that.
#
#   on            wait for the standby's fsync (what the estate runs)
#   remote_write  wait for the standby's OS write; permitted by replication.go
#   local + gate off   unsafe upper bound, measurement only, slices discarded
set -eu
CU=10.0.0.10; KR=10.0.0.11
H=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)

arm() {
	label=$1; first=$2
	busy=$(ssh -n -o ConnectTimeout=10 b1 'docker ps -q | wc -l' | tr -d ' ')
	[ "${busy:-0}" = "0" ] || { echo "  REFUSING $label: $busy containers already running"; return 1; }
	ssh -n -o ConnectTimeout=600 b1 "cd /opt/xogta/solo && DECODE_WORKERS=56 sh run-mint.sh $label $CU $KR $first 2" 2>&1 | grep -E "^$label|commits:" | sed 's/^/  /'
	ssh -n -o ConnectTimeout=20 b1 'docker ps -q | xargs -r docker kill >/dev/null 2>&1; sleep 2; docker ps -q | xargs -r docker rm -f >/dev/null 2>&1; exit 0'
}

echo "### arm 1: synchronous_commit = on (what the estate runs)"
arm repl-on 96
echo "### arm 2: synchronous_commit = remote_write (permitted by the design)"
sh "$H/nosync-test.sh" remote_write | tail -2
arm repl-rw 98
echo "### arm 3: synchronous_commit = local, gate disabled (UNSAFE, measurement only)"
sh "$H/nosync-test.sh" off | tail -2
arm repl-off 100
echo "### restoring synchronous_commit = on and the replication gate"
sh "$H/nosync-test.sh" on | tail -3
