#!/bin/sh
# One role, one host. Containers run with --network host, so a service binds
# the node's own interfaces and peers are reached by private IP — no overlay
# network, no NAT, and the addresses are the ones a native deployment uses.
#
#   role-pg-primary   <name> <db> <shm> <standby_ip>
#   role-pg-standby   <name> <primary_ip>
#   role-custody      <pg_ip>            hmacsvc + vaultsvc + tokenize + gateway
#   role-keyring      <pg_ip>
#   role-target
#   verify            <custody_ip> <keyring_ip> <target_ip>
set -eu
PGIMG=${PGIMG:-postgres:17-alpine}
PG_ROOT=${PG_ROOT:-/srv/pg}
DATA_ROOT=${DATA_ROOT:-/srv/xogta}
KEYS=${KEYS:-/opt/xogta/keys}
say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

role_pg_primary() {
	name=$1 db=$2 shm=$3 standby=$4
	mkdir -p "$PG_ROOT/$name"
	docker rm -f "$name" >/dev/null 2>&1 || true
	# Starts WITHOUT synchronous_standby_names: with it set and no standby
	# attached, every commit blocks, including the ones pg_basebackup needs.
	#
	# max_wal_size is the one that matters for minting. Left at the 1GB stock
	# value against 64GB of shared_buffers, custody forced 128 checkpoints in a
	# single 10M-row mint against 3 on the timer, and full_page_writes turned
	# that into 64GB of WAL for a 3.2GB database — 20x amplification, with 46
	# backends queued on LWLock:WALInsert. It is a ceiling on WAL retained
	# between checkpoints, not an allocation, so it costs disk only when the
	# workload writes that much. wal_compression is on because every box in
	# this estate measured 87-99% idle while the WAL was the contended thing.
	# --shm-size, not shared_buffers: Postgres parallel workers allocate POSIX
	# shared memory in /dev/shm, and Docker's default is 64MB. keyring filled it
	# with 134 segments and then failed real key requests with
	# "could not resize shared memory segment ... No space left on device",
	# which surfaced as HTTP 500 to callers while the server looked healthy.
	docker run -d --name "$name" --network host --shm-size="${PG_SHM_SIZE:-2g}" \
		-e POSTGRES_PASSWORD=dev -e POSTGRES_DB="$db" \
		-v "$PG_ROOT/$name:/var/lib/postgresql/data" \
		"$PGIMG" -c wal_level=replica -c max_wal_senders=8 -c hot_standby=on \
		-c shared_buffers="$shm" -c max_connections=1200 \
		-c max_wal_size="${PG_MAX_WAL_SIZE:-64GB}" \
		-c checkpoint_timeout="${PG_CHECKPOINT_TIMEOUT:-30min}" \
		-c checkpoint_completion_target=0.9 \
		-c wal_compression="${PG_WAL_COMPRESSION:-on}" \
		-c listen_addresses='*' >/dev/null
	printf '  %s' "$name"
	for _ in $(seq 1 90); do docker exec "$name" pg_isready -U postgres -q 2>/dev/null && break; printf '.'; sleep 1; done
	printf ' up\n'
	docker exec "$name" sh -c "grep -q 'host replication all all' /var/lib/postgresql/data/pg_hba.conf || \
		echo 'host replication all all scram-sha-256' >> /var/lib/postgresql/data/pg_hba.conf"
	# Derived, not hardcoded: this said 10.0.0.12/24 while the estate ran on
	# 10.0.0.13/24, and only worked because the postgres image appends a
	# permissive default of its own.
	cidr=${PG_CLIENT_CIDR:-$(ip -4 -o addr show 2>/dev/null | awk '$4 ~ /^10\./ {print $4}' | head -1 | sed 's#[0-9]*/#0/#')}
	[ -n "$cidr" ] || cidr=10.0.0.14/8
	docker exec "$name" sh -c "grep -q 'host all all $cidr' /var/lib/postgresql/data/pg_hba.conf || \
		echo 'host all all $cidr scram-sha-256' >> /var/lib/postgresql/data/pg_hba.conf"
	docker exec "$name" psql -U postgres -q -c "SELECT pg_reload_conf();" >/dev/null
	say "  $name listening on $(hostname -I | awk '{print $NF}'):5432, standby expected at $standby"
}

role_pg_standby() {
	name=$1 primary=$2
	mkdir -p "$PG_ROOT/$name"
	docker rm -f "$name" >/dev/null 2>&1 || true
	docker run --rm --network host -e PGPASSWORD=dev -v "$PG_ROOT/$name:/data" "$PGIMG" sh -c \
		"rm -rf /data/* && pg_basebackup -h $primary -p 5432 -U postgres -D /data -Fp -Xs -R -S standby1 -C >/dev/null && \
		 echo \"primary_conninfo = 'host=$primary port=5432 user=postgres password=dev application_name=standby1'\" >> /data/postgresql.auto.conf"
	docker run --rm -v "$PG_ROOT/$name:/d" "$PGIMG" sh -c 'chown -R postgres:postgres /d && chmod 0700 /d'
	# The standby's settings must be at least the primary's or recovery aborts.
	docker run -d --name "$name" --network host --user postgres \
		-v "$PG_ROOT/$name:/var/lib/postgresql/data" "$PGIMG" postgres \
		-c hot_standby=on -c max_connections=1200 -c shared_buffers="${SHM:-32GB}" >/dev/null
	printf '  %s' "$name"
	for _ in $(seq 1 90); do docker exec "$name" pg_isready -U postgres -q 2>/dev/null && break; printf '.'; sleep 1; done
	printf ' up\n'
	say "  now enable sync on the primary: role-enable-sync <primary_container>"
}

role_enable_sync() {
	name=$1
	docker exec "$name" psql -U postgres -q \
		-c "ALTER SYSTEM SET synchronous_standby_names = 'standby1';" \
		-c "ALTER SYSTEM SET synchronous_commit = 'on';" \
		-c "SELECT pg_reload_conf();" >/dev/null
	st=$(docker exec "$name" psql -U postgres -qtAc "SELECT application_name||' '||state||' '||sync_state FROM pg_stat_replication")
	say "  $name replication: $st"
	case "$st" in *"streaming sync"*) ;; *) fail "$name: standby is not synchronous" ;; esac
}

role_custody() {
	pg=$1
	for c in gateway tokenize vaultsvc hmacsvc; do docker rm -f $c >/dev/null 2>&1 || true; done
	docker volume create xogta-run >/dev/null 2>&1 || true
	docker volume create xogta-shards >/dev/null 2>&1 || true
	docker run --rm -v xogta-shards:/shards --user 0 xogta-custody:local \
		sh -c "shardinit -dir /shards -partitions ${PARTITIONS:-64} >/dev/null 2>&1; chown -R 10001:10001 /shards" || true
	have=$(docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local \
		psql -h "$pg" -U postgres -d tokenization -qtAc \
		"SELECT count(*) FROM pg_tables WHERE schemaname='public' AND tablename='pan_index'" 2>/dev/null || echo 0)
	if [ "${have:-0}" = "0" ]; then
		docker run --rm --network host -e PGPASSWORD=dev xogta-custody:local sh -c \
			"schemagen -partitions ${PARTITIONS:-64} | psql -h $pg -U postgres -d tokenization -q -v ON_ERROR_STOP=1" >/dev/null
		say "  schema applied"
	else say "  schema already present"; fi
	docker run -d --name hmacsvc --network host --cap-add IPC_LOCK --ulimit memlock=-1 \
		-v "$KEYS:/keys:ro" -v xogta-run:/run/tok --user 0 \
		xogta-custody:local hmacsvc -key-file /keys/hmac.key -socket /run/tok/hmac.sock \
		-dev-allow-unprotected-memory >/dev/null
	sleep 2
	# A CPU profile of vaultsvc under mint load put 67% of samples in
	# runtime.markroot and friends — garbage collection, not encryption. It is
	# the same shape keyvaultd showed on the resolve path, where GOGC=800 halved
	# the cores it needed. vaultsvc had no such setting.
	docker run -d --name vaultsvc --network host --cap-add IPC_LOCK --ulimit memlock=-1 -v "$KEYS:/keys:ro" \
		-e GOGC="${VAULTSVC_GOGC:-800}" -e GOMEMLIMIT="${VAULTSVC_GOMEMLIMIT:-64GiB}" \
		xogta-custody:local vaultsvc -addr 0.0.0.0:8444 -admin-addr 0.0.0.0:9465 \
		-dsn "postgres://postgres:dev@$pg:5432/tokenization?sslmode=disable&pool_max_conns=${VAULTSVC_POOL:-400}" \
		-key-file /keys/dek.key -current-dek 1 -principals /keys/vault-principals.json \
		-dev-allow-plaintext -dev-allow-unprotected-memory >/dev/null
	sleep 3
	docker run -d --name tokenize --network host --cap-add IPC_LOCK --ulimit memlock=-1 \
		${TOKENIZE_GOGC:+-e GOGC=$TOKENIZE_GOGC} ${TOKENIZE_GOMEMLIMIT:+-e GOMEMLIMIT=$TOKENIZE_GOMEMLIMIT} \
		-v "$KEYS:/keys:ro" -v xogta-run:/run/tok -v xogta-shards:/shards --user 0 \
		xogta-custody:local sh -c "tokenize -addr 0.0.0.0:8081 -admin-addr 0.0.0.0:9466 \
		-dsn 'postgres://postgres:dev@$pg:5432/tokenization?sslmode=disable&pool_max_conns=600' \
		-hmac-socket /run/tok/hmac.sock -shard-dir /shards -partitions ${PARTITIONS:-64} \
		-vault-endpoint http://127.0.0.1:8444 -vault-credential \$(cat /keys/vault.cred) \
		-dev-allow-plaintext ${TOKENIZE_EXTRA_FLAGS:-}" >/dev/null
	sleep 4
	docker run -d --name gateway --network host -v "$KEYS:/keys:ro" \
		xogta-custody:local gateway -addr 0.0.0.0:8443 -admin-addr 0.0.0.0:9464 \
		-tokenize-upstream http://127.0.0.1:8081 -vault-upstream http://127.0.0.1:8444 \
		-principals /keys/gw-principals.json -upstream-credentials /keys/gw-upstream.json \
		-dev-allow-plaintext >/dev/null
	sleep 2
	say "  custody services up against $pg"
}

role_keyring() {
	pg=$1
	docker rm -f keyvaultd >/dev/null 2>&1 || true
	# keyvaultd spent 63% of its CPU in collection at the stock GOGC; 800 halved
	# the cores it needed. Left tunable because the mint path has never been
	# profiled and may want a different number.
	docker run -d --name keyvaultd --network host --cap-add IPC_LOCK --ulimit memlock=-1 -v "$KEYS:/keys:ro" \
		-e GOGC="${KEYRING_GOGC:-800}" -e GOMEMLIMIT="${KEYRING_GOMEMLIMIT:-64GiB}" \
		-e KEYRING_DSN="postgres://postgres:dev@$pg:5432/keyring?sslmode=disable&pool_max_conns=600" \
		xogta-keyring:local sh -c 'export KEYRING_KEK=$(cut -d: -f3 /keys/kek.key); \
		export KEYRING_KEK_RESTRICTED=$KEYRING_KEK; export KEYRING_API_TOKEN=$(cat /keys/source.cred); \
		keyvaultd -migrate && keyvaultd -addr 0.0.0.0:18090 -admin-addr 0.0.0.0:18091 \
		-dev-allow-plaintext -dev-allow-unprotected-memory' >/dev/null
	sleep 6
	say "  keyvaultd up against $pg"
}

role_target() {
	docker rm -f seaweedfs >/dev/null 2>&1 || true
	mkdir -p "$DATA_ROOT/seaweed"
	# -ip is the address seaweed advertises to itself and to clients; left to
	# its own devices it picks the public interface and binds S3 to loopback,
	# so the other nodes cannot reach it and any traffic that could would leave
	# the private network. PRIVATE_IP is this node's address on the estate.
	ip=${PRIVATE_IP:-$(ip -4 -brief addr | awk '/10\.199\./ {split($3,a,"/"); print a[1]; exit}')}
	[ -n "$ip" ] || fail "cannot determine this node's private address; set PRIVATE_IP"
	docker run -d --name seaweedfs --network host -v "$DATA_ROOT/seaweed:/data" \
		chrislusf/seaweedfs:latest server -dir=/data -ip="$ip" \
		-ip.bind=0.0.0.0 -s3 -s3.port=9000 -master.port=9333 -volume.port=8080 >/dev/null
	sleep 6
	docker exec seaweedfs sh -c "echo 's3.bucket.create -name landing' | weed shell -master localhost:9333" >/dev/null 2>&1 || true
	say "  target up, bucket landing"
}

cmd_verify() {
	cu=$1 kr=$2 tg=$3; ok=0; bad=0
	for p in "$cu:9464" "$cu:9465" "$cu:9466" "$kr:18091"; do
		code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$p/ready" 2>/dev/null || echo 000)
		if [ "$code" = 200 ]; then say "  $p /ready 200"; ok=$((ok+1)); else say "  $p /ready $code"; bad=$((bad+1)); fi
	done
	code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$tg:9000" 2>/dev/null || echo 000)
	case $code in 200|403) say "  $tg:9000 s3 $code"; ok=$((ok+1)) ;; *) say "  $tg:9000 s3 $code"; bad=$((bad+1)) ;; esac
	say ""; say "  $ok healthy, $bad not"
	[ "$bad" -eq 0 ] || fail "estate not fully up"
}

case ${1:-} in
	role-pg-primary ) shift; role_pg_primary "$@" ;;
	role-pg-standby ) shift; role_pg_standby "$@" ;;
	role-enable-sync ) shift; role_enable_sync "$@" ;;
	role-custody )    shift; role_custody "$@" ;;
	role-keyring )    shift; role_keyring "$@" ;;
	role-target )     shift; role_target "$@" ;;
	verify )          shift; cmd_verify "$@" ;;
	* ) sed -n '2,12p' "$0"; exit 2 ;;
esac
