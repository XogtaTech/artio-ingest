#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# Do the speed and the bounded memory now compose?
#
# Previously: 8 workers gave 52s and 709MiB; one worker rolling at 256MiB gave
# 220s and 108MiB. The two flags divided the output in incompatible ways so you
# had to pick. Ranges are now sized by the shard target and run through a pool,
# so only `workers` writers are ever open however many parts there are.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp
export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key, 32/48/64 chars}
export SNOOK_VAULT_URI=http://localhost:18081
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=${SNOOK_VAULT_AUTH:?vault credential}
BOTH='[{"name":"card_number","class":"pci","mode":"vault-token"},{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
log() { print -r -- "[$(date +%H:%M:%S)] $*" }

./gen/gen -rows 10000000 -cards 1000000 -data bo.dat > /dev/null 2>&1
log "generated 10M rows"

one() {
  local label=$1; shift
  rm -rf bo_out; mkdir -p bo_out
  /usr/bin/time -l ./snook-extract unload -copybook cust.cpy -data bo.dat \
    -out bo_out/f.parquet -manifest bo.mf.json -table b.t "$@" -tokenize "$BOTH" \
    > bo.out 2> bo.time
  wall=$(grep real bo.time | tr -s ' ' | sed 's/^ *//' | awk '{print $1}')
  rss=$(grep "maximum resident" bo.time | awk '{printf "%.0f", $1/1048576}')
  n=$(ls bo_out | wc -l | tr -d ' ')
  rows=$(python3 -c "import json;print(json.load(open('bo.mf.json'))['output']['rows'])")
  log "$label: wall ${wall}s  peakRSS ${rss} MiB  parts ${n}  rows ${rows}"
  rm -rf bo_out
}

one "8 workers, one output      " -decode-workers 8
one "1 worker,  256MiB shards   " -shard-bytes 268435456
one "8 workers, 256MiB shards   " -decode-workers 8 -shard-bytes 268435456
one "8 workers, 128MiB shards   " -decode-workers 8 -shard-bytes 134217728

rm -f bo.dat
log "DONE"
