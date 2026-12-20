#!/bin/sh
# Two-pass mint: premint every key the unload will need, then unload.
#
#   run-2pass.sh <label> <custody_ip> <keyring_ip> <slice> [premint flags...]
#
# The single-pass unload was measured driving custody at a depth of 2 requests,
# each taking ~42 ms because every commit waits on the synchronous standby while
# the decode waits on the commit. premint exists to break that chain: it sends
# windows of values nobody has seen, with nothing waiting on the result.
#
# Reports both phases separately, because the interesting number is not just the
# total — it is how much of the work moved out of the serialised path.
set -eu
label=$1; CU=$2; KR=$3; s=$4; shift 4
W=/srv/xogta
K=/opt/xogta/keys
# Both phases need this. -decode-workers defaults to 0, which is the serial
# decode path and also makes vaultBudget fall back to the library default.
DW=${DECODE_WORKERS:-$(( $(nproc) / 2 ))}
R="$W/results/$label"
mkdir -p "$R" "$W/out/$label" "$W/scratch"
SRC_CRED=$(cat $K/source.cred); FPE=$(cat $K/fpe.key)
TOK='[{"name":"card_number","class":"pci","mode":"vault-token"},
 {"name":"ssn","class":"pii","mode":"fpe","tweak_scope":"column"},
 {"name":"phone","class":"pii","mode":"pseudonymize","tweak_scope":"dataset"},
 {"name":"txt_02","class":"pii","mode":"mask","mask_keep_last":2},
 {"name":"txt_01","class":"pii","mode":"encrypt","subject_column":"cust_id","subject_type":"holder","determinism":"subject","on_unavailable":"fail"}]'

outcome(){ curl -s --max-time 5 "http://$CU:9466/metrics" 2>/dev/null |
	awk -v k="$1" '$0 ~ "^tokenize_pan_outcome_total\\{outcome=\""k"\"\\}" {printf "%.0f", $2+0; f=1} END {if(!f) printf "0"}'; }
keys(){ curl -s --max-time 5 "http://$KR:18091/metrics" 2>/dev/null |
	awk -v k="${1:-minted}" '$0 ~ "^keyring_subject_keys_total\\{outcome=\""k"\"\\}" {printf "%.0f", $2+0; f=1} END {if(!f) printf "0"}'; }
commits(){ docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local \
	psql -h "$1" -U postgres -d "$2" -qtAc \
	"SELECT coalesce(sum(xact_commit),0) FROM pg_stat_database WHERE datname='$2'" 2>/dev/null | tr -d " \n" || echo 0; }

# shellcheck disable=SC2034 # measurement harness: kept as the record of the flags used
common="-e SNOOK_VAULT_URI=http://$CU:8443 -e SNOOK_VAULT_PATH=/v1/batch/tokenize"

run_phase() {
	name=$1; shift
	docker run --rm --network host --name "p2-$label-$name" -v "$W:/w" \
	  -e SNOOK_VAULT_URI="http://$CU:8443" -e SNOOK_VAULT_PATH=/v1/batch/tokenize \
	  -e SNOOK_VAULT_AUTH="$SRC_CRED" \
	  -e SNOOK_KEYRING_URI="http://$KR:18090" -e SNOOK_KEYRING_AUTH="$SRC_CRED" \
	  -e SNOOK_FPE_KEY="$FPE" \
	  -e SNOOK_VAULT_TIMEOUT=900s -e SNOOK_KEYRING_TIMEOUT=900s \
	  -e SNOOK_VAULT_MAX_ELAPSED=1800s -e SNOOK_KEYRING_MAX_ELAPSED=1800s \
	  ${GOGC:+-e GOGC=$GOGC} \
	  xogta-source:local snook-extract "$@" \
	  > "$R/$name.out" 2> "$R/$name.err"
}

a0=$(outcome assigned); k0=$(keys); cc0=$(commits "$CU" tokenization); kc0=$(commits "$KR" keyring)

t0=$(date +%s)
set +e
run_phase premint premint -copybook /w/cust.cpy -data "/w/mint/slice-$s.dat" \
	-table bench.wide -tokenize "$TOK" -scratch /w/scratch -decode-workers "$DW" "$@"
rc1=$?
set -e
t1=$(date +%s)

a1=$(outcome assigned); k1=$(keys)

set +e
run_phase unload unload -copybook /w/cust.cpy -data "/w/mint/slice-$s.dat" \
	-out "/w/out/$label/p.parquet" -manifest "/w/results/$label/manifest.json" \
	-table bench.wide -tokenize "$TOK" -decode-workers "$DW"
rc2=$?
set -e
t2=$(date +%s)

a2=$(outcome assigned); k2=$(keys); cc1=$(commits "$CU" tokenization); kc1=$(commits "$KR" keyring)
rows=$(awk '/^snook-extract: [0-9]+ rows/ {print $2; exit}' "$R/unload.out" 2>/dev/null); rows=${rows:-0}
p1=$((t1 - t0 + 1)); p2=$((t2 - t1 + 1)); tot=$((t2 - t0 + 1))

printf '%s rc=%s/%s | premint %ss (assigned %s, mints %s) | unload %ss (assigned %s, mints %s) | total %ss rows=%s flow=%s/s\n' \
  "$label" "$rc1" "$rc2" \
  "$p1" "$((a1 - a0))" "$((k1 - k0))" \
  "$p2" "$((a2 - a1))" "$((k2 - k1))" \
  "$tot" "$rows" "$((rows / tot))" | tee -a "$W/results/MINT-SUMMARY.txt"
[ "$rows" -gt 0 ] && printf '  commits: custody %s (%s per 1k rows) | keyring %s (%s per 1k rows)\n' \
  "$((cc1 - cc0))" "$(((cc1 - cc0) * 1000 / rows))" \
  "$((kc1 - kc0))" "$(((kc1 - kc0) * 1000 / rows))" | tee -a "$W/results/MINT-SUMMARY.txt"

for f in premint unload; do
	if [ -s "$R/$f.err" ]; then
		e=$(grep -vE '^goroutine|^\s|^$|^ \{|^ \]|class.:|name.:' "$R/$f.err" | head -2)
		[ -n "$e" ] && printf '  %s error: %s\n' "$f" "$e"
	fi
done
