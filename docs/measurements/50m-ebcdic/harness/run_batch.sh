#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# What the commit granularity is worth on the minting path.
#
# One tokenize request is one transaction, and one transaction is one
# synchronous replication round trip. So the number that matters is not the
# decode batch on its own but how many rows end up in a request:
#
#   default        batch 8192, window 10k, concurrency 4
#                  plan() splits 8192 into 4 parts to use the concurrency
#                  -> a commit every 2048 rows
#   100k/100k/1    batch 100k, window 100k, concurrency 1
#                  -> a commit every 100k rows, which is what design line 387
#                     assumes when it says the round trip "costs effectively
#                     nothing"
#
# Every arm mints a million never-before-seen cards, which means every arm also
# adds a million rows to the index the next arm has to search. That drift ran to
# 56% across four runs last time and swamped the effect being measured, so the
# baseline is run again at the end: if A and A' bracket B, the comparison holds;
# if they do not, nothing here is a result.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp
export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key}
export SNOOK_VAULT_URI=http://localhost:18081
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=${SNOOK_VAULT_AUTH:?vault credential}
TOK='[{"name":"card_number","class":"pci","mode":"vault-token"},{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
log() { print -r -- "[$(date +%H:%M:%S)] $*" }

base=2000000000
for i in 1 2 3 4; do
  ./gen/gen -rows 1000000 -cards 100000000 -card-base $((base + i*100000000)) -data bt_$i.dat > /dev/null 2>&1
done
log "generated four 1M-row files, disjoint never-seen card ranges"

run() {
  local label=$1 data=$2; shift 2
  rm -rf bt_out; mkdir -p bt_out
  local before=$(docker logs tok-tokenize 2>&1 | grep -c "batch tokenized")
  /usr/bin/time -l ./snook-extract unload -copybook cust.cpy -data "$data" \
    -out bt_out/f.parquet -manifest bt.mf.json -table b.t "$@" -tokenize "$TOK" \
    > bt.out 2> bt.time
  local after=$(docker logs tok-tokenize 2>&1 | grep -c "batch tokenized")
  wall=$(grep real bt.time | tr -s ' ' | sed 's/^ *//' | awk '{print $1}')
  rss=$(grep "maximum resident" bt.time | awk '{printf "%.0f", $1/1048576}')
  rows=$(python3 -c "import json;print(json.load(open('bt.mf.json'))['output']['rows'])")
  log "$label: wall ${wall}s  peakRSS ${rss} MiB  requests $((after-before))  rows ${rows}"
  rm -rf bt_out
}

run "A  default (commit/2048) " bt_1.dat -decode-workers 8 -shard-bytes 134217728
run "B  100k/100k/conc1       " bt_2.dat -decode-workers 8 -shard-bytes 134217728 -batch-rows 100000 -vault-window 100000 -vault-concurrency 1
run "C  100k/100k/conc1, dw1  " bt_3.dat -shard-bytes 134217728 -batch-rows 100000 -vault-window 100000 -vault-concurrency 1
run "A' default again (drift) " bt_4.dat -decode-workers 8 -shard-bytes 134217728

rm -f bt_1.dat bt_2.dat bt_3.dat bt_4.dat
log "DONE"
