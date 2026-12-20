#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# remote_apply against on, for real this time.
#
# The first attempt could not change the setting: the container passes
# synchronous_commit on the command line, and ALTER SYSTEM cannot override that.
# A per-database setting can -- database beats command line in Postgres's
# precedence -- and it applies at connection time, so the tokenize service has
# to be restarted for its pool to pick it up.
#
# It bought a control pair instead: two runs of identical configuration over
# different fresh cards, 169.5s and 187.2s. Run-to-run variance is about 10%, so
# a difference smaller than that is not a result.
#
# The DR guarantee is identical in both arms. Both block the commit until the
# standby has the WAL; `on` waits for the standby's fsync, which is what makes
# promotion safe, and remote_apply additionally waits for replay, which only
# matters to queries running on the standby. There are none.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp
export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key}
export SNOOK_VAULT_URI=http://localhost:18081
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=${SNOOK_VAULT_AUTH:?vault credential}
BOTH='[{"name":"card_number","class":"pci","mode":"vault-token"},{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
log() { print -r -- "[$(date +%H:%M:%S)] $*" }

restore() {
  docker exec tok-pg psql -U postgres -q -c "ALTER DATABASE tokenization RESET synchronous_commit;" >/dev/null 2>&1
  docker restart tok-tokenize >/dev/null 2>&1
  sleep 6
  log "restored: service sees $(docker exec tok-pg psql -U postgres -d tokenization -tA -c "SELECT setting FROM pg_settings WHERE name='synchronous_commit'")"
}
trap restore EXIT INT TERM

use() {
  if [[ $1 == reset ]]; then
    docker exec tok-pg psql -U postgres -q -c "ALTER DATABASE tokenization RESET synchronous_commit;" >/dev/null
  else
    docker exec tok-pg psql -U postgres -q -c "ALTER DATABASE tokenization SET synchronous_commit = '$1';" >/dev/null
  fi
  docker restart tok-tokenize >/dev/null
  # Wait for it to answer again rather than guessing.
  for _ in $(seq 1 40); do
    curl -s -m 2 -o /dev/null http://localhost:18081/v1/batch/tokenize && break
    sleep 1
  done
  sleep 2
  log "level=$(docker exec tok-pg psql -U postgres -d tokenization -tA -c "SELECT setting FROM pg_settings WHERE name='synchronous_commit'") standby=$(docker exec tok-pg psql -U postgres -tA -c "SELECT sync_state FROM pg_stat_replication WHERE application_name='standby1'")"
}

run() {
  local label=$1 data=$2
  rm -rf ab2_out; mkdir -p ab2_out
  /usr/bin/time -l ./snook-extract unload -copybook cust.cpy -data "$data" \
    -out ab2_out/f.parquet -manifest ab2.mf.json -table b.t \
    -decode-workers 8 -shard-bytes 134217728 -tokenize "$BOTH" \
    > ab2.out 2> ab2.time
  wall=$(grep real ab2.time | tr -s ' ' | sed 's/^ *//' | awk '{print $1}')
  rows=$(python3 -c "import json;print(json.load(open('ab2.mf.json'))['output']['rows'])")
  log "$label: wall ${wall}s  rows ${rows}"
  rm -rf ab2_out
}

./gen/gen -rows 1000000 -cards 100000000 -card-base 600000000 -data ab2_a.dat > /dev/null 2>&1
./gen/gen -rows 1000000 -cards 100000000 -card-base 800000000 -data ab2_b.dat > /dev/null 2>&1
log "generated two 1M-row files of never-seen cards"

use on
run "on (standby fsync)  " ab2_a.dat

use reset
run "remote_apply (replay)" ab2_b.dat

rm -f ab2_a.dat ab2_b.dat
log "DONE"
