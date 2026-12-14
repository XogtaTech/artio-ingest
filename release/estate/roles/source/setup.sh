#!/bin/sh
# Make this host the source system.
#
# This is the machine that holds the mainframe extract and calls both vaults.
# It runs no service and opens no port: it is a toolchain, a mesh address and
# an environment file, and everything it does is outbound.
#
# What it ends up with:
#
#   the artio tools in /usr/local/bin
#   /etc/xogta/source.env — the two endpoints, the certificates this host
#   presents to each vault, and the *_FILE variables naming the secrets
#   /etc/xogta/source-secrets/ — the two vault credentials, the FF1 key and
#   the object store's properties, one file each, mode 0400
#
# artio-extract reads its secrets from NAME_FILE and refuses them in a plain
# variable, so no secret is in the environment file. Both are root-only and
# are read by whoever runs a job. A deployment that runs the extract under its
# own account gives that account the directory and its files with the same
# modes; a credential that is world-readable on the source system is a
# credential that belongs to every account on it.
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/lib.sh"

need_root
os_check

: "${XOGTA_ESTATE_CONF:=/etc/xogta/estate.conf}"
# shellcheck disable=SC1090
. "$XOGTA_ESTATE_CONF"
THIS_BIND_IP=${THIS_BIND_IP:-${THIS_MESH_IP:-}}
: "${THIS_BIND_IP:?estate.conf must set THIS_BIND_IP}"
TRANSPORT=${TRANSPORT:-wireguard}
PRIVATE_CIDR=${PRIVATE_CIDR:-10.77.0.0/24}
KEYRING_BIND_IP=${KEYRING_BIND_IP:-${KEYRING_MESH_IP:-}}
CUSTODY_BIND_IP=${CUSTODY_BIND_IP:-${CUSTODY_MESH_IP:-}}
: "${KEYRING_BIND_IP:?estate.conf must say where the keyring is}"
: "${CUSTODY_BIND_IP:?estate.conf must say where custody is}"
: "${MESH_IF:=wg0}"
: "${MESH_PORT:=51820}"

TLS=/etc/xogta/tls
for f in ca.pem host.crt host.key; do
	[ -r "$TLS/$f" ] || fail "missing $TLS/$f (estate.sh issues it from the estate CA)"
done
[ -r /etc/xogta/secrets.env ] || fail "missing /etc/xogta/secrets.env (estate.sh writes it)"
# shellcheck disable=SC1091
. /etc/xogta/secrets.env
: "${ARTIO_KEYRING_API_TOKEN:?secrets.env must set ARTIO_KEYRING_API_TOKEN}"
: "${CUSTODY_SOURCE_CREDENTIAL:?secrets.env must set CUSTODY_SOURCE_CREDENTIAL}"

GATEWAY_PORT=${GATEWAY_PORT:-8443}
KEYRING_PORT=${KEYRING_PORT:-18090}
WORK=${SOURCE_WORK_DIR:-/srv/xogta}
# What this source system reads. One estate, three readers: the same contract
# and the same two vaults, from a mainframe file, a database and a topic.
SOURCE_KIND=${SOURCE_KIND:-ebcdic}
case $SOURCE_KIND in
	ebcdic | postgres | kafka ) ;;
	* ) fail "SOURCE_KIND must be ebcdic, postgres or kafka, not '$SOURCE_KIND'" ;;
esac

tls_prepare

step "packages"
pkg_install ca-certificates curl openssl

step "network"
net_setup "$TRANSPORT"

step "workspace"
# Striped across every spare NVMe: the extract is read back once at full
# speed, and a lost stripe loses a file that is regenerated rather than data
# that matters.
storage_prepare "${SOURCE_WORK_DIR:-/srv/xogta}" stripe
# The extract and its output live here. Both are large — a 100M-row wide
# EBCDIC file is 45.5 GiB and its Parquet is larger — so this is deliberately
# not /tmp and not a home directory.
# 0755, not 0750: this directory is root-owned and the services that run under
# it are not root. Without the traverse bit the kafka user cannot reach its own
# log directory inside it, and the broker cannot format its storage.
install -d -m 0755 "$WORK"
df -h "$WORK" | tail -1 | awk '{print "  " $4 " free on " $6}'

step "cpu"
# How many decode workers this host should use by default.
#
# The decode is memory-bandwidth bound — it reads EBCDIC, writes Arrow, and
# touches every byte once — so on a two-socket DDR4 machine the second thread
# of each core mostly waits for memory that the first thread is already
# waiting for. Physical cores, not threads, and a job can still be told
# otherwise with -decode-workers.
CORES=$(lscpu -p=CORE,SOCKET 2>/dev/null | grep -vc '^#' || true)
if [ -n "${CORES:-}" ] && [ "$CORES" -gt 0 ]; then
	CORES=$(lscpu -p=CORE,SOCKET 2>/dev/null | grep -v '^#' | sort -u | wc -l | tr -d ' ')
else
	CORES=$(nproc)
fi
nodes=$(lscpu 2>/dev/null | awk -F: '/NUMA node\(s\)/ {gsub(/ /, "", $2); print $2}')
say "$(nproc) threads, $CORES physical cores, ${nodes:-1} NUMA nodes"

step "destination"
# Where protected output goes. The extractor speaks s3:// natively, so the
# object store is a destination rather than a copy step: -out writes there, or
# -mirror writes there and locally in one pass, so the two cannot disagree.
if [ -n "${TARGET_BIND_IP:-}" ]; then
	: "${S3_ACCESS_KEY:?secrets.env must set S3_ACCESS_KEY when a target exists}"
	: "${S3_SECRET_KEY:?secrets.env must set S3_SECRET_KEY when a target exists}"
	S3_PORT=${S3_PORT:-9000}
	BUCKET=${S3_BUCKET:-landing}
	# The properties carry the secret key, so they go in a file of their own
	# (the credentials step) and the environment names it.
	S3_PROPS="s3.endpoint=https://$TARGET_BIND_IP:$S3_PORT,s3.access-key-id=$S3_ACCESS_KEY,s3.secret-access-key=$S3_SECRET_KEY,s3.path-style-access=true,s3.region=us-east-1"
	TARGET_ENV="ARTIO_S3_PROPS_FILE=/etc/xogta/source-secrets/s3-props"
	say "destination: s3://$BUCKET on https://$TARGET_BIND_IP:$S3_PORT"
else
	TARGET_ENV="#no target host in this estate; output stays local"
	BUCKET=""
	warn "no target host: output will stay on this machine"
fi

step "upstream ($SOURCE_KIND)"
case $SOURCE_KIND in
	ebcdic )
		# The generator and the copybook it writes against travel in this
		# archive; the file itself is made at run time, because its size is
		# the experiment.
		install -m 0644 "$here/cust100.cpy" "$WORK/cust100.cpy" 2>/dev/null || true
		say "generator: $(command -v xogta-gen || echo "$XOGTA_INSTALL_DIR/current/bin/xogta-gen")"
		;;
	postgres )
		# A source database on this host: the thing a bank would be reading
		# from, not one of the vaults. Seeded at run time with generate_series,
		# which needs no generator and no import.
		pg_install
		PG_ONE_CLUSTER_PER_HOST=yes
		export PG_ONE_CLUSTER_PER_HOST
		SRC_PORT=${SOURCE_PG_PORT:-5432}
		if [ -r /etc/xogta/source-db.env ]; then
			# shellcheck disable=SC1091
			. /etc/xogta/source-db.env
		else
			SRC_PASS=$(rand_hex 24)
			write_secret_env /etc/xogta/source-db.env "SRC_PASS=$SRC_PASS"
		fi
		if ! pg_lsclusters -h | awk '{print $1, $2}' | grep -q "^$PG_VERSION source$"; then
			pg_createcluster "$PG_VERSION" source -p "$SRC_PORT" >/dev/null
		fi
		pg_tune source primary
		pg_numa_interleave source
		pg_ctlcluster "$PG_VERSION" source start >/dev/null 2>&1 || true
		pg_app_role "$SRC_PORT" cards src_app "$SRC_PASS"
		# The password is in a pgpass file (the credentials step writes it),
		# not in the DSN: the DSN is on the extract's and psql's command
		# lines, which anyone on the host can list. pgx and libpq both read
		# passfile=.
		SOURCE_DSN="postgres://src_app@127.0.0.1:$SRC_PORT/cards?sslmode=disable&passfile=/etc/xogta/source-secrets/source-pgpass"
		say "source database on $SRC_PORT, database cards"
		;;
	kafka )
		# A broker on this host, KRaft so there is no ZooKeeper to run. The
		# topic is filled at run time for the same reason the file is.
		pkg_install default-jre-headless
		KAFKA_VERSION=${KAFKA_VERSION:-3.9.1}
		SCALA_VERSION=${SCALA_VERSION:-2.13}
		KAFKA_HOME=/opt/kafka
		if [ ! -x "$KAFKA_HOME/bin/kafka-server-start.sh" ]; then
			tgz="kafka_$SCALA_VERSION-$KAFKA_VERSION.tgz"
			# dlcdn first: it is the CDN and runs at line rate. downloads.apache.org
			# carries only current releases (a 404 for anything older), and
			# archive.apache.org is the fallback of last resort — it throttles to
			# about 90 KB/s, which is twenty minutes or more for this tarball.
			# Since the 3.x line left the mirrors (December 2026) every install
			# of 3.9.1 comes from there. One timed attempt was not enough on a
			# slow link (fifty minutes stopped at 95% of the file), so the
			# archive is tried several times, each resuming where the last
			# stopped.
			got=no
			rm -f "/tmp/$tgz"
			for base in "https://dlcdn.apache.org/kafka/$KAFKA_VERSION" \
				"https://downloads.apache.org/kafka/$KAFKA_VERSION" \
				"https://archive.apache.org/dist/kafka/$KAFKA_VERSION"; do
				say "  fetching $tgz from ${base%%/kafka/*}"
				case $base in
					https://archive.* ) tries=6 ;;
					* ) tries=1 ;;
				esac
				n=0
				while [ "$n" -lt "$tries" ]; do
					n=$((n + 1))
					if curl -fsSL -C - --max-time 1800 -o "/tmp/$tgz" "$base/$tgz"; then got=yes; break; fi
					[ "$tries" -gt 1 ] && say "  attempt $n stopped at $(du -h "/tmp/$tgz" 2>/dev/null | cut -f1 || echo nothing); resuming"
				done
				[ "$got" = yes ] && break
				# A 404 page is not a partial tarball for the next mirror to resume.
				rm -f "/tmp/$tgz"
			done
			[ "$got" = yes ] || fail "could not download kafka $KAFKA_VERSION from any mirror"
			mkdir -p "$KAFKA_HOME"
			tar -xzf "/tmp/$tgz" -C "$KAFKA_HOME" --strip-components=1
			rm -f "/tmp/$tgz"
		fi
		ensure_user kafka
		install -d -o kafka -g kafka -m 0750 "$WORK/kafka-logs"
		# Kafka's start scripts write their own logs, and the GC log, to
		# $LOG_DIR, which defaults to $KAFKA_HOME/logs. /opt/kafka is root-owned,
		# so the broker user cannot create it: the JVM is handed
		# -Xlog:gc*:file=/opt/kafka/bin/../logs/... , refuses to start with
		# "Could not create the Java Virtual Machine", and systemd restarts it
		# forever. Point LOG_DIR at the work area, which the broker owns, and
		# where the harvest will find it.
		install -d -o kafka -g kafka -m 0750 "$WORK/kafka-server-logs"
		KAFKA_PORT=${KAFKA_PORT:-9092}
		cat >/etc/xogta/kafka.properties <<EOF
process.roles=broker,controller
node.id=1
controller.quorum.voters=1@$THIS_BIND_IP:9093
listeners=PLAINTEXT://$THIS_BIND_IP:$KAFKA_PORT,CONTROLLER://$THIS_BIND_IP:9093
advertised.listeners=PLAINTEXT://$THIS_BIND_IP:$KAFKA_PORT
controller.listener.names=CONTROLLER
listener.security.protocol.map=CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT
log.dirs=$WORK/kafka-logs
num.partitions=${KAFKA_PARTITIONS:-16}
offsets.topic.replication.factor=1
transaction.state.log.replication.factor=1
transaction.state.log.min.isr=1
log.retention.hours=-1
message.max.bytes=10485760
EOF
		chmod 0644 /etc/xogta/kafka.properties
		if [ ! -f "$WORK/kafka-logs/meta.properties" ]; then
			su kafka -s /bin/sh -c "LOG_DIR=$WORK/kafka-server-logs $KAFKA_HOME/bin/kafka-storage.sh format -t \
				\$(LOG_DIR=$WORK/kafka-server-logs $KAFKA_HOME/bin/kafka-storage.sh random-uuid) \
				-c /etc/xogta/kafka.properties --ignore-formatted" >/dev/null
		fi
		install_unit xogta-kafka.service <<EOF
[Unit]
Description=xogtatech source kafka broker
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=kafka
Group=kafka
# Quoted: unquoted, systemd reads "-Xms8g" as a second assignment and the
# broker gets half the heap it was configured with, silently.
Environment="KAFKA_HEAP_OPTS=-Xmx8g -Xms8g"
Environment="LOG_DIR=$WORK/kafka-server-logs"
ExecStart=$KAFKA_HOME/bin/kafka-server-start.sh /etc/xogta/kafka.properties
Restart=on-failure
RestartSec=5s
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
		systemctl restart xogta-kafka.service
		# An install that prints "broker on ..." while the broker crashloops is
		# worse than one that stops: the next phase seeds a topic that has
		# nowhere to go. Ask the broker itself, and stop with its journal if it
		# never answers.
		up=no
		for _ in $(seq 1 60); do
			if LOG_DIR=$WORK/kafka-server-logs "$KAFKA_HOME/bin/kafka-broker-api-versions.sh" \
				--bootstrap-server "$THIS_BIND_IP:$KAFKA_PORT" >/dev/null 2>&1; then up=yes; break; fi
			sleep 2
		done
		if [ "$up" != yes ]; then
			journalctl -u xogta-kafka -n 30 --no-pager || true
			fail "the kafka broker never accepted a connection on $THIS_BIND_IP:$KAFKA_PORT"
		fi
		SOURCE_BROKERS="$THIS_BIND_IP:$KAFKA_PORT"
		say "broker on $SOURCE_BROKERS, ${KAFKA_PARTITIONS:-16} partitions per topic"
		;;
esac

step "credentials"
# The FF1 key is this source system's, not a vault's: format-preserving
# encryption happens here, in this process, and the key never leaves the host
# that reads the file. Generated once and kept.
#
# Every secret is a file of its own under $SECRETS, mode 0400, and source.env
# holds only the *_FILE variables naming them, the object store's key included:
# no AWS_SECRET_ACCESS_KEY, since the extract takes the S3 credentials from
# the properties file and sets them for its own S3 client; artio-extract refuses a secret
# in a plain variable unless the operator opts in, and a variable can be read
# back from /proc/<pid>/environ for the life of the process.
SECRETS=/etc/xogta/source-secrets
install -d -o root -g root -m 0700 "$SECRETS"

# source_put NAME VALUE writes $SECRETS/NAME, 0400, through a temporary file
# and a rename so a reader never sees half of it. printf is a builtin: the
# value is never on a command line.
source_put() {
	(
		umask 077
		printf '%s\n' "$2" >"$SECRETS/.$1.new"
	)
	chmod 0400 "$SECRETS/.$1.new"
	mv -f "$SECRETS/.$1.new" "$SECRETS/$1"
}

# A host installed before the files existed has the key in source.env, as
# ARTIO_FPE_KEY. It is moved into its file unchanged, never regenerated: a new
# key would make everything this source already encrypted unreadable. The
# file is read, not sourced.
old_fpe=""
if [ -r /etc/xogta/source.env ]; then
	old_fpe=$(sed -n "s/^ARTIO_FPE_KEY=//p" /etc/xogta/source.env | tail -n 1 |
		sed -e "s/^'\\(.*\\)'\$/\\1/")
fi
if [ -s "$SECRETS/fpe-key" ]; then
	[ -z "$old_fpe" ] || [ "$old_fpe" = "$(cat "$SECRETS/fpe-key")" ] ||
		fail "/etc/xogta/source.env and $SECRETS/fpe-key hold different FF1 keys. Decide which is right by hand; a key must never be replaced by guesswork."
	say "keeping the FF1 key already in $SECRETS/fpe-key"
elif [ -n "$old_fpe" ]; then
	source_put fpe-key "$old_fpe"
	say "moved the FF1 key out of /etc/xogta/source.env into $SECRETS/fpe-key"
else
	source_put fpe-key "$(rand_hex 32)"
fi
unset old_fpe
source_put vault-auth "$CUSTODY_SOURCE_CREDENTIAL"
if [ -n "${SRC_PASS:-}" ]; then
	source_put source-pgpass "127.0.0.1:$SRC_PORT:cards:src_app:$SRC_PASS"
else
	rm -f "$SECRETS/source-pgpass"
fi
source_put keyring-auth "$ARTIO_KEYRING_API_TOKEN"
if [ -n "${S3_PROPS:-}" ]; then
	source_put s3-props "$S3_PROPS"
else
	rm -f "$SECRETS/s3-props"
fi
write_secret_env /etc/xogta/source.env \
	"ARTIO_VAULT_URI=https://$CUSTODY_BIND_IP:$GATEWAY_PORT" \
	"ARTIO_VAULT_PATH=${ARTIO_VAULT_PATH:-/v1/batch/tokenize}" \
	"ARTIO_VAULT_AUTH_FILE=$SECRETS/vault-auth" \
	"ARTIO_VAULT_CA=$TLS/ca.pem" \
	"ARTIO_VAULT_CLIENT_CERT=$TLS/host.crt" \
	"ARTIO_VAULT_CLIENT_KEY=$TLS/host.key" \
	"ARTIO_KEYRING_URI=https://$KEYRING_BIND_IP:$KEYRING_PORT" \
	"ARTIO_KEYRING_AUTH_FILE=$SECRETS/keyring-auth" \
	"ARTIO_KEYRING_CA=$TLS/ca.pem" \
	"ARTIO_KEYRING_CLIENT_CERT=$TLS/host.crt" \
	"ARTIO_KEYRING_CLIENT_KEY=$TLS/host.key" \
	"ARTIO_FPE_KEY_FILE=$SECRETS/fpe-key" \
	"XOGTA_WORK_DIR=$WORK" \
	"XOGTA_SOURCE_KIND=$SOURCE_KIND" \
	"XOGTA_SOURCE_DSN=${SOURCE_DSN:-}" \
	"XOGTA_SOURCE_BROKERS=${SOURCE_BROKERS:-}" \
	"XOGTA_KAFKA_HOME=${KAFKA_HOME:-}" \
	"XOGTA_DECODE_WORKERS=$CORES" \
	"XOGTA_S3_BUCKET=${BUCKET:-}" \
	"AWS_REGION=us-east-1" \
	"AWS_CA_BUNDLE=$TLS/ca.pem" \
	"SSL_CERT_FILE=$TLS/ca.pem" \
	"$TARGET_ENV"
say "wrote /etc/xogta/source.env"

step "metrics"
metrics_node

step "firewall"
# The source system accepts nothing. It is the one role with no listener, so
# the mesh is open only because the tunnel itself needs it.
fw_apply "$TRANSPORT" "$PRIVATE_CIDR" "${SSH_PORT:-22}" "$MESH_PORT"

step "reachability"
# Both vaults, from this host, over TLS, with this host's certificate. A failure
# here is the install saying so, rather than the first job saying it at 2am.
#
# This step decides whether the install succeeded. It used to warn and exit 0,
# so a source box could report "done" while it could reach neither vault — and
# the next phase would seed a topic and run jobs against nothing. Set
# XOGTA_ALLOW_VAULTS_DOWN=yes to install a source before its vaults exist, which
# is the only legitimate reason to see this pass with warnings.
reach_ok=yes
ca=$TLS/ca.pem
if curl -fsS --max-time 10 --cacert "$ca" --cert "$TLS/host.crt" --key "$TLS/host.key" \
	-o /dev/null "https://$KEYRING_BIND_IP:$KEYRING_PORT/livez" 2>/dev/null; then
	say "keyring reachable over TLS at $KEYRING_BIND_IP:$KEYRING_PORT"
else
	warn "cannot reach the keyring at https://$KEYRING_BIND_IP:$KEYRING_PORT — install that role first, or check the mesh"
	reach_ok=no
fi
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --cacert "$ca" \
	--cert "$TLS/host.crt" --key "$TLS/host.key" \
	-X POST -d '[]' "https://$CUSTODY_BIND_IP:$GATEWAY_PORT/v1/tokenize" \
	-H "Authorization: Bearer $CUSTODY_SOURCE_CREDENTIAL" 2>/dev/null || true)
case $code in
	200 | 400 ) say "custody gateway reachable over mutual TLS at $CUSTODY_BIND_IP:$GATEWAY_PORT (http $code)" ;;
	000 | "" ) warn "cannot reach the custody gateway at https://$CUSTODY_BIND_IP:$GATEWAY_PORT — install that role first, or check the mesh"; reach_ok=no ;;
	401 | 403 ) warn "custody gateway answered $code: the credential in secrets.env is not the one installed there"; reach_ok=no ;;
	* ) warn "custody gateway answered $code"; reach_ok=no ;;
esac

if [ "$reach_ok" != yes ] && [ "${XOGTA_ALLOW_VAULTS_DOWN:-no}" != yes ]; then
	fail "this source cannot reach both vaults (see the warnings above); re-run once they are up, or set XOGTA_ALLOW_VAULTS_DOWN=yes to install anyway"
fi

say "done: source. Run a job with:  set -a; . /etc/xogta/source.env; set +a"
