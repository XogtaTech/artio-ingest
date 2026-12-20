#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# Is the memory bounded now, or merely smaller?
#
# That is the whole claim. Before, residency grew about 33MiB per million rows
# with no limit, so the largest file the pipeline could take was a function of
# the host. If shards bound it, the same configuration should cost the same at
# 20M rows as at 5M -- the curve should be flat, not just lower.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp
export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key, 32/48/64 chars}
export SNOOK_VAULT_URI=http://localhost:18081
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=${SNOOK_VAULT_AUTH:?vault credential}
BOTH='[{"name":"card_number","class":"pci","mode":"vault-token"},{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
log() { print -r -- "[$(date +%H:%M:%S)] $*" }

for n in 5000000 10000000 20000000; do
  ./gen/gen -rows $n -cards 1000000 -data bd.dat > /dev/null 2>&1
  rm -rf bd_out; mkdir -p bd_out
  /usr/bin/time -l ./snook-extract unload -copybook cust.cpy -data bd.dat \
    -out bd_out/f.parquet -manifest bd.mf.json -table b.t \
    -decode-workers 8 -shard-bytes 134217728 -tokenize "$BOTH" \
    > bd.out 2> bd.time
  wall=$(grep real bd.time | tr -s ' ' | sed 's/^ *//' | awk '{print $1}')
  rss=$(grep "maximum resident" bd.time | awk '{printf "%.0f", $1/1048576}')
  parts=$(ls bd_out | wc -l | tr -d ' ')
  rows=$(python3 -c "import json;print(json.load(open('bd.mf.json'))['output']['rows'])")
  log "rows=$n  wall ${wall}s  peakRSS ${rss} MiB  parts ${parts}  rows_written ${rows}"
  rm -rf bd_out
done
rm -f bd.dat
log "DONE"
