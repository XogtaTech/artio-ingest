#!/bin/sh
# Does parallel minting scale once commits are cheap?
#
# At 128 values per request custody committed 879 times per 1,000 rows and
# n=1 and n=2 were identical — every pipeline just queued on the same
# synchronous-replication wait. At 8,192 values per request that falls to 18
# per 1,000 rows, so there should be room for pipelines to add throughput.
#
# Decode workers are held at 112 in total so the source side is constant and
# only the pipeline count varies.
set -eu
CU=10.0.0.10; KR=10.0.0.11
MPR=${MPR:-8192}
KRC=${KRC:-128}

run() {
	label=$1; first=$2; n=$3
	busy=$(ssh -n -o ConnectTimeout=10 b1 'docker ps -q | wc -l' | tr -d ' ')
	[ "${busy:-0}" = "0" ] || { echo "  REFUSING $label: $busy running"; return 1; }
	printf '  n=%-3s ' "$n"
	ssh -n -o ConnectTimeout=900 b1 "cd /opt/xogta/solo && MIN_PER_REQUEST=$MPR DECODE_WORKERS=$((112/n)) sh run-mint.sh $label $CU $KR $first $n -keyring-concurrency $KRC" 2>&1 |
	  grep -E "^$label|commits:" | sed 's/^  *//' | tr '\n' ' ' | sed 's/$/\n/'
	ssh -n -o ConnectTimeout=20 b1 'docker ps -q | xargs -r docker kill >/dev/null 2>&1; sleep 2; docker ps -q | xargs -r docker rm -f >/dev/null 2>&1; exit 0'
}

echo "### parallel scaling at $MPR values per request, 2M rows per pipeline"
run par8k-1 120 1
run par8k-2 121 2
run par8k-4 123 4
