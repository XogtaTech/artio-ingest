#!/bin/sh
# Make this host a vault's synchronous standby.
#
# It runs one thing: a Postgres standby streaming from a vault's primary on
# another host, over TLS, verified against the estate CA. No vault service runs
# here and nothing but the primary may connect.
#
# This is the deployment worth measuring. Both vaults gate minting on a standby
# being in sync, and Artio Custody waits for the standby to *replay* each commit, not
# merely to receive it. On one host that wait is a memory copy; across two it is
# the network plus the replay, which is what a failover plan actually costs.
#
# estate.conf says which vault this is for:
#
#   STANDBY_OF=keyring|custody
#   STANDBY_PRIMARY_IP=10.0.0.11
#
# The replication password comes from secrets.env, because both hosts must
# agree on it and only the operator's machine talks to both.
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
: "${STANDBY_OF:?estate.conf must set STANDBY_OF to keyring or custody}"
: "${STANDBY_PRIMARY_IP:?estate.conf must set STANDBY_PRIMARY_IP}"
TRANSPORT=${TRANSPORT:-wireguard}
PRIVATE_CIDR=${PRIVATE_CIDR:-10.77.0.0/24}
: "${PG_VERSION:=17}"

case $STANDBY_OF in
	keyring ) PRIMARY_PORT=${KEYRING_PG_PORT:-5432} ;;
	custody ) PRIMARY_PORT=${CUSTODY_PG_PORT:-5432} ;;
	* ) fail "STANDBY_OF must be keyring or custody, not '$STANDBY_OF'" ;;
esac
PORT=${STANDBY_PG_PORT:-5432}

TLS=/etc/xogta/tls
for f in ca.pem host.crt host.key; do
	[ -r "$TLS/$f" ] || fail "missing $TLS/$f (estate.sh issues it from the estate CA)"
done
[ -r /etc/xogta/secrets.env ] || fail "missing /etc/xogta/secrets.env (estate.sh writes it)"
# shellcheck disable=SC1091 # /etc/xogta/secrets.env exists only on an installed host (estate.sh writes it)
. /etc/xogta/secrets.env
case $STANDBY_OF in
	keyring ) REPL_PASS=${KEYRING_REPL_PASS:-} ;;
	custody ) REPL_PASS=${CUSTODY_REPL_PASS:-} ;;
esac
[ -n "$REPL_PASS" ] ||
	fail "secrets.env has no replication password for $STANDBY_OF; estate.sh issues it"

# shellcheck disable=SC2034 # read by given_up in lib.sh
OF_VAULT=$STANDBY_OF
[ "$STANDBY_OF" != keyring ] || kd_busy
# It has the vault's logins too, and is the primary after a failover.
if [ "$(local_db "$PORT" postgres "SELECT 1" 2>/dev/null)" = 1 ]; then vault_roles "$PORT"; fi
gate_renew "$here/lib.sh"
tls_prepare

step "packages"
pkg_install ca-certificates curl openssl

step "network"
net_setup "$TRANSPORT"

step "host"
host_tune

step "storage"
storage_prepare "${PG_DATA_ROOT:-/srv/pg}"

step "postgres $PG_VERSION"
pg_install
# This host runs one cluster and nothing else, so it gets a third of the
# machine rather than a quarter: replay is the whole job here, and replay that
# reads from disk is what makes the primary's commits wait.
PG_ONE_CLUSTER_PER_HOST=yes
export PG_ONE_CLUSTER_PER_HOST

[ "$STANDBY_OF" != keyring ] || kr_notes

# Before the copy: the vault opens as soon as this standby follows, and may take rows then.
step "metrics"
metrics_node
metrics_postgres "postgresql://postgres@localhost:$PORT/postgres?sslmode=disable"

step "firewall"
fw_apply "$TRANSPORT" "$PRIVATE_CIDR" "${SSH_PORT:-22}" "${MESH_PORT:-51820}"

step "base backup"
# After a failover this cluster is the vault's primary, and the one on the vault's
# host follows it. An install leaves it so.
cl="${STANDBY_OF}_standby"
cl_is=$(pg_facts "$cl")
if printf '%s\n' "$cl_is" | grep -qx kind=primary; then
	pg_ctlcluster "$PG_VERSION" "$cl" start >/dev/null 2>&1 || true # it may be up
	[ "$STANDBY_OF" != keyring ] || kd_files "$here/lib.sh"
	say "done: $cl was promoted and is the primary of $STANDBY_OF; it stays as it is"
	exit 0
fi
# The primary is installing at the same time; pg_create_standby retries until
# it is listening with the estate's certificate rather than the distribution's.
say "attaching to $STANDBY_PRIMARY_IP:$PRIMARY_PORT (retries while the primary finishes installing)"
trap pg_private_ends EXIT; trap 'exit 1' HUP INT TERM PIPE
pg_numa_interleave "${STANDBY_OF}_standby"
pg_create_standby "${STANDBY_OF}_standby" "$PORT" "$STANDBY_PRIMARY_IP" "$PRIMARY_PORT" "$REPL_PASS"
! pg_wants_restart "${STANDBY_OF}_standby" || pg_ctlcluster "$PG_VERSION" "${STANDBY_OF}_standby" restart >/dev/null 2>&1 || pg_comes_up "${STANDBY_OF}_standby"
pg_in_force "${STANDBY_OF}_standby"
gate_on "${STANDBY_OF}_standby" "$here/lib.sh"
sync

step "ready"
# Asked of this host, about this host. The obvious check — connect to the
# primary and read pg_stat_replication — cannot work: the primary admits only
# the replicator role, only to the replication database, from this address, so
# a psql as "postgres" to database "postgres" is refused and the empty result
# reads as "the primary does not see this standby". It said exactly that while
# replication was streaming and synchronous.
#
# Whether the stream is up is visible here, in pg_stat_wal_receiver. Whether it
# is *synchronous* is a fact about the primary, and the primary's own install
# already blocks until it is, so nothing is lost by not asking twice.
#
# It is given time: the primary restarts in the same install, and a standby that lost it
# tries again every five seconds.
n=0; while :; do
	recovery=$(su postgres -c "psql -d postgres -p $PORT -qtAc 'SELECT pg_is_in_recovery()'" 2>/dev/null || true)
	wal=$(su postgres -c "psql -d postgres -p $PORT -qtAc \"SELECT status FROM pg_stat_wal_receiver\"" 2>/dev/null || true)
	[ "$recovery/$wal" != t/streaming ] && [ "$recovery" != f ] && [ "$n" -lt "${PG_KEEP_TRIES:-45}" ] || break
	n=$((n + 1)); given_up 2
done
case "$recovery/$wal" in
	"t/streaming" ) say "standby for $STANDBY_OF: in recovery, wal receiver streaming" ;;
	"t/" ) fail "this standby is in recovery but has no wal receiver; it is not replicating from $STANDBY_PRIMARY_IP" ;;
	"f/"* ) fail "this cluster is not in recovery: it is not a standby" ;;
	* ) warn "standby for $STANDBY_OF: recovery=$recovery wal receiver='$wal'" ;;
esac
[ "$STANDBY_OF" != keyring ] || kd_files "$here/lib.sh"
say "done: standby of $STANDBY_OF"
