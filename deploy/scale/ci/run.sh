#!/usr/bin/env bash
# The scale test at CI size: real extraction, real tokenisation, a real lake,
# on one GitHub-hosted runner (4 vCPU, 16 GB) in well under an hour.
#
#   run.sh up        the lake (S3 + an Iceberg REST catalog), the source Postgres,
#                    Artio Keyring and Artio Custody, each from its release tag
#   run.sh data      the card feed (EBCDIC unload) and the customer profile (Postgres)
#   run.sh ingest    both pipelines through artio-run, each timed
#   run.sh check     correctness, throughput and the regression gate (check.py)
#   run.sh down      every container this script started, and nothing else
#
# Several steps in one call run in order: run.sh up data ingest check.
#
# What it reads from the environment (the workflow sets these):
#   SCALE_CI_SIZE        ci (the nightly's: 1,000,000 customers, 2,000,000 card
#                        transactions) or large (5,000,000 and 10,000,000); or
#                        SCALE_CI_CUSTOMERS / SCALE_CI_TXN to set the counts directly
#   SCALE_CI_WORK        where everything is written (default ./.scale-ci)
#   SCALE_CI_KEYRING_DUMP  a pg_dump of the keyring's database: up-keyring then restores a
#                        vault from it in place of making an empty one (qualification/vaults.sh)
#   ARTIO_BIN            artio-run, artio-extract and artio-load, built from this checkout
#   KEYRING_SRC          an artio-keyring checkout at its release tag
#   CUSTODY_SRC          an artio-custody checkout at its release tag
#
# Every secret is generated here, into SCALE_CI_WORK/secrets (owner-only), and
# reaches each service as a file: Keyring and Custody read every secret from a
# file (their default since v1.3.0 and v1.2.0; Keyring is also given
# -require-secret-files), the extract its three through *_FILE, and the source
# DSN and the lake's key are file: references. No -allow-env-secrets anywhere.
# Nothing is printed.
#
# Artio Custody's test environment names its containers tok-*, and starts by
# removing any it finds, so `up` must never run on a machine where another
# Custody test environment is up. On a fresh CI runner there is none.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
WORK=${SCALE_CI_WORK:-$PWD/.scale-ci}
mkdir -p "$WORK"; WORK=$(cd "$WORK" && pwd)
SECRETS="$WORK/secrets"
BIN=${ARTIO_BIN:-$WORK/bin}

case "${SCALE_CI_SIZE:-ci}" in
  ci)    CUSTOMERS=${SCALE_CI_CUSTOMERS:-1000000};  TXN=${SCALE_CI_TXN:-2000000} ;;
  large) CUSTOMERS=${SCALE_CI_CUSTOMERS:-5000000};  TXN=${SCALE_CI_TXN:-10000000} ;;
  *)     CUSTOMERS=${SCALE_CI_CUSTOMERS:?SCALE_CI_SIZE is ci or large, or set SCALE_CI_CUSTOMERS}
         TXN=${SCALE_CI_TXN:?set SCALE_CI_TXN too} ;;
esac
# Distinct cards: the demo's proportion, a card for every two transactions or
# so, which makes most of the feed's PANs new to the vault (a cold mint).
CARDS=${SCALE_CI_CARDS:-$((TXN / 2))}
BUSINESS_DATE=2026-09-01; STAMP=20260901

# Ports on 127.0.0.1. The Custody ones are its test environment's own.
LAKE_PORT=${SCALE_CI_LAKE_PORT:-9000}
CATALOG_PORT=${SCALE_CI_CATALOG_PORT:-8182}
SOURCE_PORT=${SCALE_CI_SOURCE_PORT:-5433}
KEYRING_PORT=${SCALE_CI_KEYRING_PORT:-18090}
CUSTODY_BATCH_PORT=18081; CUSTODY_GATEWAY_PORT=18500

# Container and network names: all scale-ci-*, so a machine running the
# platform demo keeps its own; only Custody's test environment fixes its own
# (tok-*), as the header says.
NET=scale-ci
LAKE=scale-ci-lake; CATALOG=scale-ci-catalog; SOURCE=scale-ci-source
KEYRINGD=scale-ci-keyringd; FWD=scale-ci-custody-batch
# By its digest: the forwarder is part of what is measured here, and changes with the rest of it alone.
SOCAT_IMAGE=alpine/socat@sha256:c20bdf9720e300a0bf4995b28f795e45ff76ad1ad154a659e8e5f4e8e91e9ef6
KEYRING_NET=scale-ci-keyring

# SCALE_CI_TMPFS=1 keeps the lake's and the source's data in memory: for a
# rehearsal on a machine whose Docker disk is short, at a small size. Off,
# they are in the containers' own storage, removed with them by `down`.
TMPFS_LAKE=(); TMPFS_SOURCE=()
if [ "${SCALE_CI_TMPFS:-0}" = 1 ]; then
  TMPFS_LAKE=(--tmpfs "/data:rw,size=1g"); TMPFS_SOURCE=(--tmpfs "/var/lib/postgresql/data:rw,size=1g")
fi
now() { python3 -c 'import time; print(f"{time.time():.3f}")'; }

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()  { printf '   %s\n' "$*"; }
die() { echo "run.sh: $*" >&2; exit 1; }
wait_http() {  # <url> <what> [tries]
  for _ in $(seq 1 "${3:-90}"); do curl -sf "$1" >/dev/null 2>&1 && return 0; sleep 2; done
  die "$2 did not come up ($1)"
}
secret() {  # <file>: a new random value, written once, owner-only
  [ -s "$SECRETS/$1" ] || (umask 077; openssl rand -hex 32 > "$SECRETS/$1")
}

# ---------------------------------------------------------------- secrets --
secrets() {
  mkdir -p "$SECRETS"; chmod 700 "$SECRETS"
  secret lake-key; secret source-password; secret fpe-key
  # The batch door is inside the CDE and unauthenticated; the extract still
  # takes its credential as a file, as it takes every secret by default.
  [ -s "$SECRETS/vault-auth" ] || (umask 077; echo batch-door-in-cde > "$SECRETS/vault-auth")
  mkdir -p "$SECRETS/keyring"; chmod 700 "$SECRETS/keyring"
  for s in kek kek-restricted capability api-token; do secret "keyring/$s"; done
  (umask 077
   # The lake: the gateway's root credential and the catalog's, as env files
   # docker reads; the S3 key alone for the catalogs file's file: reference;
   # a curl config for making the bucket, so no key is on a command line.
   k=$(cat "$SECRETS/lake-key")
   printf 'ROOT_ACCESS_KEY=scaleci\nROOT_SECRET_KEY=%s\n' "$k" > "$SECRETS/lake.env"
   printf 'AWS_ACCESS_KEY_ID=scaleci\nAWS_SECRET_ACCESS_KEY=%s\nAWS_REGION=us-east-1\n' "$k" > "$SECRETS/catalog.env"
   printf 'user = "scaleci:%s"\n' "$k" > "$SECRETS/lake.curl"
   printf 'POSTGRES_PASSWORD=%s\n' "$(cat "$SECRETS/source-password")" > "$SECRETS/source.env"
   printf 'postgres://scaleci:%s@127.0.0.1:%s/source?sslmode=disable\n' \
     "$(cat "$SECRETS/source-password")" "$SOURCE_PORT" > "$SECRETS/source-dsn"
   # Keyring's test environment fixes its database password (dev); the DSN
   # is still handed over as a file, as a deployment would.
   printf 'postgres://postgres:dev@scale-ci-keyring-primary:5432/artio_keyring?sslmode=disable&pool_max_conns=160\n' \
     > "$SECRETS/keyring/dsn")
  # What artio-run is given: the tokenisation endpoints, and the extract's
  # three secrets as files. It refuses a secret in a plain variable unless run
  # with -allow-env-secrets, which this test never is. One machine, the
  # services on its loopback over plain http: the development exception, which
  # Artio refuses unless it is asked for.
  cat > "$WORK/tools.env" <<EOF
export ARTIO_ALLOW_LOOPBACK_HTTP=1 LOG_FORMAT=json
export ARTIO_VAULT_URI="http://127.0.0.1:$CUSTODY_BATCH_PORT" ARTIO_VAULT_PATH=/v1/batch/tokenize
export ARTIO_VAULT_AUTH_FILE="$SECRETS/vault-auth"
export ARTIO_KEYRING_URI="http://127.0.0.1:$KEYRING_PORT"
export ARTIO_KEYRING_AUTH_FILE="$SECRETS/keyring/api-token"
export ARTIO_FPE_KEY_FILE="$SECRETS/fpe-key"
export ARTIO_CATALOGS_FILE="$WORK/catalogs.json"
EOF
  # The catalogs file the contracts' scale-lake resolves through.
  cat > "$WORK/catalogs.json" <<EOF
{
  "scale-lake": {
    "kind": "rest",
    "warehouse": "s3://warehouse/",
    "access": "readwrite",
    "egress": "permitted",
    "properties": {
      "uri": "http://127.0.0.1:$CATALOG_PORT",
      "s3.endpoint": "http://127.0.0.1:$LAKE_PORT",
      "s3.access-key-id": "scaleci",
      "s3.path-style-access": "true",
      "s3.region": "us-east-1"
    },
    "propertiesRef": {
      "s3.secret-access-key": "file:$SECRETS/lake-key"
    }
  }
}
EOF
}

# --------------------------------------------------------------------- up --
up_lake() {
  say "lake"
  docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null
  # The same gateway and catalog the platform demo runs (deploy/blogstack).
  docker run -d --name "$LAKE" --network "$NET" -p "127.0.0.1:$LAKE_PORT:9000" \
    --env-file "$SECRETS/lake.env" ${TMPFS_LAKE[@]+"${TMPFS_LAKE[@]}"} --entrypoint /bin/sh \
    versity/versitygw:v1.11.0 -c 'mkdir -p /data && exec versitygw --port :9000 posix /data' >/dev/null
  # As deploy/blogstack runs it: the gateway will not serve a directory that
  # is missing. Its root credential comes from the env file
  # (ROOT_ACCESS_KEY, ROOT_SECRET_KEY), not the command line.
  for _ in $(seq 1 60); do curl -s -o /dev/null "http://127.0.0.1:$LAKE_PORT" && break; sleep 1; done
  curl -sf -o /dev/null -K "$SECRETS/lake.curl" --aws-sigv4 aws:amz:us-east-1:s3 \
    -X PUT "http://127.0.0.1:$LAKE_PORT/warehouse" ||
    { docker logs --tail 30 "$LAKE" >&2; die "could not create the warehouse bucket"; }
  docker run -d --name "$CATALOG" --network "$NET" -p "127.0.0.1:$CATALOG_PORT:8181" \
    --env-file "$SECRETS/catalog.env" \
    -e CATALOG_WAREHOUSE=s3://warehouse/ -e CATALOG_IO__IMPL=org.apache.iceberg.aws.s3.S3FileIO \
    -e CATALOG_S3_ENDPOINT="http://$LAKE:9000" -e CATALOG_S3_PATH__STYLE__ACCESS=true \
    apache/iceberg-rest-fixture:latest >/dev/null
  wait_http "http://127.0.0.1:$CATALOG_PORT/v1/config" "the Iceberg REST catalog"
  ok "S3 on :$LAKE_PORT, catalog on :$CATALOG_PORT"
}

up_source() {
  say "source Postgres"
  docker run -d --name "$SOURCE" -p "127.0.0.1:$SOURCE_PORT:5432" \
    --env-file "$SECRETS/source.env" -e POSTGRES_USER=scaleci -e POSTGRES_DB=source \
    ${TMPFS_SOURCE[@]+"${TMPFS_SOURCE[@]}"} --shm-size 1g \
    postgres:17-alpine -c fsync=off -c synchronous_commit=off -c full_page_writes=off >/dev/null
  # Over TCP: the image's temporary init server answers on the socket only,
  # and a check there passes before the real server has started.
  local up=""
  for _ in $(seq 1 90); do
    docker exec "$SOURCE" pg_isready -h 127.0.0.1 -U scaleci -d source -q 2>/dev/null && { up=1; break; }
    sleep 1
  done
  [ -n "$up" ] || { docker logs --tail 30 "$SOURCE" >&2; die "source Postgres did not come up"; }
  ok "on :$SOURCE_PORT"
}

# Keyring's database: a primary with a synchronous standby, the only shape in
# which Keyring will mint a key. The steps and settings of Keyring's own
# deploy/testenv/up.sh at v1.2.0, with one difference: ready means the primary
# answers over TCP. That script asks pg_isready over the socket, which the
# image's temporary init server answers too, so on a fast machine (a CI
# runner) its pg_basebackup reached the primary mid-restart and was refused.
up_keyring_db() {
  local net=scale-ci-keyring pri=scale-ci-keyring-primary sby=scale-ci-keyring-standby vol=scale-ci-keyring-standby-data
  local img=postgres:17-alpine
  docker rm -f "$sby" "$pri" >/dev/null 2>&1 || true
  docker volume rm -f "$vol" >/dev/null 2>&1 || true
  docker network inspect "$net" >/dev/null 2>&1 || docker network create "$net" >/dev/null
  docker run -d --name "$pri" --network "$net" -e POSTGRES_PASSWORD=dev -e POSTGRES_DB=artio_keyring \
    "$img" -c wal_level=replica -c max_wal_senders=8 -c hot_standby=on -c synchronous_commit=on >/dev/null
  pg_tcp() { docker exec "$1" pg_isready -h 127.0.0.1 -U postgres -q 2>/dev/null; }
  for _ in $(seq 1 90); do pg_tcp "$pri" && break; sleep 1; done
  pg_tcp "$pri" || die "Keyring's primary did not come up"
  docker exec "$pri" sh -c "echo 'host replication all all scram-sha-256' >> /var/lib/postgresql/data/pg_hba.conf"
  docker exec "$pri" psql -U postgres -q -c "SELECT pg_reload_conf();" >/dev/null
  docker volume create "$vol" >/dev/null
  docker run --rm --network "$net" -e PGPASSWORD=dev -v "$vol":/data "$img" sh -c "rm -rf /data/* &&
    pg_basebackup -h $pri -U postgres -D /data -Fp -Xs -R -S standby1 -C >/dev/null &&
    echo \"primary_conninfo = 'host=$pri user=postgres password=dev application_name=standby1'\" >> /data/postgresql.auto.conf" ||
    die "Keyring's standby could not be cloned"
  docker run --rm -v "$vol":/d "$img" sh -c 'chown -R postgres:postgres /d && chmod 0700 /d'
  docker run -d --name "$sby" --network "$net" --user postgres -v "$vol":/var/lib/postgresql/data "$img" >/dev/null
  for _ in $(seq 1 60); do pg_tcp "$sby" && break; sleep 1; done
  # Synchronous only now that a standby streams: set earlier, every commit blocks.
  docker exec "$pri" psql -U postgres -q -c "ALTER SYSTEM SET synchronous_standby_names = 'standby1';" >/dev/null
  docker exec "$pri" psql -U postgres -q -c "SELECT pg_reload_conf();" >/dev/null
  local state=""
  for _ in $(seq 1 30); do
    state=$(docker exec "$pri" psql -U postgres -tA -c \
      "SELECT sync_state FROM pg_stat_replication WHERE application_name='standby1'" 2>/dev/null || true)
    [ "$state" = sync ] && break; sleep 1
  done
  [ "$state" = sync ] || die "Keyring's standby is not synchronous (${state:-none})"
  ok "database: primary with a synchronous standby"
}

up_keyring() {
  say "Artio Keyring ($(git -C "${KEYRING_SRC:?set KEYRING_SRC}" describe --tags --always 2>/dev/null))"
  up_keyring_db
  docker build -q -f "$KEYRING_SRC/deploy/Dockerfile" -t scale-ci/artio-keyringd "$KEYRING_SRC" >/dev/null
  if [ -n "${SCALE_CI_KEYRING_DUMP:-}" ]; then
    docker exec -i scale-ci-keyring-primary pg_restore -U postgres -d artio_keyring --no-owner --exit-on-error \
      --single-transaction < "$SCALE_CI_KEYRING_DUMP" || die "the keyring's dump could not be restored"
    ok "database restored from a dump"
  fi
  start_keyring
}

# The daemon, with the keys that lie in secrets/keyring now. kek-version and
# kek-prior are there once a KEK was rotated (qualification/vaults.sh).
start_keyring() {
  docker rm -f -v "$KEYRINGD" >/dev/null 2>&1 || true
  # The scratch image runs as 65532 and reads its secrets as that user.
  sudo_or() { if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then sudo "$@"; else "$@"; fi; }
  K="$WORK/keyring-secrets"; sudo_or rm -rf "$K"; cp -R "$SECRETS/keyring" "$K"
  # Where this user cannot hand them over (Docker Desktop, no sudo), the
  # files stay owner-only and the VM's file sharing maps their owner.
  sudo_or chown -R 65532:65532 "$K" 2>/dev/null || true
  files=(-v "$K:/run/secrets:ro"
         -e ARTIO_KEYRING_DSN_FILE=/run/secrets/dsn
         -e ARTIO_KEYRING_KEK_FILE=/run/secrets/kek
         -e ARTIO_KEYRING_KEK_RESTRICTED_FILE=/run/secrets/kek-restricted
         -e ARTIO_KEYRING_RESTRICTED_CAPABILITY_FILE=/run/secrets/capability
         -e ARTIO_KEYRING_API_TOKEN_FILE=/run/secrets/api-token)
  [ ! -s "$SECRETS/keyring/kek-prior" ] || files+=(-e ARTIO_KEYRING_KEK_PRIOR_FILE=/run/secrets/kek-prior)
  local version=1
  [ ! -s "$SECRETS/keyring/kek-version" ] || version=$(cat "$SECRETS/keyring/kek-version")
  docker run --rm --network "$KEYRING_NET" --user 65532:65532 --cap-add IPC_LOCK --ulimit memlock=-1:-1 \
    "${files[@]}" scale-ci/artio-keyringd -migrate -require-secret-files >/dev/null
  docker run -d --name "$KEYRINGD" --network "$KEYRING_NET" -p "127.0.0.1:$KEYRING_PORT:18090" \
    --user 65532:65532 --cap-add IPC_LOCK --ulimit memlock=-1:-1 --memory 4g \
    --mount type=tmpfs,destination=/idx,tmpfs-mode=1777 "${files[@]}" \
    scale-ci/artio-keyringd -addr :18090 -admin-addr :18091 -index /idx/resolve.idx -kek-version "$version" \
    -require-secret-files -dev-allow-plaintext >/dev/null
  for _ in $(seq 1 90); do curl -sf "http://127.0.0.1:$KEYRING_PORT/readyz" | grep -q '"ready":true' && break; sleep 2; done
  curl -sf "http://127.0.0.1:$KEYRING_PORT/readyz" | grep -q '"ready":true' ||
    { docker logs --tail 30 "$KEYRINGD" >&2; die "Artio Keyring is not ready"; }
  ok "on :$KEYRING_PORT, secrets from files"
}

up_custody() {
  say "Artio Custody ($(git -C "${CUSTODY_SRC:?set CUSTODY_SRC}" describe --tags --always 2>/dev/null))"
  # Custody's own test environment: Vault, a replicated Postgres, every
  # service in its own container on segmented networks, every credential a
  # file (-require-secret-files). It builds its images from this checkout.
  #
  # Its readiness check has the race described at up_keyring_db: pg_isready
  # passes on the image's temporary init server, and the next statement (the
  # pg_hba reload, or the base backup) meets the primary mid-restart. The
  # script starts by tearing down what it made, and its image builds are
  # cached after the first try, so a failure in its Postgres section is met
  # by running it again.
  #
  # At v1.2.0 the race lost three tries in a row on a runner, so the script
  # also runs with a docker shim first on its PATH that sends each of its
  # pg_isready checks over TCP, which the init server does not listen on:
  # ready then means the real server, as up_keyring_db does it. Everything
  # else passes through unchanged.
  #
  # The forwarder is on its network and mounts its CA, so it goes first.
  docker rm -f "$FWD" >/dev/null 2>&1 || true
  local try shim="$WORK/custody-shim"
  mkdir -p "$shim"
  cat > "$shim/docker" <<SHIM
#!/usr/bin/env bash
if [ "\${1:-}" = exec ] && [ "\${3:-}" = pg_isready ]; then
  set -- "\$1" "\$2" "\$3" -h 127.0.0.1 "\${@:4}"
fi
exec $(command -v docker) "\$@"
SHIM
  chmod 755 "$shim/docker"
  for try in 1 2 3; do
    if (cd "$CUSTODY_SRC" && PATH="$shim:$PATH" bash deploy/testenv/up.sh >"$WORK/custody-up.log" 2>&1); then break; fi
    # Only a failure inside its Postgres section is the race; anything else stops here.
    if [ "$try" = 3 ] || [ "$(grep -o '== [a-z ]*' "$WORK/custody-up.log" | tail -1)" != "== postgres" ]; then
      tail -40 "$WORK/custody-up.log" >&2; die "Artio Custody's test environment did not come up"
    fi
    ok "its Postgres was still restarting from init; again"
  done
  # The batch door, tokenizesvc's /v1/batch/tokenize, inside the CDE network;
  # forwarded to the host, where the extract runs, as the demo does. The link
  # to tok-tokenize is https, and the forwarder is its client: it verifies the
  # certificate and name against the test environment's CA (the tok-ca
  # volume) and serves the door as plain http on loopback only. From Artio
  # Custody v1.6.5 tokenize answers only a caller with a certificate its CA
  # signed, and the test environment makes the forwarder's (tok-client-batch);
  # an older release has no such volume.
  local mounts=(-v tok-ca:/etc/tok-ca:ro) link="openssl:tok-tokenize:8081,cafile=/etc/tok-ca/ca.pem,verify=1"
  if docker volume inspect tok-client-batch >/dev/null 2>&1; then
    mounts+=(-v tok-client-batch:/etc/tok-client:ro)
    link="$link,cert=/etc/tok-client/client.pem,key=/etc/tok-client/client.key"
  fi
  docker run -d --name "$FWD" --network tok-app "${mounts[@]}" -p "127.0.0.1:$CUSTODY_BATCH_PORT:8081" \
    "$SOCAT_IMAGE" tcp-listen:8081,fork,reuseaddr "$link" >/dev/null
  wait_http "http://127.0.0.1:$CUSTODY_GATEWAY_PORT/health" "Artio Custody's gateway"
  wait_http "http://127.0.0.1:$CUSTODY_BATCH_PORT/health" "Artio Custody's batch door"
  ok "gateway on :$CUSTODY_GATEWAY_PORT, batch door on :$CUSTODY_BATCH_PORT"
}

# ------------------------------------------------------------------- data --
data() {
  say "data: $CUSTOMERS customers, $TXN card transactions over $CARDS cards"
  mkdir -p "$WORK/landing" "$WORK/data" "$WORK/gen"
  (cd "$REPO/deploy/platform-demo" &&
   go build -o "$WORK/gen/gen-txn" ./gen-txn && go build -o "$WORK/gen/gen-customers" ./gen-customers)
  t0=$(date +%s)
  # The feed as a mainframe hands it over, with the control file its sender
  # writes after it: name, count, size and digest, which the run reconciles.
  rm -f "$WORK"/landing/card_txn_*
  "$WORK/gen/gen-txn" -rows "$TXN" -customers "$CUSTOMERS" -cards "$CARDS" -day 1 -layout 2 \
    -data "$WORK/landing/card_txn_$STAMP.dat" -copybook "$WORK/data/card_txn_v2.cpy" \
    -marker "$WORK/landing/card_txn_$STAMP.ctl" 2>&1 | tail -1
  # The profile, into Postgres.
  cols=$(sed -n '/^var columns = \[\]string{/,/^}/p' "$REPO/deploy/platform-demo/gen-customers/main.go" |
         grep -o '"[A-Z0-9_]*"' | tr -d '"' | tr '[:upper:]' '[:lower:]')
  [ "$(echo "$cols" | wc -l)" -eq 50 ] || die "gen-customers no longer has the 50 columns the contract names"
  ddl=$(echo "$cols" | awk '{ printf "%s%s %s", (NR > 1 ? ", " : ""), $1, ($1 == "customer_id" ? "bigint primary key" : "text") }')
  docker exec -i "$SOURCE" psql -q -v ON_ERROR_STOP=1 -U scaleci -d source <<SQL
DROP TABLE IF EXISTS customer_profile;
CREATE TABLE customer_profile ($ddl);
SQL
  "$WORK/gen/gen-customers" -rows "$CUSTOMERS" -out - 2>/dev/null |
    docker exec -i "$SOURCE" psql -q -v ON_ERROR_STOP=1 -U scaleci -d source \
      -c "\\copy customer_profile FROM STDIN WITH (FORMAT csv)"
  docker exec "$SOURCE" psql -q -U scaleci -d source -c "ANALYZE customer_profile" >/dev/null
  n=$(docker exec "$SOURCE" psql -tA -U scaleci -d source -c "select count(*) from customer_profile")
  [ "$n" = "$CUSTOMERS" ] || die "loaded $n customers, wanted $CUSTOMERS"
  printf '{"customers": %s, "card_txn": %s, "cards": %s, "seconds": %s}\n' \
    "$CUSTOMERS" "$TXN" "$CARDS" "$(( $(date +%s) - t0 ))" > "$WORK/data/sizes.json"
  ok "feed $(du -h "$WORK/landing/card_txn_$STAMP.dat" | cut -f1), profile $n rows ($(( $(date +%s) - t0 ))s)"
}

# ----------------------------------------------------------------- ingest --
ingest() {
  for t in artio-run artio-extract artio-load; do [ -x "$BIN/$t" ] || die "$BIN/$t is missing; build the tools first"; done
  mkdir -p "$WORK/results"
  (
    cd "$WORK"
    # shellcheck source=/dev/null # written by secrets() above
    . "$WORK/tools.env"
    : > "$WORK/results/timings.jsonl"
    for p in card-txn customer-profile; do
      say "ingest $p"
      args=(); [ "$p" = card-txn ] && args=(-marker "landing/card_txn_$STAMP.ctl")
      t0=$(now)
      rc=0
      "$BIN/artio-run" run "$HERE/contracts/$p.yaml" -state "$WORK/state" -bin-dir "$BIN" \
        -business-date "$BUSINESS_DATE" ${args[@]+"${args[@]}"} > "$WORK/results/$p.log" 2>&1 || rc=$?
      t1=$(now); secs=$(awk "BEGIN { printf \"%.3f\", $t1 - $t0 }")
      printf '{"pipeline": "%s", "exit_code": %s, "seconds": %s}\n' "$p" "$rc" "$secs" >> "$WORK/results/timings.jsonl"
      if [ "$rc" -ne 0 ]; then tail -40 "$WORK/results/$p.log" >&2; die "artio-run $p exited $rc"; fi
      ok "${secs}s"
    done
  )
}

# ------------------------------------------------------------------ check --
check() {
  say "check"
  python3 "$HERE/check.py" --work "$WORK" --size "${SCALE_CI_SIZE:-ci}" --baseline "$HERE/baseline.json" \
    --catalog "http://127.0.0.1:$CATALOG_PORT" --s3 "127.0.0.1:$LAKE_PORT" \
    --source "$SOURCE" --keyring "http://127.0.0.1:$KEYRING_PORT" \
    --custody "http://127.0.0.1:$CUSTODY_GATEWAY_PORT"
}

# ------------------------------------------------------------------- down --
down() {
  say "down"
  docker rm -f -v "$FWD" "$KEYRINGD" "$SOURCE" "$CATALOG" "$LAKE" >/dev/null 2>&1 || true
  docker rm -f -v scale-ci-keyring-standby scale-ci-keyring-primary >/dev/null 2>&1 || true
  docker volume rm -f scale-ci-keyring-standby-data >/dev/null 2>&1 || true
  docker network rm scale-ci-keyring >/dev/null 2>&1 || true
  [ -n "${CUSTODY_SRC:-}" ] && (cd "$CUSTODY_SRC" && bash deploy/testenv/down.sh >/dev/null 2>&1) || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  docker image rm scale-ci/artio-keyringd >/dev/null 2>&1 || true
  # Owned by the keyring's user where up_keyring could hand them over.
  if [ -d "$WORK/keyring-secrets" ]; then
    rm -rf "$WORK/keyring-secrets" 2>/dev/null || sudo -n rm -rf "$WORK/keyring-secrets" 2>/dev/null || true
  fi
}

[ $# -gt 0 ] || { sed -n 2,13p "$0"; exit 2; }
secrets
for step in "$@"; do
  case "$step" in
    up)      up_lake; up_source; up_keyring; up_custody ;;
    up-lake) up_lake ;; up-source) up_source ;; up-keyring) up_keyring ;; up-custody) up_custody ;;
    start-keyring) start_keyring ;;
    data|ingest|check|down) "$step" ;;
    *) die "no step $step" ;;
  esac
done
