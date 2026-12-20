#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# The batch size, measured where the measurement can be trusted.
#
# The minting path cannot be A/B'd on this database any more: an identical
# configuration ran 11x slower 25 minutes and 3.6M tokens later, so the
# environment drifts faster than any setting changes it.
#
# The resolve path does not drift. Every card here was minted earlier, so these
# runs insert nothing, grow no index and leave the database exactly as they
# found it — which means arms are comparable and repeatable. It is also the
# steady state: every reload after the first is this path.
#
# All arms use the binary with the concurrency gate fixed, so a stated budget of
# 4 is 4 rather than 4 per decode worker.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp
export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key}
export SNOOK_VAULT_URI=http://localhost:18081
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=${SNOOK_VAULT_AUTH:?vault credential}
TOK='[{"name":"card_number","class":"pci","mode":"vault-token"},{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
log() { print -r -- "[$(date +%H:%M:%S)] $*" }

# card-base 0 and 1M distinct: exactly the cards minted at the start of the day.
./gen/gen -rows 5000000 -cards 1000000 -data rs.dat > /dev/null 2>&1
log "generated 5M rows over 1M cards the vault already holds"

run() {
  local label=$1; shift
  rm -rf rs_out; mkdir -p rs_out
  /usr/bin/time -l ./snook-extract-fixed unload -copybook cust.cpy -data rs.dat \
    -out rs_out/f.parquet -manifest rs.mf.json -table b.t \
    -decode-workers 8 -shard-bytes 134217728 "$@" -tokenize "$TOK" \
    > rs.out 2> rs.time
  wall=$(grep real rs.time | tr -s ' ' | sed 's/^ *//' | awk '{print $1}')
  rss=$(grep "maximum resident" rs.time | awk '{printf "%.0f", $1/1048576}')
  rows=$(python3 -c "import json;print(json.load(open('rs.mf.json'))['output']['rows'])")
  log "$label: wall ${wall}s  peakRSS ${rss} MiB  rows ${rows}"
  rm -rf rs_out
}

run "default 8192          "
run "batch 32k, window 32k " -batch-rows 32768 -vault-window 32768
run "batch 100k, window100k" -batch-rows 100000 -vault-window 100000
run "default again (drift?)"

rm -f rs.dat
log "DONE"
