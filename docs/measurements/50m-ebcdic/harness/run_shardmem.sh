#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# Does rolling the output bound the residency?
#
# Memory grows about 33MiB per million rows, so it is a function of the file
# rather than of the batch in hand. If what accumulates belongs to the Parquet
# writer, then closing that writer and starting another should return it, and
# -shard-bytes already does exactly that for its own reasons.
#
# Single-worker, because -decode-workers and -shard-bytes are currently
# exclusive -- which, if this experiment says what it looks like it will say,
# is itself the problem: you can have the parallelism or the bounded memory.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp
export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key, 32/48/64 chars}
export SNOOK_VAULT_URI=http://localhost:18081
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=${SNOOK_VAULT_AUTH:?vault credential}
BOTH='[{"name":"card_number","class":"pci","mode":"vault-token"},{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
log() { print -r -- "[$(date +%H:%M:%S)] $*" }

./gen/gen -rows 10000000 -cards 1000000 -data sm.dat > /dev/null 2>&1
log "generated 10M rows"

one() {
  local label=$1; shift
  rm -rf sm_out; mkdir -p sm_out
  /usr/bin/time -l ./snook-extract unload -copybook cust.cpy -data sm.dat \
    -out sm_out/f.parquet -manifest sm.mf.json -table b.t "$@" -tokenize "$BOTH" \
    > sm.out 2> sm.time
  wall=$(grep real sm.time | tr -s ' ' | sed 's/^ *//' | awk '{print $1}')
  rss=$(grep "maximum resident" sm.time | awk '{printf "%.0f", $1/1048576}')
  n=$(ls sm_out | wc -l | tr -d ' ')
  log "$label: wall ${wall}s  peakRSS ${rss} MiB  files ${n}"
  rm -rf sm_out
}

one "one file          "
one "shard-bytes 256MiB" -shard-bytes 268435456
one "shard-bytes 64MiB " -shard-bytes 67108864

rm -f sm.dat
log "DONE"
