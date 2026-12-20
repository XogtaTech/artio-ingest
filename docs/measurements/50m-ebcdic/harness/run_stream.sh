#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# The single stream, which is the one the design actually specifies.
#
# Extract, FF1 and snook-custody tokenization in one pass: a protected value
# exists in the clear only in the batch being held, and never reaches a file --
# not even the one that stays on this machine. The two-stage split measured
# earlier gets a faster number by writing cleartext PANs to disk, which is the
# thing this arrangement exists to prevent.
#
# card_number  vault-token, a surrogate from snook-custody
# ssn, phone   FF1, arithmetic here
#
# 5M rows over card numbers the vault already holds, so this is the steady
# state: every value resolves rather than being minted.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp
export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key, 32/48/64 chars}
export SNOOK_VAULT_URI=http://localhost:18081
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=${SNOOK_VAULT_AUTH:?vault credential}

BOTH='[{"name":"card_number","class":"pci","mode":"vault-token"},{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
log() { print -r -- "[$(date +%H:%M:%S)] $*" }

./gen/gen -rows 5000000 -cards 1000000 -data str.dat > /dev/null 2>&1
log "generated 5M rows, 1M distinct cards"

one() {
  local label=$1 dw=$2 vc=$3
  local wf=()
  [[ $dw -gt 1 ]] && wf=(-decode-workers $dw)
  rm -rf "o_$label"; mkdir -p "o_$label"
  /usr/bin/time -l ./snook-extract unload -copybook cust.cpy -data str.dat \
    -out "o_$label/f.parquet" -manifest "$label.manifest.json" -table b.t \
    $wf -vault-concurrency $vc -tokenize "$BOTH" \
    > "$label.out" 2> "$label.time"
  local r=$(grep real "$label.time" | tr -s ' ' | sed 's/^ *//')
  log "$label (decode-workers=$dw vault-concurrency=$vc): $r"
  grep rows "$label.out" | tail -1
  rm -rf "o_$label"
}

one base_dw1_vc4   1  4
one dw8_vc4        8  4
one dw8_vc16       8 16
one dw8_vc32       8 32
one dw12_vc32     12 32

rm -f str.dat
log "DONE"
