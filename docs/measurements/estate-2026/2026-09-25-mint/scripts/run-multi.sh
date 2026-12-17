#!/bin/sh
# A measured run from the source node against the distributed estate.
#   run-multi.sh <label> <datafile> <custody_ip> <keyring_ip> <target_ip> [flags...]
set -eu
label=$1; data=$2; CU=$3; KR=$4; TG=$5; shift 5
W=/srv/xogta
mkdir -p "$W/results/$label"
K=/opt/xogta/keys
SRC_CRED=$(cat $K/source.cred); FPE=$(cat $K/fpe.key)
TOK='[{"name":"card_number","class":"pci","mode":"vault-token"},
 {"name":"ssn","class":"pii","mode":"fpe","tweak_scope":"column"},
 {"name":"phone","class":"pii","mode":"pseudonymize","tweak_scope":"dataset"},
 {"name":"txt_02","class":"pii","mode":"mask","mask_keep_last":2},
 {"name":"txt_01","class":"pii","mode":"encrypt","subject_column":"cust_id","subject_type":"holder","determinism":"subject","on_unavailable":"fail"}]'
pans() { curl -s --max-time 5 "http://$CU:9466/metrics" 2>/dev/null | awk '/^tokenize_pans_total/ {s+=$2} END {printf "%.0f", s+0}'; }
keys() { curl -s --max-time 5 "http://$KR:18091/metrics" 2>/dev/null | awk '/^keyring_keys_minted_total/ {printf "%.0f", $2+0}'; }
c0=$(pans); k0=$(keys); start=$(date +%s)
set +e
docker run --rm --network host --name "run-$label" -v "$W:/w" \
  -e SNOOK_VAULT_URI="http://$CU:8443" -e SNOOK_VAULT_PATH=/v1/batch/tokenize \
  -e SNOOK_VAULT_AUTH="$SRC_CRED" \
  -e SNOOK_KEYRING_URI="http://$KR:18090" -e SNOOK_KEYRING_AUTH="$SRC_CRED" \
  -e SNOOK_FPE_KEY="$FPE" \
  -e SNOOK_VAULT_TIMEOUT=900s -e SNOOK_KEYRING_TIMEOUT=900s \
  -e SNOOK_VAULT_MAX_ELAPSED=1800s -e SNOOK_KEYRING_MAX_ELAPSED=1800s \
  -e SNOOK_VAULT_MIN_PER_REQUEST=128 -e SNOOK_KEYRING_MIN_PER_REQUEST=128 \
  -e AWS_ACCESS_KEY_ID=any -e AWS_SECRET_ACCESS_KEY=any -e AWS_REGION=us-east-1 \
  -e SNOOK_S3_PROPS="s3.endpoint=http://$TG:9000,s3.path-style-access=true,s3.region=us-east-1" \
  xogta-source:local snook-extract unload \
  -copybook /w/cust.cpy -data "/w/$(basename "$data")" \
  -out "s3://landing/$label/part.parquet" \
  -manifest "/w/results/$label/manifest.json" -table bench.wide -tokenize "$TOK" "$@" \
  > "$W/results/$label/job.out" 2> "$W/results/$label/job.err"
rc=$?
set -e
end=$(date +%s); c1=$(pans); k1=$(keys); el=$((end-start+1))
rows=$(awk '/^snook-extract: [0-9]+ rows/ {print $2; exit}' "$W/results/$label/job.out" 2>/dev/null)
rows=${rows:-0}
printf '%s rc=%s %ss rows=%s | flow=%s/s | pans=%s (%s/s) | mints=%s (%s/s)\n' \
  "$label" "$rc" "$((end-start))" "$rows" "$((rows/el))" \
  "$((c1-c0))" "$(((c1-c0)/el))" "$((k1-k0))" "$(((k1-k0)/el))" | tee -a "$W/results/SUMMARY.txt"
[ "$rc" = 0 ] || { echo "--- error ---"; grep -viE '^[[:space:]]+(Command|User|System|Percent|Elapsed|Average|Maximum|Minor|Major|Voluntary|Involuntary|Swaps|File|Socket|Signals|Page|Exit)' "$W/results/$label/job.err" | grep -vE '^goroutine|^\s|^$|^ \{|^ \]|class.:|name.:' | head -3; }
