#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# shared_buffers on the minting path, with a harness that fails loudly.
#
# The first attempt reported four clean arms and had measured nothing: every run
# died on "vault unreachable", and the script read a row count out of a stale
# manifest from a different experiment and printed it as if the run had worked.
# Two fixes: a manifest name per arm, and the exit status actually checked.
#
# The failure itself was the system being right. Restarting Postgres drops the
# standby for a few seconds; the tokenize service restarted inside that window,
# found no synchronous standby and refused to start -- "assignment must stop
# until one returns". So the wait below is for the standby to be back in sync
# *and* the vault to answer, not for a fixed number of seconds.
#
# Metric is physical block reads per million rows minted, a delta across each
# arm. Wall clock on this path drifts badly; cache misses do not.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp
export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key}
export SNOOK_VAULT_URI=http://localhost:18081
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=${SNOOK_VAULT_AUTH:?vault credential}
TOK='[{"name":"card_number","class":"pci","mode":"vault-token"},{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
log() { print -r -- "[$(date +%H:%M:%S)] $*" }

wait_healthy() {
  local i
  for i in $(seq 1 90); do
    docker exec tok-pg pg_isready -U postgres -q 2>/dev/null || { sleep 1; continue }
    local s=$(docker exec tok-pg psql -U postgres -tA -c \
      "SELECT sync_state FROM pg_stat_replication WHERE application_name='standby1'" 2>/dev/null)
    [[ "$s" == "sync" ]] && break
    sleep 1
  done
  log "  standby: $(docker exec tok-pg psql -U postgres -tA -c "SELECT coalesce(sync_state,'GONE') FROM pg_stat_replication WHERE application_name='standby1'" 2>/dev/null)"
  docker restart tok-tokenize >/dev/null 2>&1
  for i in $(seq 1 120); do
    if docker logs --tail 3 tok-tokenize 2>&1 | grep -q "tokenize service listening"; then break; fi
    sleep 1
  done
  log "  vault: $(docker logs --tail 3 tok-tokenize 2>&1 | grep -c 'service listening') listening"
}

restore() {
  log "restoring primary"
  docker exec tok-pg psql -U postgres -q \
    -c "ALTER SYSTEM SET shared_buffers = '3GB';" \
    -c "ALTER SYSTEM SET effective_cache_size = '8GB';" \
    -c "ALTER SYSTEM RESET effective_io_concurrency;" >/dev/null 2>&1
  docker restart tok-pg >/dev/null 2>&1
  wait_healthy
  log "restored: shared_buffers=$(docker exec tok-pg psql -U postgres -tA -c 'SHOW shared_buffers')"
}
trap restore EXIT INT TERM

reads() {
  docker exec tok-pg psql -U postgres -d tokenization -tA -c \
    "SELECT coalesce(sum(idx_blks_read),0)+coalesce(sum(heap_blks_read),0) FROM pg_statio_user_tables WHERE relname LIKE 'pan_index%' OR relname LIKE 'vault%';" 2>/dev/null | tr -d ' \n'
}

run() {
  local label=$1 data=$2 mf="mf_${1// /}.json"
  rm -f "$mf"
  local r0=$(reads)
  rm -rf sm2_out; mkdir -p sm2_out
  /usr/bin/time -l ./snook-extract-fixed unload -copybook cust.cpy -data "$data" \
    -out sm2_out/f.parquet -manifest "$mf" -table b.t \
    -decode-workers 8 -shard-bytes 134217728 -tokenize "$TOK" \
    > sm2.out 2> sm2.time
  local rc=$?
  if [[ $rc -ne 0 ]]; then
    log "$label: FAILED rc=$rc -- $(head -1 sm2.time)"
    rm -rf sm2_out; return 1
  fi
  local r1=$(reads)
  wall=$(grep real sm2.time | tr -s ' ' | sed 's/^ *//' | awk '{print $1}')
  rows=$(python3 -c "import json;print(json.load(open('$mf'))['output']['rows'])")
  if [[ "$rows" != "1000000" ]]; then log "$label: WRONG ROW COUNT $rows"; fi
  log "$label: wall ${wall}s  physical reads $((r1-r0))  rows ${rows}"
  rm -rf sm2_out
}

base=5000000000
for i in 1 2 3 4; do
  ./gen/gen -rows 1000000 -cards 100000000 -card-base $((base + i*100000000)) -data s2_$i.dat > /dev/null 2>&1
done
log "generated four 1M-row files of never-seen cards"
wait_healthy

log "=== shared_buffers 3GB ==="
run "3GB-1" s2_1.dat
run "3GB-2" s2_2.dat

log "=== raising to 7GB ==="
docker exec tok-pg psql -U postgres -q \
  -c "ALTER SYSTEM SET shared_buffers = '7GB';" \
  -c "ALTER SYSTEM SET effective_cache_size = '10GB';" \
  -c "ALTER SYSTEM SET effective_io_concurrency = 200;" >/dev/null
docker restart tok-pg >/dev/null
wait_healthy
log "now shared_buffers=$(docker exec tok-pg psql -U postgres -tA -c 'SHOW shared_buffers')"

run "7GB-1" s2_3.dat
run "7GB-2" s2_4.dat

rm -f s2_1.dat s2_2.dat s2_3.dat s2_4.dat
log "DONE"
