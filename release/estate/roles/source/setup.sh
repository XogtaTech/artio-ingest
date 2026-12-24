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

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is copied beside this script in the role archive (package-estate.sh), so it is not at this path in the repo
. "$here/lib.sh"

need_root
os_check

: "${XOGTA_ESTATE_CONF:=/etc/xogta/estate.conf}"
# shellcheck disable=SC1090 # the estate description install.sh passes in XOGTA_ESTATE_CONF; its path is known only at install time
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
# shellcheck disable=SC1091 # /etc/xogta/secrets.env exists only on an installed host (estate.sh writes it)
. /etc/xogta/secrets.env
: "${ARTIO_KEYRING_API_TOKEN:?secrets.env must set ARTIO_KEYRING_API_TOKEN}"
: "${CUSTODY_SOURCE_CREDENTIAL:?secrets.env must set CUSTODY_SOURCE_CREDENTIAL}"

GATEWAY_PORT=${GATEWAY_PORT:-8443}
KEYRING_PORT=${KEYRING_PORT:-18090}
WORK=${SOURCE_WORK_DIR:-/srv/xogta}
# What this source system reads. One estate, four readers: the same contract
# and the same two vaults, from a mainframe file, two databases and a topic.
SOURCE_KIND=${SOURCE_KIND:-ebcdic}
case $SOURCE_KIND in
	ebcdic | postgres | kafka | db2 ) ;;
	* ) fail "SOURCE_KIND must be ebcdic, postgres, kafka or db2, not '$SOURCE_KIND'" ;;
esac
# Db2 is IBM's: the server is Db2 Community Edition and the extract reaches it
# through IBM's CLI driver, both under IBM's licence. Choosing the kind is not
# taken as accepting it; the inventory says so in as many words. Both checks
# come before anything is downloaded.
if [ "$SOURCE_KIND" = db2 ]; then
	[ "${DB2_LICENSE:-}" = accept ] ||
		fail "SOURCE_KIND=db2 installs IBM Db2 Community Edition and IBM's CLI driver, under IBM's licence; set DB2_LICENSE=accept in the inventory to accept it"
	DB2_EXTRACT="$here/../bin/artio-extract-db2"
	[ -x "$DB2_EXTRACT" ] ||
		fail "this release has no artio-extract-db2 (the Db2 build of the extractor); build the estate release with ARTIO_WITH_DB2=1 sh release/estate/package-estate.sh"
fi

tls_prepare

step "packages"
# run.sh reads manifests with python3 and records each stage with /usr/bin/time; a minimal image has neither.
pkg_install ca-certificates curl openssl python3 time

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

# ------------------------------------------------------------ kafka tarball
# Where the Kafka tarball comes from, first match wins:
#
#   1. KAFKA_TGZ (estate.conf or the environment): a tarball already on this
#      host. Nothing is downloaded, so an air-gapped estate works.
#   2. A tarball beside this script (package-estate.sh BUNDLE_KAFKA=1 puts one
#      in the source archive) or in /opt/xogta/release, where estate.sh pushes.
#   3. APACHE_MIRROR (estate.conf): the operator's own or nearest mirror
#      (Artifactory, Nexus, a university mirror), laid out as Apache's dist:
#      $APACHE_MIRROR/kafka/<version>/<tarball>.
#   4. Apache's mirror chooser, closer.lua?action=download, which redirects to
#      a nearby mirror. It only does so for current releases: for anything
#      older (3.9.1 since December 2026, and in time today's default) it
#      redirects to archive.apache.org.
#   5. dlcdn.apache.org and downloads.apache.org (current releases only).
#   6. archive.apache.org, the last resort: it holds every release and
#      throttles (about 40-90 KB/s), so it alone may crawl, and it is retried,
#      each try resuming where the last stopped.
#
# Every download resumes with -C - across its tries, connects within 20 s and
# gives up on a source slower than 100 KB/s for a minute, so a throttled
# mirror is left for the next rather than crawled. Whatever the source, the
# tarball is checked against Apache's published .sha512 before it is used:
# a mirror, or a file someone left on the host, is not trusted.

# kafka_sha512_expected <tgz> <dir with a possible <tgz>.sha512>: the digest,
# lower-case hex, from KAFKA_SHA512, a .sha512 beside the tarball, or Apache.
# Apache writes it gpg-style ("name: 1EA2 04BA ..." over several lines).
kafka_sha512_expected() {
	if [ -n "${KAFKA_SHA512:-}" ]; then
		printf '%s' "$KAFKA_SHA512" | tr -d ' \n\t' | tr 'A-F' 'a-f'
		return 0
	fi
	sumfile=""
	if [ -s "$2/$1.sha512" ]; then
		sumfile="$2/$1.sha512"
	else
		for u in "https://downloads.apache.org/kafka/$KAFKA_VERSION/$1.sha512" \
			"https://archive.apache.org/dist/kafka/$KAFKA_VERSION/$1.sha512"; do
			if curl -fsSL --connect-timeout 20 --max-time 120 --retry 2 -o "/tmp/$1.sha512" "$u"; then
				sumfile="/tmp/$1.sha512"; break
			fi
		done
	fi
	[ -n "$sumfile" ] || return 1
	# Drop the "name:" prefix, then every character that is not hex.
	sed "s/^[^:]*://" "$sumfile" | tr -d ' \n\t\r' | tr 'A-F' 'a-f' | tr -cd '0-9a-f'
}

# kafka_verify <file> <tgz name> <dir of a possible .sha512>
kafka_verify() {
	want=$(kafka_sha512_expected "$2" "$3") ||
		fail "no SHA-512 for $2: put $2.sha512 (from downloads.apache.org or archive.apache.org) beside it, or set KAFKA_SHA512"
	[ "${#want}" -eq 128 ] || fail "the published SHA-512 for $2 did not parse (${#want} hex digits)"
	got=$(sha512sum "$1" | cut -d' ' -f1)
	[ "$got" = "$want" ] || fail "$2 does not match Apache's SHA-512 (got $got); not using it"
	say "  $2 matches Apache's SHA-512"
}

# kafka_try <url> <out> <tries> <throttle yes|no>: resumable download.
kafka_try() {
	n=0
	while [ "$n" -lt "$3" ]; do
		n=$((n + 1))
		rc=0
		if [ "$4" = yes ]; then
			curl -fsSL -C - --connect-timeout 20 --speed-limit 102400 --speed-time 60 \
				--max-time 1800 -o "$2" "$1" || rc=$?
		else
			curl -fsSL -C - --connect-timeout 20 --max-time 1800 -o "$2" "$1" || rc=$?
		fi
		[ "$rc" -eq 0 ] && return 0
		# An HTTP error (a 404: this source has no such release) is final;
		# a timeout, a slow link or a dropped connection is worth resuming.
		[ "$rc" -eq 22 ] && return 1
		have=nothing; [ -s "$2" ] && have=$(du -h "$2" | cut -f1)
		[ "$n" -lt "$3" ] && say "  try $n stopped at $have (curl $rc); resuming"
	done
	return 1
}

# java_major: the running Java's major version, 0 when there is none.
java_major() {
	v=$(java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\).*/\1/p' | head -1)
	echo "${v:-0}"
}

# kafka_obtain <tgz> <out>: put a verified tarball at <out>.
kafka_obtain() {
	for f in "${KAFKA_TGZ:-}" "$here/$1" "/opt/xogta/release/$1"; do
		[ -n "$f" ] || continue
		if [ -r "$f" ]; then
			say "  kafka from $f (no download)"
			kafka_verify "$f" "$1" "$(dirname "$f")"
			cp "$f" "$2"
			return 0
		fi
		[ "$f" = "${KAFKA_TGZ:-}" ] && fail "KAFKA_TGZ=$f is not readable"
	done
	rm -f "$2"
	set -- "$1" "$2" \
		"${APACHE_MIRROR:+${APACHE_MIRROR%/}/kafka/$KAFKA_VERSION/$1}" \
		"https://www.apache.org/dyn/closer.lua/kafka/$KAFKA_VERSION/$1?action=download" \
		"https://dlcdn.apache.org/kafka/$KAFKA_VERSION/$1" \
		"https://downloads.apache.org/kafka/$KAFKA_VERSION/$1"
	tgzname=$1 out=$2; shift 2
	for u in "$@"; do
		[ -n "$u" ] || continue
		say "  fetching $tgzname from ${u%%/kafka/*}"
		# A source that answered with part of the file leaves it for the next
		# to resume: every one of them serves the same bytes, and the digest
		# below is the judge. One that failed outright leaves nothing.
		kafka_try "$u" "$out" 2 yes && { kafka_verify "$out" "$tgzname" /nonexistent; return 0; }
	done
	u="https://archive.apache.org/dist/kafka/$KAFKA_VERSION/$tgzname"
	say "  fetching $tgzname from https://archive.apache.org (throttled; this can take most of an hour)"
	kafka_try "$u" "$out" 6 no && { kafka_verify "$out" "$tgzname" /nonexistent; return 0; }
	fail "could not download kafka $KAFKA_VERSION from any source; set KAFKA_TGZ or APACHE_MIRROR in estate.conf"
}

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
			# shellcheck disable=SC1091 # /etc/xogta/source-db.env exists only on the host: this script wrote it on an earlier run (write_secret_env below)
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
		# Kafka 4 brokers need Java 17 or later. default-jre-headless is 21 on
		# Ubuntu 24.04 and 17 on Debian 12, but 11 on Ubuntu 22.04, where 17 is
		# a package of its own.
		pkg_install default-jre-headless
		if [ "$(java_major)" -lt 17 ]; then
			pkg_install openjdk-17-jre-headless
			update-alternatives --set java "$(update-alternatives --list java | grep -- '-17-' | head -1)" >/dev/null
		fi
		[ "$(java_major)" -ge 17 ] || fail "Kafka 4 needs Java 17 or later; this host has $(java_major)"
		# 4.x: a current release, so Apache's mirrors carry it (3.9.1 had gone
		# to archive.apache.org only, a ~50-minute download). 4.0 dropped
		# ZooKeeper and the oldest protocol versions (KIP-896); the extractor's
		# client is checked against 4.x brokers in CI (the kafka-broker job).
		KAFKA_VERSION=${KAFKA_VERSION:-4.3.2}
		SCALA_VERSION=${SCALA_VERSION:-2.13}
		KAFKA_HOME=/opt/kafka
		# What is installed, from the client jar's name: a host installed with
		# another release (3.9.1, before this default moved) is upgraded in
		# place rather than left on it because a broker is already there.
		have=$(ls "$KAFKA_HOME"/libs/kafka-clients-*.jar 2>/dev/null | head -1 |
			sed -n 's/.*kafka-clients-\(.*\)\.jar$/\1/p')
		if [ ! -x "$KAFKA_HOME/bin/kafka-server-start.sh" ] || [ "$have" != "$KAFKA_VERSION" ]; then
			tgz="kafka_$SCALA_VERSION-$KAFKA_VERSION.tgz"
			kafka_obtain "$tgz" "/tmp/$tgz"
			if [ -n "$have" ]; then
				say "  replacing kafka $have with $KAFKA_VERSION"
				systemctl stop xogta-kafka.service >/dev/null 2>&1 || true
				rm -rf "$KAFKA_HOME"
			fi
			mkdir -p "$KAFKA_HOME"
			tar -xzf "/tmp/$tgz" -C "$KAFKA_HOME" --strip-components=1
			rm -f "/tmp/$tgz" "/tmp/$tgz.sha512"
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
		# One node that is both broker and controller. A fresh log directory
		# gets a dynamic quorum (KIP-853, the 4.x way): the controller is
		# found through controller.quorum.bootstrap.servers and the storage is
		# formatted with --standalone, which makes this node the quorum's
		# first voter. A directory formatted earlier with a static voter list
		# (any 3.x install here) keeps it: 4.x still reads that, and its
		# metadata is upgraded in place, so an upgrade loses no topic.
		if [ -f "$WORK/kafka-logs/meta.properties" ] &&
			grep -q '^controller.quorum.voters=' /etc/xogta/kafka.properties 2>/dev/null; then
			KAFKA_QUORUM="controller.quorum.voters=1@$THIS_BIND_IP:9093"
			KAFKA_FORMAT_MODE=""
		else
			KAFKA_QUORUM="controller.quorum.bootstrap.servers=$THIS_BIND_IP:9093"
			KAFKA_FORMAT_MODE="--standalone"
		fi
		cat >/etc/xogta/kafka.properties <<EOF
process.roles=broker,controller
node.id=1
$KAFKA_QUORUM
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
				-c /etc/xogta/kafka.properties $KAFKA_FORMAT_MODE --ignore-formatted" >/dev/null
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
	db2 )
		# A Db2 database on this host: IBM Db2 Community Edition, which IBM
		# publishes as a container image and not as a package, so Docker runs
		# it. Host networking: the database is on this host's loopback with
		# no NAT and no forwarding, so Docker needs no part of the firewall,
		# and the firewall step below admits nothing new.
		DB2_IMAGE=${DB2_IMAGE:-icr.io/db2_community/db2:12.1.6.0}
		DB2_DATA=$WORK/db2
		if ! command -v docker >/dev/null 2>&1; then
			pkg_install docker.io
			# A Docker installed here for Db2 stays out of the firewall:
			# without these it adds iptables chains and a bridge that the
			# estate's nftables table neither needs nor expects.
			install -d -m 0755 /etc/docker
			[ -s /etc/docker/daemon.json ] ||
				printf '{\n  "iptables": false,\n  "ip6tables": false,\n  "bridge": "none"\n}\n' >/etc/docker/daemon.json
			systemctl restart docker
		fi
		# Behind a proxy, the daemon pulls through it too: it does not read the
		# environment this script runs in. Without one, nothing is written.
		if [ -n "${https_proxy:-${HTTPS_PROXY:-}}" ]; then
			install -d -m 0755 /etc/systemd/system/docker.service.d
			cat >/etc/systemd/system/docker.service.d/xogta-proxy.conf <<PROXY
[Service]
Environment="HTTP_PROXY=${http_proxy:-${HTTP_PROXY:-}}" "HTTPS_PROXY=${https_proxy:-${HTTPS_PROXY:-}}" "NO_PROXY=${no_proxy:-${NO_PROXY:-}}"
PROXY
			systemctl daemon-reload
			systemctl restart docker
		fi
		# The image: DB2_IMAGE_TAR (a docker save of it, for a host with no
		# route to icr.io), or a pull, retried. About 1.6 GB compressed.
		if ! docker image inspect "$DB2_IMAGE" >/dev/null 2>&1; then
			if [ -n "${DB2_IMAGE_TAR:-}" ]; then
				[ -r "$DB2_IMAGE_TAR" ] || fail "DB2_IMAGE_TAR=$DB2_IMAGE_TAR is not readable"
				say "  loading $DB2_IMAGE from $DB2_IMAGE_TAR"
				docker load -i "$DB2_IMAGE_TAR" >/dev/null
				docker image inspect "$DB2_IMAGE" >/dev/null 2>&1 ||
					fail "$DB2_IMAGE_TAR does not hold $DB2_IMAGE"
			else
				say "  pulling $DB2_IMAGE"
				n=0
				until docker pull -q "$DB2_IMAGE" >/dev/null; do
					n=$((n + 1))
					[ "$n" -lt 4 ] || fail "could not pull $DB2_IMAGE; set DB2_IMAGE_TAR to a docker save of it"
					say "  pull try $n failed; retrying"
				done
			fi
		fi
		if [ -r /etc/xogta/source-db2.env ]; then
			# shellcheck disable=SC1091 # /etc/xogta/source-db2.env exists only on the host: this script wrote it on an earlier run (write_secret_env below)
			. /etc/xogta/source-db2.env
		else
			DB2INST1_PASSWORD=$(rand_hex 24)
			write_secret_env /etc/xogta/source-db2.env "DB2INST1_PASSWORD=$DB2INST1_PASSWORD"
		fi
		install -d -m 0755 "$DB2_DATA"
		# The container is the service: systemd starts it, restarts it, and
		# stops it with time for Db2 to close cleanly. The database lives in
		# $DB2_DATA, so a new container finds the instance and the data the
		# last one left. The password reaches it from the environment, never
		# the command line.
		install_unit xogta-db2.service <<UNIT
[Unit]
Description=xogtatech source Db2 (IBM Db2 Community Edition)
After=docker.service network-online.target
Requires=docker.service
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/xogta/source-db2.env
ExecStartPre=-/usr/bin/docker rm -f xogta-db2
ExecStart=/usr/bin/docker run --rm --name xogta-db2 --privileged --network host \\
  -e LICENSE=accept -e DB2INSTANCE=db2inst1 -e DB2INST1_PASSWORD \\
  -e DBNAME=CARDS -e SAMPLEDB=false -e ARCHIVE_LOGS=false -e AUTOCONFIG=false \\
  -e PERSISTENT_HOME=true -v $DB2_DATA:/database $DB2_IMAGE
ExecStop=/usr/bin/docker stop -t 120 xogta-db2
TimeoutStartSec=300
TimeoutStopSec=150
Restart=on-failure
RestartSec=10s

[Install]
WantedBy=multi-user.target
UNIT
		systemctl is-active -q xogta-db2.service || systemctl restart xogta-db2.service
		# First boot creates the instance and the database: minutes, with a
		# log full of messages that look worse than they are. The database
		# answering is the test, not the log.
		say "  waiting for database CARDS (first boot takes several minutes)"
		up=no
		for _ in $(seq 1 180); do
			if docker exec xogta-db2 su - db2inst1 -c "db2 connect to CARDS" >/dev/null 2>&1; then up=yes; break; fi
			systemctl is-failed -q xogta-db2.service && break
			sleep 10
		done
		if [ "$up" != yes ]; then
			journalctl -u xogta-db2 -n 40 --no-pager || true
			fail "Db2 never opened database CARDS"
		fi

		# IBM's CLI driver, which artio-extract-db2 is linked against (its
		# rpath is /opt/xogta/db2/clidriver/lib). It is IBM's to publish and is
		# not in the release; first of: DB2_CLIDRIVER_TGZ, a file already on
		# this host; one in /opt/xogta/release; IBM's download, from its
		# ibmdb/db2drivers repository at a pinned commit (v12.1.4;
		# public.dhe.ibm.com refuses scripted downloads), checked against its
		# sha256. DB2_CLIDRIVER_URL names another, with DB2_CLIDRIVER_SHA256.
		CLI=/opt/xogta/db2/clidriver
		if [ ! -e "$CLI/lib/libdb2.so.1" ]; then
			cli_tgz=linuxx64_odbc_cli.tar.gz
			src=""
			for f in "${DB2_CLIDRIVER_TGZ:-}" "/opt/xogta/release/$cli_tgz"; do
				[ -n "$f" ] && [ -r "$f" ] && { src=$f; break; }
			done
			[ -z "$src" ] && [ -n "${DB2_CLIDRIVER_TGZ:-}" ] && fail "DB2_CLIDRIVER_TGZ=$DB2_CLIDRIVER_TGZ is not readable"
			if [ -z "$src" ]; then
				if [ -n "${DB2_CLIDRIVER_URL:-}" ]; then
					url=$DB2_CLIDRIVER_URL
					[ -n "${DB2_CLIDRIVER_SHA256:-}" ] || fail "DB2_CLIDRIVER_URL is set: give DB2_CLIDRIVER_SHA256, the sha256 of that archive"
					want=$DB2_CLIDRIVER_SHA256
				else
					url=https://raw.githubusercontent.com/ibmdb/db2drivers/357e6081de0b2f794f18b5490e6cab6b1b84340a/clidriver/$cli_tgz
					want=${DB2_CLIDRIVER_SHA256:-77b754d19be2cd5c55f6feb8bd951c2b17aa6646289944855612c5a2ac555f55}
				fi
				say "  fetching IBM's CLI driver from ${url%/*}/"
				src=/tmp/$cli_tgz
				n=0
				until curl -fsSL -C - --connect-timeout 20 --retry 3 --max-time 3600 -o "$src" "$url"; do
					n=$((n + 1))
					[ "$n" -lt 4 ] || fail "could not download $url; set DB2_CLIDRIVER_TGZ to a copy on this host"
					say "  try $n stopped; resuming"
				done
				got=$(sha256sum "$src" | awk '{print $1}')
				if [ "$got" != "$want" ]; then
					rm -f "$src"
					fail "$url has sha256 $got, not $want"
				fi
			fi
			gzip -t "$src" || fail "$src is not a complete gzip archive"
			install -d -m 0755 /opt/xogta/db2
			rm -rf "$CLI"
			tar -xzf "$src" -C /opt/xogta/db2
			[ "$src" = "/tmp/$cli_tgz" ] && rm -f "$src"
			[ -e "$CLI/lib/libdb2.so.1" ] || fail "$src did not contain clidriver/lib/libdb2.so.1"
		fi
		# The driver's one library an Ubuntu server may lack.
		pkg_install libxml2
		missing=$(ldd "$DB2_EXTRACT" 2>/dev/null | awk '/not found/ {print $1}' | tr '\n' ' ')
		[ -z "$missing" ] || fail "artio-extract-db2 cannot load: $missing"
		# The password travels in the DSN, which lives in a 0400 file the
		# extract reads through PARQ_DSN_FILE (the credentials step). On this
		# host's loopback, AUTHENTICATION=SERVER sends it without the
		# encrypted logon, whose crypto library can spin forever seeding
		# itself on some AMD processors (docs/native-drivers.md).
		SOURCE_DB2_DSN="HOSTNAME=127.0.0.1;PORT=50000;DATABASE=CARDS;UID=db2inst1;PWD=$DB2INST1_PASSWORD;AUTHENTICATION=SERVER;"
		say "Db2 on 127.0.0.1:50000, database CARDS ($DB2_IMAGE)"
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

if [ -s "$SECRETS/fpe-key" ]; then
	say "keeping the FF1 key already in $SECRETS/fpe-key"
else
	source_put fpe-key "$(rand_hex 32)"
fi
source_put vault-auth "$CUSTODY_SOURCE_CREDENTIAL"
if [ -n "${SRC_PASS:-}" ]; then
	source_put source-pgpass "127.0.0.1:$SRC_PORT:cards:src_app:$SRC_PASS"
else
	rm -f "$SECRETS/source-pgpass"
fi
if [ -n "${SOURCE_DB2_DSN:-}" ]; then
	source_put source-dsn "$SOURCE_DB2_DSN"
else
	rm -f "$SECRETS/source-dsn"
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
	"XOGTA_SOURCE_DSN_FILE=${SOURCE_DB2_DSN:+$SECRETS/source-dsn}" \
	"XOGTA_DB2_DATA=${DB2_DATA:-}" \
	"XOGTA_KAFKA_HOME=${KAFKA_HOME:-}" \
	"XOGTA_DECODE_WORKERS=$CORES" \
	"XOGTA_S3_BUCKET=${BUCKET:-}" \
	"AWS_REGION=us-east-1" \
	"AWS_CA_BUNDLE=$TLS/ca.pem" \
	"SSL_CERT_FILE=$TLS/ca.pem" \
	"$TARGET_ENV"
say "wrote /etc/xogta/source.env"

step "production environment"
# etc/artio-production.env (release/etc/artio-production.env), shipped in this
# archive and loaded by run.sh for every job: connectors only from
# ARTIO_CONNECTORS_DIR, each signed by a key in ARTIO_CONNECTORS_TRUSTED_KEYS,
# run under the strict sandbox. The estate installs no connector; the
# directories exist, owned by root, so an operator who adds one puts the
# executable, its .sig and the public key where the file says, and nothing
# else can.
prodenv=$here/../etc/artio-production.env
[ -r "$prodenv" ] || fail "the source archive has no etc/artio-production.env (package-estate.sh ships it)"
conn_dir=$(sed -n 's/^ARTIO_CONNECTORS_DIR=//p' "$prodenv")
keys_dir=$(sed -n 's/^ARTIO_CONNECTORS_TRUSTED_KEYS=//p' "$prodenv")
for d in "$conn_dir" "$keys_dir"; do
	case $d in /*) install -d -m 0755 -o root -g root "$d" ;; *) fail "artio-production.env: $d is not an absolute path" ;; esac
done
say "production environment: $(sed -n 's/^ARTIO_CONNECTORS_SANDBOX=//p' "$prodenv") sandbox, signatures from $keys_dir, connectors in $conn_dir"

if [ "$SOURCE_KIND" = db2 ]; then
	step "db2 client"
	# The extract's own connect, through IBM's driver, with the credential
	# as a job will read it: what the first job would otherwise find out.
	PARQ_DSN_FILE=$SECRETS/source-dsn timeout 120 "$DB2_EXTRACT" sql -driver db2 -list-tables >/dev/null ||
		fail "artio-extract-db2 could not list the tables of CARDS through IBM's CLI driver"
	say "artio-extract-db2 connects to CARDS"
fi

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
