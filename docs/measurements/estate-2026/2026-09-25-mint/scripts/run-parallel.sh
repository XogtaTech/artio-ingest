#!/bin/sh
# Aggregate flow with N pipelines, all resolving (keys already minted).
#   run-parallel.sh <label> <n> <slice>
#
# Every pipeline reads the same slice, so every row is a resolve and the
# measurement is aggregate retrieval throughput, not minting. Each writes its
# own Parquet so the output path is exercised per pipeline as it would be.
set -eu
label=$1; n=$2; s=$3
CU=10.0.0.10; KR=10.0.0.11
W=/srv/xogta; K=/opt/xogta/keys
R=$W/results/$label; mkdir -p "$R" "$W/out/$label"
SRC_CRED=$(cat $K/source.cred); FPE=$(cat $K/fpe.key)
TOK='[{"name":"card_number","class":"pci","mode":"vault-token"},
 {"name":"txt_01","class":"pii","mode":"encrypt","subject_column":"cust_id","subject_type":"holder","determinism":"subject","on_unavailable":"fail"}]'
DW=${DECODE_WORKERS:-$(( $(nproc) / n ))}
[ "$DW" -lt 4 ] && DW=4

st=$(date +%s)
i=0
while [ "$i" -lt "$n" ]; do
  docker run --rm --network host --name "par-$label-$i" -v "$W:/w" \
    -e SNOOK_VAULT_URI="http://$CU:8443" -e SNOOK_VAULT_PATH=/v1/batch/tokenize \
    -e SNOOK_VAULT_AUTH="$SRC_CRED" \
    -e SNOOK_KEYRING_URI="http://$KR:18090" -e SNOOK_KEYRING_AUTH="$SRC_CRED" \
    -e SNOOK_FPE_KEY="$FPE" -e SNOOK_VAULT_TIMEOUT=900s -e SNOOK_KEYRING_TIMEOUT=900s \
    xogta-source:local snook-extract unload -copybook /w/cust.cpy \
    -data "/w/mint/slice-$s.dat" -out "/w/out/$label/p$i.parquet" \
    -manifest "/w/results/$label/m$i.json" -table bench.wide \
    -tokenize "$TOK" -decode-workers "$DW" > "$R/p$i.out" 2> "$R/p$i.err" &
  i=$((i+1))
done
wait
en=$(date +%s); el=$((en-st+1))
rows=0; fail=0; i=0
while [ "$i" -lt "$n" ]; do
  r=$(awk '/^snook-extract: [0-9]+ rows/ {print $2; exit}' "$R/p$i.out" 2>/dev/null)
  if [ -n "${r:-}" ]; then rows=$((rows+r)); else fail=$((fail+1)); fi
  i=$((i+1))
done
printf '%s n=%s dw=%s %ss rows=%s | aggregate flow=%s/s | per-pipeline=%s/s | failed=%s\n' \
  "$label" "$n" "$DW" "$((en-st))" "$rows" "$((rows/el))" "$(((rows/el)/n))" "$fail" | tee -a "$W/results/PARALLEL.txt"
[ "$fail" -gt 0 ] && grep -hvE '^goroutine|^\s|^$' "$R"/p*.err 2>/dev/null | head -3 || true
