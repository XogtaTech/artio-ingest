#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# The 50M-record measurement.
#
# Wide EBCDIC (100 fields: text, display numerics, packed decimal), two
# protections that are not the same thing:
#
#   ssn, phone   FF1 format-preserving encryption, arithmetic on this machine
#   card_number  snook-custody tokenization, a surrogate from the vault
#
# Stage 1 decodes and applies FF1. Stage 2 is the custody batch mechanism, which
# is a separate process holding no key. Each output is ~30GB so they are deleted
# as soon as their numbers are recorded.

set -u
cd /home/artio/.claude/jobs/886f1786/tmp

export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key, 32/48/64 chars}
export TOKENIZE_BATCH_CREDENTIAL=${TOKENIZE_BATCH_CREDENTIAL:?bearer credential for the tokenize service}

FPE='[{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'

log() { print -r -- "[$(date +%H:%M:%S)] $*" }

# Wait for the generator.
while pgrep -f "gen -rows 50000000" > /dev/null; do sleep 5; done
log "input: $(ls -l big.dat | awk '{print $5}') bytes"
log "free: $(df -g /home/artio | tail -1 | awk '{print $4}') GiB"

run_stage1() {
  local label=$1 workers=$2 outdir=$3
  rm -rf "$outdir"; mkdir -p "$outdir"
  local wflag=()
  if [[ $workers -gt 1 ]]; then wflag=(-decode-workers $workers); fi
  log "=== $label (decode-workers=$workers) ==="
  /usr/bin/time -l ./snook-extract unload \
      -copybook cust.cpy -data big.dat \
      -out "$outdir/part.parquet" -manifest "$label.manifest.json" \
      -table bench.card_txn $wflag -tokenize "$FPE" \
      > "$label.out" 2> "$label.time"
  grep -E "rows" "$label.out" | tail -2
  grep -E "real|maximum resident" "$label.time" | head -2
  log "output: $(du -sg $outdir | awk '{print $1}') GiB"
}

# A: the pipeline as it ships — one core decoding.
run_stage1 serial 1 out_serial

# D: the custody batch hop over that single output.
log "=== snook-custody batch (stage 2) over the serial output ==="
/usr/bin/time -l ./filetokenize -in out_serial/part.parquet -out out_custody.parquet \
    -endpoint http://localhost:18081 -pan-column card_number -token-column card_number \
    > custody.out 2> custody.time
cat custody.out
grep -E "real|maximum resident" custody.time | head -2
rm -f out_custody.parquet
rm -rf out_serial

# B and C: the same work divided.
run_stage1 par8 8 out_par8
rm -rf out_par8
run_stage1 par12 12 out_par12
rm -rf out_par12

log "DONE"
