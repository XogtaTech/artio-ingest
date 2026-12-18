#!/bin/sh
# Rebuild custody at a different partition count and measure minting.
#
#   repartition.sh <partitions> <label> <first_slice> <n_pipelines>
#
# DESTRUCTIVE: the partition count is baked into the table structure, so this
# drops custody's schema and shard store and recreates them. Every minted
# mapping is lost. Keyring is truncated too so both arms start from the same
# empty state — mint rate depends on vault depth, so arms are only comparable
# from zero.
#
# Why: at 8,192 values per request and four pipelines the dominant wait became
# LockManager (402 active) against SyncRep (2). Each transaction takes a
# relation lock per partition it touches, and a batch spans all of them, so the
# lock manager's own partition LWLocks contend. Fewer partitions should mean
# proportionally fewer lock acquisitions per transaction.
set -eu
P=$1; label=$2; first=$3; n=$4
CU=10.0.0.10; KR=10.0.0.11

echo "== stopping custody services"
ssh -n -o ConnectTimeout=30 b3 'for c in gateway tokenize vaultsvc hmacsvc; do docker rm -f $c >/dev/null 2>&1; done; exit 0'

echo "== dropping custody schema and shard store"
ssh -n -o ConnectTimeout=60 b1 "docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local \
  psql -h $CU -U postgres -d tokenization -q -v ON_ERROR_STOP=1 \
  -c 'DROP TABLE IF EXISTS pan_index CASCADE; DROP TABLE IF EXISTS vault CASCADE; DROP TABLE IF EXISTS delta_watermark CASCADE;'"
ssh -n -o ConnectTimeout=30 b3 'docker volume rm -f xogta-shards >/dev/null 2>&1; exit 0'

echo "== emptying keyring so both arms start level"
ssh -n -o ConnectTimeout=60 b1 "docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local \
  psql -h $KR -U postgres -d keyring -q -v ON_ERROR_STOP=1 \
  -c 'TRUNCATE subject CASCADE; TRUNCATE dataset_sighting CASCADE;'"

echo "== rebuilding custody at $P partitions"
ssh -n -o ConnectTimeout=300 b3 "cd /opt/xogta/solo && PARTITIONS=$P sh up-multi.sh role-custody $CU" 2>&1 | tail -3

echo "== restarting keyvaultd (its resolve index must forget the truncated subjects)"
ssh -n -o ConnectTimeout=300 b2 'docker restart keyvaultd >/dev/null 2>&1
for i in $(seq 1 90); do curl -s -o /dev/null --max-time 3 http://127.0.0.1:18090/ >/dev/null 2>&1 && break; sleep 2; done
sleep 5; echo "   keyvaultd live=$(curl -s -o /dev/null -w %{http_code} --max-time 5 http://127.0.0.1:18091/live)"'

echo "== verifying partition count"
ssh -n -o ConnectTimeout=30 b1 "docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local \
  psql -h $CU -U postgres -d tokenization -qtAc \
  \"SELECT count(*) FROM pg_inherits WHERE inhparent = 'pan_index'::regclass\"" | sed 's/^/   partitions: /'

echo "== minting: $n pipelines x 2M rows, 8192 values per request"
ssh -n -o ConnectTimeout=900 b1 "cd /opt/xogta/solo && MIN_PER_REQUEST=8192 DECODE_WORKERS=$((112/n)) \
  sh run-mint.sh $label $CU $KR $first $n -keyring-concurrency 128" 2>&1 | grep -E "^$label|commits:" | sed 's/^/   /'

echo "== dominant waits at the end"
ssh -n -o ConnectTimeout=30 b3 "docker exec custody-primary psql -U postgres -qtA -F'|' -c \
  \"SELECT coalesce(wait_event,'none'), count(*) FROM pg_stat_activity WHERE datname='tokenization' AND state='active' GROUP BY 1 ORDER BY 2 DESC LIMIT 4\"" 2>/dev/null | sed 's/^/   /'
ssh -n -o ConnectTimeout=20 b1 'docker ps -q | xargs -r docker rm -f >/dev/null 2>&1; exit 0'
