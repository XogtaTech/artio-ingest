#!/bin/sh
# The whole estate on one node, in containers.
#
# Each role gets its own network namespace, so every Postgres can sit on 5432
# and no port has to be renumbered. Teardown is one command, which is what makes
# a mint measurement repeatable: a cold vault is a fresh volume, not a box.
#
#   sh up.sh build     build the images (multi-stage; no source in them)
#   sh up.sh up        bring the estate up and verify it
#   sh up.sh down      remove everything, including volumes
set -eu

NET=${NET:-xogta}
PGIMG=${PGIMG:-postgres:17-alpine}
# Bind mounts, not named volumes: docker's volume root is on the OS disk, and
# putting Postgres there would measure the wrong drive. PG_ROOT is the NVMe
# reserved for commits, DATA_ROOT the one for bulk data and output.
PG_ROOT=${PG_ROOT:-/srv/pg}
DATA_ROOT=${DATA_ROOT:-/srv/xogta}
say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

# A synchronous pair: primary starts WITHOUT synchronous_standby_names, because
# with it set and no standby attached every commit blocks — including the ones
# pg_basebackup itself needs.
pg_pair() {
	name=$1 db=$2 shm=$3
	mkdir -p "$PG_ROOT/$name-primary" "$PG_ROOT/$name-standby"
	docker run -d --name "$name-primary" --network "$NET" \
		-e POSTGRES_PASSWORD=dev -e POSTGRES_DB="$db" \
		-v "$PG_ROOT/$name-primary:/var/lib/postgresql/data" \
		"$PGIMG" -c wal_level=replica -c max_wal_senders=8 -c hot_standby=on \
		-c shared_buffers="$shm" -c max_connections=1200 >/dev/null
	printf '  %s primary' "$name"
	for _ in $(seq 1 60); do
		docker exec "$name-primary" pg_isready -U postgres -q 2>/dev/null && break
		printf '.'; sleep 1
	done; printf ' up\n'
	docker exec "$name-primary" sh -c \
		"echo 'host replication all all scram-sha-256' >> /var/lib/postgresql/data/pg_hba.conf"
	docker exec "$name-primary" psql -U postgres -q -c "SELECT pg_reload_conf();" >/dev/null
	docker run --rm --network "$NET" -e PGPASSWORD=dev -v "$PG_ROOT/$name-standby:/data" "$PGIMG" sh -c \
		"rm -rf /data/* && pg_basebackup -h $name-primary -U postgres -D /data -Fp -Xs -R -S standby1 -C >/dev/null && \
		 echo \"primary_conninfo = 'host=$name-primary user=postgres password=dev application_name=standby1'\" >> /data/postgresql.auto.conf"
	docker run --rm -v "$PG_ROOT/$name-standby:/d" "$PGIMG" sh -c 'chown -R postgres:postgres /d && chmod 0700 /d'
	# The standby's settings must be at least the primary's, or recovery aborts:
	# "max_connections = 100 is a lower setting than on the primary server".
	# They are replayed from the primary's WAL, so they cannot simply differ.
	docker run -d --name "$name-standby" --network "$NET" --user postgres \
		-v "$PG_ROOT/$name-standby:/var/lib/postgresql/data" "$PGIMG" postgres \
		-c hot_standby=on -c max_connections=1200 -c shared_buffers="$shm" >/dev/null
	printf '  %s standby' "$name"
	for _ in $(seq 1 60); do
		docker exec "$name-standby" pg_isready -U postgres -q 2>/dev/null && break
		printf '.'; sleep 1
	done; printf ' up\n'
	# Only now, with a standby attached, is it safe to require one.
	docker exec "$name-primary" psql -U postgres -q \
		-c "ALTER SYSTEM SET synchronous_standby_names = 'standby1';" \
		-c "ALTER SYSTEM SET synchronous_commit = 'on';" \
		-c "SELECT pg_reload_conf();" >/dev/null
	state=$(docker exec "$name-primary" psql -U postgres -qtAc \
		"SELECT application_name||' '||state||' '||sync_state FROM pg_stat_replication")
	say "  $name replication: $state"
	case "$state" in *"streaming sync"*) ;; *) fail "$name: standby is not synchronous" ;; esac
}

cmd_build() {
	step "images"
	cd "${REPO_DIR:?set REPO_DIR to the source checkout}"
	for r in custody keyring source; do
		say "  building xogta-$r"
		docker build -q --platform "${PLATFORM:-linux/amd64}" \
			-f estate-lab/solo/Dockerfile.$r -t "xogta-$r:local" . >/dev/null
	done
	docker images --format '  {{.Repository}}:{{.Tag}} {{.Size}}' | grep xogta-
}

cmd_down() {
	for c in gateway tokenize vaultsvc hmacsvc keyvaultd seaweedfs \
	         custody-primary custody-standby keyring-primary keyring-standby; do
		docker rm -f "$c" >/dev/null 2>&1 || true
	done
	for v in xogta-shards xogta-keys xogta-run; do
		docker volume rm "$v" >/dev/null 2>&1 || true
	done
	rm -rf "$PG_ROOT"/custody-primary "$PG_ROOT"/custody-standby \
	       "$PG_ROOT"/keyring-primary "$PG_ROOT"/keyring-standby "$DATA_ROOT"/seaweed
	docker network rm "$NET" >/dev/null 2>&1 || true
	say "estate removed, volumes included"
}


# Key material. Generated here, mounted read-only; the format is
# purpose:version:hex, which is what the file provider expects.
make_keys() {
	docker volume create xogta-keys >/dev/null
	docker run --rm -v xogta-keys:/k alpine:3.20 sh -c '
		head -c 32 /dev/urandom | od -An -tx1 | tr -d " \n" | sed "s/^/k_index:1:/" > /k/hmac.key
		head -c 32 /dev/urandom | od -An -tx1 | tr -d " \n" | sed "s/^/dek:1:/"     > /k/dek.key
		head -c 32 /dev/urandom | od -An -tx1 | tr -d " \n" | sed "s/^/kek:1:/"     > /k/kek.key
		head -c 24 /dev/urandom | od -An -tx1 | tr -d " \n" > /k/vault.cred
		head -c 24 /dev/urandom | od -An -tx1 | tr -d " \n" > /k/source.cred
		head -c 16 /dev/urandom | od -An -tx1 | tr -d " \n" > /k/fpe.key
		# Owned by the uid that reads it: hmacsvc runs as root (it makes the
		# socket), custody services as 10001, keyvaultd as 10002.
		chown 0:0     /k/hmac.key   && chmod 0400 /k/hmac.key
		chown 10001:0 /k/dek.key    && chmod 0400 /k/dek.key
		chown 10002:0 /k/kek.key    && chmod 0400 /k/kek.key
		chown 10001:0 /k/vault.cred && chmod 0400 /k/vault.cred
		chmod 0444 /k/source.cred /k/fpe.key'
	say "  key material in volume xogta-keys"
}

# The vault admits one caller with one capability. vault:fetch is deliberately
# absent: the service refuses it without CDE attestation, and nothing in an
# extract needs to read a PAN back.
write_principals() {
	docker run --rm -v xogta-keys:/k alpine:3.20 sh -c '
		printf "{\"%s\":{\"name\":\"tokenize\",\"capabilities\":[\"vault:store\"],\"max_rows\":10000000,\"rate_per_second\":5000000,\"burst\":5000000}}" "$(cat /k/vault.cred)" > /k/vault-principals.json
		printf "{\"%s\":{\"name\":\"source-system\",\"capabilities\":[\"api:batch-tokenize\",\"api:tokenize\",\"api:lookup\"],\"max_rows\":10000000,\"rate_per_second\":5000000,\"burst\":5000000}}" "$(cat /k/source.cred)" > /k/gw-principals.json
		printf "{\"tokenize\":\"unused\",\"vault\":\"%s\"}" "$(cat /k/vault.cred)" > /k/gw-upstream.json
		chown 10001:0 /k/*.json && chmod 0400 /k/*.json'
	say "  principals written"
}

cmd_services() {
	step "key material"
	make_keys; write_principals

	step "schema and shards"
	# Only when absent: the generated SQL is plain CREATE TABLE, so applying it
	# to a database that already has the tables stops with "relation
	# \"pan_index\" already exists" and everything after it never runs.
	have=$(docker run --rm --network "$NET" -e PGPASSWORD=dev xogta-custody:local \
		psql -h custody-primary -U postgres -d tokenization -qtAc \
		"SELECT count(*) FROM pg_tables WHERE schemaname='public' AND tablename='pan_index'" 2>/dev/null || echo 0)
	if [ "${have:-0}" = "0" ]; then
		docker run --rm --network "$NET" -e PGPASSWORD=dev xogta-custody:local sh -c \
			"schemagen -partitions ${PARTITIONS:-64} | psql -h custody-primary -U postgres -d tokenization -q -v ON_ERROR_STOP=1" >/dev/null
	else
		say "  schema already present"
	fi
	docker volume create xogta-shards >/dev/null
	docker run --rm -v xogta-shards:/shards --user 0 xogta-custody:local \
		sh -c "shardinit -dir /shards -partitions ${PARTITIONS:-64} && chown -R 10001:10001 /shards" >/dev/null
	say "  ${PARTITIONS:-64} partitions, shards initialised"

	step "custody services"
	docker volume create xogta-run >/dev/null
	docker run -d --name hmacsvc --network "$NET" --cap-add IPC_LOCK --ulimit memlock=-1 \
		-v xogta-keys:/keys:ro -v xogta-run:/run/tok --user 0 \
		xogta-custody:local hmacsvc -key-file /keys/hmac.key -socket /run/tok/hmac.sock \
		-dev-allow-unprotected-memory >/dev/null
	sleep 2
	docker run -d --name vaultsvc --network "$NET" --cap-add IPC_LOCK --ulimit memlock=-1 -v xogta-keys:/keys:ro \
		xogta-custody:local vaultsvc -addr 0.0.0.0:8444 -admin-addr 0.0.0.0:9465 \
		-dsn "postgres://postgres:dev@custody-primary:5432/tokenization?sslmode=disable" \
		-key-file /keys/dek.key -current-dek 1 -principals /keys/vault-principals.json \
		-dev-allow-plaintext -dev-allow-unprotected-memory >/dev/null
	sleep 3
	docker run -d --name tokenize --network "$NET" --cap-add IPC_LOCK --ulimit memlock=-1 \
		-v xogta-keys:/keys:ro -v xogta-run:/run/tok -v xogta-shards:/shards --user 0 \
		xogta-custody:local sh -c 'tokenize -addr 0.0.0.0:8081 -admin-addr 0.0.0.0:9466 \
		-dsn "postgres://postgres:dev@custody-primary:5432/tokenization?sslmode=disable" \
		-hmac-socket /run/tok/hmac.sock -shard-dir /shards -partitions '"${PARTITIONS:-64}"' \
		-vault-endpoint http://vaultsvc:8444 -vault-credential "$(cat /keys/vault.cred)" \
		-dev-allow-plaintext' >/dev/null
	sleep 4
	docker run -d --name gateway --network "$NET" -v xogta-keys:/keys:ro \
		xogta-custody:local gateway -addr 0.0.0.0:8443 -admin-addr 0.0.0.0:9464 \
		-tokenize-upstream http://tokenize:8081 -vault-upstream http://vaultsvc:8444 \
		-principals /keys/gw-principals.json -upstream-credentials /keys/gw-upstream.json \
		-dev-allow-plaintext >/dev/null
	sleep 2

	step "keyring service"
	docker run --rm --network "$NET" -e PGPASSWORD=dev xogta-custody:local \
		psql -h keyring-primary -U postgres -d keyring -qc "SELECT 1" >/dev/null
	docker run -d --name keyvaultd --network "$NET" --cap-add IPC_LOCK --ulimit memlock=-1 -v xogta-keys:/keys:ro \
		-e KEYRING_DSN="postgres://postgres:dev@keyring-primary:5432/keyring?sslmode=disable" \
		xogta-keyring:local sh -c 'export KEYRING_KEK=$(cut -d: -f3 /keys/kek.key); \
		export KEYRING_KEK_RESTRICTED=$KEYRING_KEK; export KEYRING_API_TOKEN=$(cat /keys/source.cred); \
		keyvaultd -migrate && keyvaultd -addr 0.0.0.0:18090 -admin-addr 0.0.0.0:18091 \
		-dev-allow-plaintext -dev-allow-unprotected-memory' >/dev/null
	sleep 4

	step "target"
	mkdir -p "$DATA_ROOT/seaweed"
	docker run -d --name seaweedfs --network "$NET" -v "$DATA_ROOT/seaweed:/data" \
		chrislusf/seaweedfs:latest server -dir=/data -s3 -s3.port=9000 -master.port=9333 >/dev/null
	sleep 5
	cmd_verify
}

cmd_verify() {
	step "verify"
	ok=0; bad=0
	for probe in "custody-primary:pg" "keyring-primary:pg"; do
		c=${probe%%:*}
		if docker exec "$c" pg_isready -U postgres -q 2>/dev/null; then
			say "  $c: ready"; ok=$((ok+1))
		else say "  $c: NOT ready"; bad=$((bad+1)); fi
	done
	for probe in "vaultsvc:9465" "tokenize:9466" "gateway:9464" "keyvaultd:18091"; do
		c=${probe%%:*}; p=${probe##*:}
		code=$(docker run --rm --network "$NET" xogta-custody:local \
			curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$c:$p/ready" 2>/dev/null || echo 000)
		case $code in
			200) say "  $c /ready: 200"; ok=$((ok+1)) ;;
			*)   say "  $c /ready: $code"; bad=$((bad+1)); docker logs --tail 3 "$c" 2>&1 | sed 's/^/      /' ;;
		esac
	done
	for c in custody keyring; do
		st=$(docker exec "$c-primary" psql -U postgres -qtAc \
			"SELECT state||' '||sync_state FROM pg_stat_replication" 2>/dev/null)
		case "$st" in *"streaming sync"*) say "  $c replication: $st"; ok=$((ok+1)) ;;
		             *) say "  $c replication: ${st:-none}"; bad=$((bad+1)) ;; esac
	done
	say ""
	say "  $ok healthy, $bad not"
	[ "$bad" -eq 0 ] || fail "the estate is not fully up"
}

case ${1:-} in
	build ) cmd_build ;;
	down )  cmd_down ;;
	services ) cmd_services ;;
	verify )   cmd_verify ;;
	pairs ) docker network create "$NET" >/dev/null 2>&1 || true
	        step "postgres pairs"
	        pg_pair custody tokenization "${CUSTODY_SHM:-8GB}"
	        pg_pair keyring keyring "${KEYRING_SHM:-8GB}" ;;
	* ) sed -n '2,12p' "$0"; exit 2 ;;
esac
