#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# Does the working set explain the reads?
#
# 81% of a minting run sits in IO/DataFileRead, and the arithmetic agrees:
# pan_index is 6.5GB and vault 4.4GB against shared_buffers of 3GB, so a random
# lookup misses cache and goes to disk. 11.2M physical block reads, ~90GB, at a
# buffer hit ratio of 96-98% -- on random access the few per cent that miss are
# the whole cost.
#
# Measured on the resolve path, which does not drift: every card is already in
# the vault, the runs insert nothing, and three warm arms agreed within 1.4%
# earlier today. It is also the read-heaviest path, which is what a buffer cache
# is for.
#
# Everything here is restored on any exit, including a kill.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp
export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key}
export SNOOK_VAULT_URI=http://localhost:18081
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=${SNOOK_VAULT_AUTH:?vault credential}
TOK='[{"name":"card_number","class":"pci","mode":"vault-token"},{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
log() { print -r -- "[$(date +%H:%M:%S)] $*" }

restore() {
  log "restoring primary settings"
  docker exec tok-pg psql -U postgres -q \
    -c "ALTER SYSTEM SET shared_buffers = '3GB';" \
    -c "ALTER SYSTEM SET effective_cache_size = '8GB';" \
    -c "ALTER SYSTEM RESET effective_io_concurrency;" >/dev/null 2>&1
  docker restart tok-pg >/dev/null 2>&1
  for _ in $(seq 1 60); do docker exec tok-pg pg_isready -U postgres -q 2>/dev/null && break; sleep 1; done
  docker restart tok-tokenize >/dev/null 2>&1
  sleep 8
  log "restored: shared_buffers=$(docker exec tok-pg psql -U postgres -tA -c 'SHOW shared_buffers')"
}
trap restore EXIT INT TERM

hits() {
  docker exec tok-pg psql -U postgres -d tokenization -tA -c \
    "SELECT round(100.0*sum(idx_blks_hit)/nullif(sum(idx_blks_hit)+sum(idx_blks_read),0),2)||'% idx hit, '||sum(idx_blks_read)||' idx reads' FROM pg_statio_user_tables WHERE relname LIKE 'pan_index%' OR relname LIKE 'vault%';" 2>/dev/null
}

run() {
  local label=$1
  rm -rf sb_out; mkdir -p sb_out
  /usr/bin/time -l ./snook-extract-fixed unload -copybook cust.cpy -data sb.dat \
    -out sb_out/f.parquet -manifest sb.mf.json -table b.t \
    -decode-workers 8 -shard-bytes 134217728 -tokenize "$TOK" \
    > sb.out 2> sb.time
  wall=$(grep real sb.time | tr -s ' ' | sed 's/^ *//' | awk '{print $1}')
  rows=$(python3 -c "import json;print(json.load(open('sb.mf.json'))['output']['rows'])")
  log "$label: wall ${wall}s  rows ${rows}  [$(hits)]"
  rm -rf sb_out
}

./gen/gen -rows 5000000 -cards 1000000 -data sb.dat > /dev/null 2>&1
log "generated 5M rows over cards the vault already holds"

log "=== shared_buffers 3GB (as configured) ==="
run "  warm-up          "
run "  baseline 1       "
run "  baseline 2       "

log "=== raising to 7GB, effective_io_concurrency 200 ==="
docker exec tok-pg psql -U postgres -q \
  -c "ALTER SYSTEM SET shared_buffers = '7GB';" \
  -c "ALTER SYSTEM SET effective_cache_size = '10GB';" \
  -c "ALTER SYSTEM SET effective_io_concurrency = 200;" >/dev/null
docker restart tok-pg >/dev/null
for _ in $(seq 1 60); do docker exec tok-pg pg_isready -U postgres -q 2>/dev/null && break; sleep 1; done
docker restart tok-tokenize >/dev/null
sleep 8
log "now: shared_buffers=$(docker exec tok-pg psql -U postgres -tA -c 'SHOW shared_buffers') eic=$(docker exec tok-pg psql -U postgres -tA -c 'SHOW effective_io_concurrency')"
log "standby still $(docker exec tok-pg psql -U postgres -tA -c "SELECT sync_state FROM pg_stat_replication WHERE application_name='standby1'")"

run "  warm-up          "
run "  raised 1         "
run "  raised 2         "

rm -f sb.dat
log "DONE"
