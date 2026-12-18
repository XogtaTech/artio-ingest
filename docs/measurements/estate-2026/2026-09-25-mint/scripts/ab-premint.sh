#!/bin/sh
# One premint arm, from an empty vault.
#
#   ab-premint.sh <label> <custody_ip> <keyring_ip> <slice> [premint flags...]
#
# Mint rate decays with vault depth, so two arms are only comparable if both
# start at the same depth. This empties both vaults first.
#
# delta_watermark is re-seeded rather than left empty: it is a single-row table
# and tokenize refuses to start without it ("the schema was not fully applied").
#
# Emptying the tables is not enough on its own: custody keeps a memory-mapped
# shard index plus an in-memory delta, and keyring keeps a resolve index, so a
# truncate without a restart leaves both services believing in cards that are
# no longer there — and the next run would resolve where it should mint. The
# services are restarted for exactly that reason.
set -eu
label=$1; CU=$2; KR=$3; s=$4; shift 4
W=/srv/xogta
K=/opt/xogta/keys
R="$W/results/$label"
mkdir -p "$R" "$W/scratch"
DW=${DECODE_WORKERS:-$(( $(nproc) / 2 ))}
SRC_CRED=$(cat $K/source.cred); FPE=$(cat $K/fpe.key)
TOK='[{"name":"card_number","class":"pci","mode":"vault-token"},
 {"name":"txt_01","class":"pii","mode":"encrypt","subject_column":"cust_id","subject_type":"holder","determinism":"subject","on_unavailable":"fail"}]'

psqlc() { docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local psql -h "$1" -U postgres -d "$2" -qtA "$@"; }

echo "== emptying both vaults"
docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local psql -h "$CU" -U postgres -d tokenization -q -v ON_ERROR_STOP=1 \
  -c "TRUNCATE pan_index CASCADE; TRUNCATE vault CASCADE; TRUNCATE delta_watermark CASCADE; INSERT INTO delta_watermark (token_id) VALUES (0);"
docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local psql -h "$KR" -U postgres -d keyring -q -v ON_ERROR_STOP=1 \
  -c "TRUNCATE subject CASCADE; TRUNCATE dataset_sighting CASCADE;"

echo "== restarting services so no stale index survives"
ssh_cu=${CU_HOST:-b3}; ssh_kr=${KR_HOST:-b2}
echo "   (expects the caller to have restarted tokenize on $ssh_cu and keyvaultd on $ssh_kr)"

# Counter and WAL baselines, taken after the restart so they describe this arm.
a0=$(curl -s --max-time 5 "http://$CU:9466/metrics" | awk '/^tokenize_pan_outcome_total\{outcome="assigned"\}/{printf "%.0f",$2}')
k0=$(curl -s --max-time 5 "http://$KR:18091/metrics" | awk '/^keyring_subject_keys_total\{outcome="minted"\}/{printf "%.0f",$2}')

# WAL written during this arm, exactly. Checkpoint counts alone understate it:
# arm A showed timed=0 forced=101, which only bounds the volume at ~1GB each.
wal0_cu=$(docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local psql -h "$CU" -U postgres -qtAc "SELECT pg_current_wal_lsn()" 2>/dev/null | tr -d ' \n')
wal0_kr=$(docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local psql -h "$KR" -U postgres -qtAc "SELECT pg_current_wal_lsn()" 2>/dev/null | tr -d ' \n')
start=$(date +%s)
set +e
docker run --rm --network host --name "ab-$label" -v "$W:/w" \
  -e SNOOK_VAULT_URI="http://$CU:8443" -e SNOOK_VAULT_PATH=/v1/batch/tokenize \
  -e SNOOK_VAULT_AUTH="$SRC_CRED" \
  -e SNOOK_KEYRING_URI="http://$KR:18090" -e SNOOK_KEYRING_AUTH="$SRC_CRED" \
  -e SNOOK_FPE_KEY="$FPE" \
  -e SNOOK_VAULT_TIMEOUT=900s -e SNOOK_KEYRING_TIMEOUT=900s \
  -e SNOOK_VAULT_MAX_ELAPSED=1800s -e SNOOK_KEYRING_MAX_ELAPSED=1800s \
  xogta-source:local snook-extract premint \
  -copybook /w/cust.cpy -data "/w/mint/slice-$s.dat" -table bench.wide \
  -tokenize "$TOK" -scratch /w/scratch -decode-workers "$DW" "$@" \
  > "$R/premint.out" 2> "$R/premint.err"
rc=$?
set -e
end=$(date +%s); el=$((end - start + 1))
a1=$(curl -s --max-time 5 "http://$CU:9466/metrics" | awk '/^tokenize_pan_outcome_total\{outcome="assigned"\}/{printf "%.0f",$2}')
k1=$(curl -s --max-time 5 "http://$KR:18091/metrics" | awk '/^keyring_subject_keys_total\{outcome="minted"\}/{printf "%.0f",$2}')

wal_cu=$(docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local psql -h "$CU" -U postgres -qtAc "SELECT pg_size_pretty(pg_current_wal_lsn() - '$wal0_cu'::pg_lsn)" 2>/dev/null | tr -d ' ' )
wal_kr=$(docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local psql -h "$KR" -U postgres -qtAc "SELECT pg_size_pretty(pg_current_wal_lsn() - '$wal0_kr'::pg_lsn)" 2>/dev/null | tr -d ' ')
printf '  wal written: custody %s | keyring %s\n' "${wal_cu:-?}" "${wal_kr:-?}" | tee -a "$W/results/AB-SUMMARY.txt"
# The per-vault rates below divide each vault's work by the WHOLE elapsed time,
# which spans both the custody and the keyring phase. They are throughput for
# the run, NOT the rate either vault achieved while it was the one working:
# custody minted at 75,465/s during its phase but reads as 15,698/s here.
# The per-million progress lines in premint.err are the rates to quote.
printf '%s rc=%s dw=%s %ss total | custody %s | keyring %s | whole-run avg %s/s and %s/s (see premint.err for per-phase)\n' \
  "$label" "$rc" "$DW" "$((end-start))" \
  "$((a1-a0))" "$((k1-k0))" "$(((a1-a0)/el))" "$(((k1-k0)/el))" | tee -a "$W/results/AB-SUMMARY.txt"
[ "$rc" = 0 ] || grep -vE '^goroutine|^\s|^$|^ \{|^ \]|class.:|name.:' "$R/premint.err" | head -3
