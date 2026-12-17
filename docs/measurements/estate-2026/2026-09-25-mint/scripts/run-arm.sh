#!/bin/sh
# One complete A/B arm, driven from the operator's machine.
#
#   run-arm.sh <label> <slice> [premint flags...]
#
# Empties both vaults, restarts the two services that cache an index in memory,
# resets the checkpoint counters, runs the premint, and reports what the WAL did.
# Doing this by hand once was enough: the delta_watermark re-seed and the
# service restarts are both easy to forget, and forgetting either turns a mint
# measurement into a resolve measurement or a refusal to start.
set -eu
label=$1; slice=$2; shift 2
CU=10.0.0.10; KR=10.0.0.11
SRC=b1; CUH=b3; KRH=b2

echo "== emptying both vaults"
ssh -o ConnectTimeout=30 $SRC "docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local \
  psql -h $CU -U postgres -d tokenization -q -v ON_ERROR_STOP=1 \
  -c 'TRUNCATE pan_index CASCADE; TRUNCATE vault CASCADE; TRUNCATE delta_watermark CASCADE; INSERT INTO delta_watermark (token_id) VALUES (0);'
docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local \
  psql -h $KR -U postgres -d keyring -q -v ON_ERROR_STOP=1 \
  -c 'TRUNCATE subject CASCADE; TRUNCATE dataset_sighting CASCADE;'"

echo "== restarting tokenize and keyvaultd (their indexes live in memory)"
ssh -o ConnectTimeout=30 $CUH 'docker restart tokenize >/dev/null; for i in $(seq 1 60); do curl -s -o /dev/null --max-time 3 http://127.0.0.1:9466/ready && break; sleep 2; done; echo "   tokenize ready=$(curl -s -o /dev/null -w %{http_code} --max-time 5 http://127.0.0.1:9466/ready)"'
ssh -o ConnectTimeout=30 $KRH 'docker restart keyvaultd >/dev/null; for i in $(seq 1 60); do curl -s -o /dev/null --max-time 3 http://127.0.0.1:18091/ready && break; sleep 2; done; echo "   keyvaultd ready=$(curl -s -o /dev/null -w %{http_code} --max-time 5 http://127.0.0.1:18091/ready)"'

ssh -o ConnectTimeout=15 $CUH "docker exec custody-primary psql -U postgres -qtAc \"SELECT pg_stat_reset_shared('checkpointer')\" >/dev/null"
ssh -o ConnectTimeout=15 $KRH "docker exec keyring-primary psql -U postgres -qtAc \"SELECT pg_stat_reset_shared('checkpointer')\" >/dev/null"

echo "== premint slice-$slice ${*:-(defaults)}"
ssh -o ConnectTimeout=20 $SRC "cd /opt/xogta/solo && nohup sh ab-premint.sh '$label' $CU $KR $slice $* > /srv/xogta/results/ab-$label.log 2>&1 & echo '   running'"
