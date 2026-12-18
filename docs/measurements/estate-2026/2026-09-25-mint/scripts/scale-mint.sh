#!/bin/sh
# Scale parallel minting by making each transaction carry more rows.
#
# Custody commits per partition inside a batch, so a request of 128 values
# spread over 64 partitions becomes ~112 commits — and under
# synchronous_commit=on every one waits for the standby. Bigger requests
# amortise those partition commits over far more rows.
#
#   128 values/request -> 875 commits per 1k rows
#
# keyring concurrency is capped because vaultBudget gives 448 per pipeline and
# two pipelines then exceed keyvaultd's 600-connection pool, which deadlocks it
# outright (599 idle-in-transaction). The rule is pool > 2x concurrency.
set -eu
CU=10.0.0.10; KR=10.0.0.11
KRC=${KRC:-128}

idle() { ssh -n -o ConnectTimeout=20 b1 'docker ps -q | xargs -r docker kill >/dev/null 2>&1; sleep 2; docker ps -q | xargs -r docker rm -f >/dev/null 2>&1; exit 0'; }

run() {
	label=$1; first=$2; mpr=$3
	busy=$(ssh -n -o ConnectTimeout=10 b1 'docker ps -q | wc -l' | tr -d ' ')
	[ "${busy:-0}" = "0" ] || { echo "  REFUSING $label: $busy containers running"; return 1; }
	printf '  %-18s ' "mpr=$mpr"
	ssh -n -o ConnectTimeout=900 b1 "cd /opt/xogta/solo && MIN_PER_REQUEST=$mpr DECODE_WORKERS=56 sh run-mint.sh $label $CU $KR $first 2 -keyring-concurrency $KRC" 2>&1 |
	  grep -E "^$label|commits:" | sed 's/^  *//' | tr '\n' ' ' | sed 's/$/\n/'
	idle
}

echo "### request size sweep, n=2 pipelines, 2M rows each"
run scale-128  110 128
run scale-2k   112 2048
run scale-8k   114 8192
