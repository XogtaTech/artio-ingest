#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# The 100M-record measurement.
#
# Wide EBCDIC (100 fields: DISPLAY text, DISPLAY numerics, COMP-3 packed), FF1
# format-preserving encryption on two columns, decoded straight to Parquet.
#
# Two arms, because the claim under test is "a small machine is enough":
#   serial  one decode worker  — the pipeline as it shipped
#   par8    eight             — the file divided arithmetically
#
# Each output is tens of GB, so it is measured and then deleted.

set -u
cd /home/artio/.claude/jobs/886f1786/tmp

export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key}
FPE='[{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'

log() { print -r -- "[$(date +%H:%M:%S)] $*" }

log "input: $(ls -l big100.dat | awk '{print $5}') bytes"
log "free:  $(df -g /home/artio | tail -1 | awk '{print $4}') GiB"

run() {
  local label=$1 workers=$2 outdir=out_$1
  rm -rf "$outdir"; mkdir -p "$outdir"
  local wflag=()
  [[ $workers -gt 1 ]] && wflag=(-decode-workers $workers)
  log "=== $label: decode-workers=$workers ==="
  /usr/bin/time -l ./snook-extract-new unload \
      -copybook cust100.cpy -data big100.dat \
      -out "$outdir/part.parquet" -manifest "article/$label.manifest.json" \
      -table bench.card_txn_100m $wflag -tokenize "$FPE" \
      > "article/$label.out" 2> "article/$label.time"
  tail -3 "article/$label.out"
  grep -E "real|user|sys|maximum resident" "article/$label.time" | head -4
  log "output: $(du -sm $outdir | awk '{print $1}') MiB in $(ls $outdir | wc -l | tr -d ' ') file(s)"
  du -sm "$outdir" | awk '{print $1}' > "article/$label.outmb"
  rm -rf "$outdir"
}

run par8 8
run serial 1

log "DONE"
