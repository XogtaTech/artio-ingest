#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# Does bounding the Parquet row group bound the memory?
#
# arrow-go's default MaxRowGroupLength is 67,108,864 rows, which for any file
# this system writes means one row group for the whole thing. The column
# writers hold their buffers until the row group closes, so residency is a
# function of how much has been written rather than of the batch in hand --
# which is the one thing a streaming pipeline is supposed to have fixed.
#
# Same 5M rows, same protections, one binary with the default and one with the
# group bounded at 131,072 rows.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp
export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key, 32/48/64 chars}
export SNOOK_VAULT_URI=http://localhost:18081
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=${SNOOK_VAULT_AUTH:?vault credential}
BOTH='[{"name":"card_number","class":"pci","mode":"vault-token"},{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
log() { print -r -- "[$(date +%H:%M:%S)] $*" }

./gen/gen -rows 5000000 -cards 1000000 -data mem.dat > /dev/null 2>&1
log "generated 5M rows"

one() {
  local label=$1 bin=$2 dw=$3
  local wf=()
  [[ $dw -gt 1 ]] && wf=(-decode-workers $dw)
  rm -rf "m_$label"; mkdir -p "m_$label"
  /usr/bin/time -l ./$bin unload -copybook cust.cpy -data mem.dat \
    -out "m_$label/f.parquet" -manifest "$label.mf.json" -table b.t \
    $wf -tokenize "$BOTH" > "$label.mout" 2> "$label.mtime"
  local wall=$(grep real "$label.mtime" | tr -s ' ' | sed 's/^ *//' | awk '{print $1}')
  local rss=$(grep "maximum resident" "$label.mtime" | awk '{printf "%.0f", $1/1048576}')
  local sz=$(du -sm "m_$label" | awk '{print $1}')
  log "$label: wall ${wall}s  peakRSS ${rss} MiB  output ${sz} MiB"
  rm -rf "m_$label"
}

one default_dw1  snook-extract     1
one bounded_dw1  snook-extract-rg  1
one default_dw8  snook-extract     8
one bounded_dw8  snook-extract-rg  8

rm -f mem.dat
log "DONE"
