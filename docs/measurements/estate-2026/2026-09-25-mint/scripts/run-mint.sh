#!/bin/sh
# A measured mint run against the estate, from the source box.
#
#   run-mint.sh <label> <custody_ip> <keyring_ip> <first_slice> <n_pipelines> [flags...]
#
# Writes Parquet to local NVMe rather than an object store: yesterday's control
# put local disk and S3 within half a percent of each other (207,900 vs 208,333
# rows/s), so the target box buys nothing and costs a machine.
#
# Each pipeline takes its own slice, and the slices hold disjoint all-distinct
# cards, so N pipelines mint N x rows distinct tokens and never resolve one
# another's work. Rates are read from the services' own counters over the same
# window, so a pipeline that stalls shows up as a gap between flow and mints
# rather than as a smaller number everywhere.
set -eu
label=$1; CU=$2; KR=$3; first=$4; n=$5; shift 5
W=/srv/xogta
K=/opt/xogta/keys
# -decode-workers defaults to 0, which takes the serial decode path AND makes
# vaultBudget return 0, so the vault client falls back to its library default.
# A run that forgets it measures one core talking to the vault two requests at
# a time. Pass the worker count; never pass -vault-concurrency, which would
# override the auto-sizing that derives from it.
DW=${DECODE_WORKERS:-$(( $(nproc) / 2 ))}
# 8192, not the 128 this inherited from the resolve-tuned config. Custody
# commits per partition, so a 128-value request over 64 partitions becomes ~100
# transactions, each waiting on the standby: 879 commits per 1k rows against 18
# at 8192, and 35,087 rows/s against 93,023. Resolve and mint want opposite
# request sizes, which is why copying one config into the other cost 2.65x.
R="$W/results/$label"
mkdir -p "$R" "$W/out/$label"
SRC_CRED=$(cat $K/source.cred); FPE=$(cat $K/fpe.key)
TOK='[{"name":"card_number","class":"pci","mode":"vault-token"},
 {"name":"ssn","class":"pii","mode":"fpe","tweak_scope":"column"},
 {"name":"phone","class":"pii","mode":"pseudonymize","tweak_scope":"dataset"},
 {"name":"txt_02","class":"pii","mode":"mask","mask_keep_last":2},
 {"name":"txt_01","class":"pii","mode":"encrypt","subject_column":"cust_id","subject_type":"holder","determinism":"subject","on_unavailable":"fail"}]'

pans()  { curl -s --max-time 5 "http://$CU:9466/metrics" 2>/dev/null | awk '/^tokenize_pans_total/ {s+=$2} END {printf "%.0f", s+0}'; }
# What resolving each unique PAN actually required. A mint run should be almost
# all "assigned"; a large resolved_from_shards means the slice was used before
# and the run is measuring the wrong thing.
outcome(){ curl -s --max-time 5 "http://$CU:9466/metrics" 2>/dev/null |
	awk -v k="$1" '$0 ~ "^tokenize_pan_outcome_total\\{outcome=\""k"\"\\}" {printf "%.0f", $2+0; f=1} END {if(!f) printf "0"}'; }
# Keys this vault created, as against ones it merely found. An absent series
# must still print a number: an empty string here turns the summary's arithmetic
# into a shell error, which is how the old mints column silently read zero all
# night against a counter that never existed.
keys()  { curl -s --max-time 5 "http://$KR:18091/metrics" 2>/dev/null |
	awk -v k="${1:-minted}" '$0 ~ "^keyring_subject_keys_total\\{outcome=\""k"\"\\}" {printf "%.0f", $2+0; f=1} END {if(!f) printf "0"}'; }

# Commits are the suspected ceiling: custody commits about twice per card while
# keyring gets 66 keys to a commit, and under synchronous_commit every one of
# them waits for the standby to flush. Counting them makes "commits per card" a
# measured number instead of an inference from the shape of the curve.
commits() { docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local \
	psql -h "$1" -U postgres -d "$2" -qtAc \
	"SELECT coalesce(sum(xact_commit),0) FROM pg_stat_database WHERE datname='$2'" 2>/dev/null | tr -d " \n" || echo 0; }

cc0=$(commits "$CU" tokenization); kc0=$(commits "$KR" keyring)
c0=$(pans); a0=$(outcome assigned); h0=$(outcome resolved_from_shards); k0=$(keys); start=$(date +%s)
i=0
while [ "$i" -lt "$n" ]; do
	s=$((first + i))
	docker run --rm --network host --name "mint-$label-$i" -v "$W:/w" \
	  -e SNOOK_VAULT_URI="http://$CU:8443" -e SNOOK_VAULT_PATH=/v1/batch/tokenize \
	  -e SNOOK_VAULT_AUTH="$SRC_CRED" \
	  -e SNOOK_KEYRING_URI="http://$KR:18090" -e SNOOK_KEYRING_AUTH="$SRC_CRED" \
	  -e SNOOK_FPE_KEY="$FPE" \
	  -e SNOOK_VAULT_TIMEOUT=900s -e SNOOK_KEYRING_TIMEOUT=900s \
	  -e SNOOK_VAULT_MAX_ELAPSED=1800s -e SNOOK_KEYRING_MAX_ELAPSED=1800s \
	  -e SNOOK_VAULT_MIN_PER_REQUEST="${MIN_PER_REQUEST:-8192}" \
	  -e SNOOK_KEYRING_MIN_PER_REQUEST="${MIN_PER_REQUEST:-8192}" \
	  ${GOGC:+-e GOGC=$GOGC} \
	  xogta-source:local snook-extract unload \
	  -copybook /w/cust.cpy -data "/w/mint/slice-$s.dat" \
	  -out "/w/out/$label/p$i.parquet" \
	  -manifest "/w/results/$label/manifest-$i.json" -table bench.wide \
	  -decode-workers "$DW" -tokenize "$TOK" "$@" > "$R/p$i.out" 2> "$R/p$i.err" &
	i=$((i + 1))
done
wait
end=$(date +%s); c1=$(pans); a1=$(outcome assigned); h1=$(outcome resolved_from_shards); k1=$(keys); el=$((end - start + 1))
cc1=$(commits "$CU" tokenization); kc1=$(commits "$KR" keyring)
cc=$((cc1 - cc0)); kc=$((kc1 - kc0))

rows=0; fail=0
i=0
while [ "$i" -lt "$n" ]; do
	r=$(awk '/^snook-extract: [0-9]+ rows/ {print $2; exit}' "$R/p$i.out" 2>/dev/null)
	[ -n "${r:-}" ] && rows=$((rows + r)) || fail=$((fail + 1))
	i=$((i + 1))
done

printf '%s n=%s dw=%s %ss rows=%s | flow=%s/s | pans=%s (%s/s) | assigned=%s (%s/s) | reused=%s | mints=%s (%s/s) | failed=%s\n' \
  "$label" "$n" "$DW" "$((end - start))" "$rows" "$((rows / el))" \
  "$((c1 - c0))" "$(((c1 - c0) / el))" \
  "$((a1 - a0))" "$(((a1 - a0) / el))" \
  "$((h1 - h0))" \
  "$((k1 - k0))" "$(((k1 - k0) / el))" "$fail" | tee -a "$W/results/MINT-SUMMARY.txt"

# Per-thousand, because commits per row is well under one for keyring and the
# integer shell would round both interesting numbers to zero.
if [ "$rows" -gt 0 ]; then
	printf '  commits: custody %s (%s/s, %s per 1k rows) | keyring %s (%s/s, %s per 1k rows)\n' \
	  "$cc" "$((cc / el))" "$((cc * 1000 / rows))" \
	  "$kc" "$((kc / el))" "$((kc * 1000 / rows))" | tee -a "$W/results/MINT-SUMMARY.txt"
fi

if [ "$fail" -gt 0 ]; then
	echo "--- first error ---"
	grep -vE '^goroutine|^\s|^$|^ \{|^ \]|class.:|name.:' "$R"/p*.err 2>/dev/null | head -3
fi
