#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# How does residency scale with the size of the file?
#
# The row-group hypothesis was wrong -- bounding the group changed nothing -- so
# this measures the shape of the curve instead of guessing at the cause again.
# What matters for an operator is only whether it plateaus: a pipeline whose
# memory is a function of the batch can be run against any file, and one whose
# memory is a function of the file cannot.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp
export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key, 32/48/64 chars}
export SNOOK_VAULT_URI=http://localhost:18081
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=${SNOOK_VAULT_AUTH:?vault credential}
BOTH='[{"name":"card_number","class":"pci","mode":"vault-token"},{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
log() { print -r -- "[$(date +%H:%M:%S)] $*" }

for n in 1000000 5000000 10000000 20000000; do
  ./gen/gen -rows $n -cards 1000000 -data sc.dat > /dev/null 2>&1
  rm -rf sc_out; mkdir -p sc_out
  /usr/bin/time -l ./snook-extract unload -copybook cust.cpy -data sc.dat \
    -out sc_out/f.parquet -manifest sc.mf.json -table b.t \
    -decode-workers 8 -tokenize "$BOTH" > sc.out 2> sc.time
  wall=$(grep real sc.time | tr -s ' ' | sed 's/^ *//' | awk '{print $1}')
  rss=$(grep "maximum resident" sc.time | awk '{printf "%.0f", $1/1048576}')
  log "rows=$n  wall ${wall}s  peakRSS ${rss} MiB"
  rm -rf sc_out
done
rm -f sc.dat
log "DONE"
