#!/bin/sh
# Make this host the key vault.
#
# What ends up running: a Postgres primary with a synchronous standby beside
# it, and artio-keyringd in front of them on the mesh address, over TLS, asking every
# caller for a certificate.
#
# The pair is not optional. artio-keyringd refuses to mint a key unless a standby is
# in sync, because a key that does not survive a failover protects data that
# does — so the database comes up as a pair or this script stops.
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
: "${MESH_IF:=wg0}"
: "${MESH_PORT:=51820}"
: "${PG_VERSION:=17}"

TLS=/etc/xogta/tls
for f in ca.pem host.crt host.key; do
	[ -r "$TLS/$f" ] || fail "missing $TLS/$f (estate.sh issues it from the estate CA)"
done

# Sourced here, at the top, and not at the step that first needs a token.
# KEYRING_REPL_PASS is read while building the Postgres pair, long before that
# step: with secrets.env sourced later, the variable was empty there, the role
# generated a random replication password of its own, and the standby — which
# takes the estate's — could never authenticate. On a clean box it failed the
# same way, so the pair only ever came up when both ends happened to agree.
[ -r /etc/xogta/secrets.env ] || fail "missing /etc/xogta/secrets.env (estate.sh writes it)"
# shellcheck disable=SC1091
. /etc/xogta/secrets.env

KEYRING_PORT=${KEYRING_PORT:-18090}
KEYRING_ADMIN_PORT=${KEYRING_ADMIN_PORT:-18091}
PG_PORT=${KEYRING_PG_PORT:-5432}
PG_STANDBY_PORT=${KEYRING_PG_STANDBY_PORT:-5433}
STATE=/var/lib/keyring
ENVFILE=/etc/xogta/keyring.env
# artio-keyringd's Postgres pool. The rule (keyring README, "Sizing the connection
# pool"): the pool must exceed the number of concurrent callers, because each
# key request holds one connection for its whole transaction. It was 2x until
# keyring stopped borrowing a second connection for the replication gate; 72
# here predates six sources and was below even the callers (6 x 16 = 96).
# 6 sources x XOGTA_KEYRING_CONC 16 x 2 = 192, plus headroom: 256. The 2x is
# kept as margin, not as the rule — a binary from before the fix still needs it.
# lib.sh's max_connections (1000) has room for it beside the exporter.
KEYRING_POOL_MAX_CONNS=${KEYRING_POOL_MAX_CONNS:-256}
# Measured 25 Sep: the default GOGC=100 had artio-keyringd and vaultsvc spending
# most of their CPU in the collector on the mint path; 800 is what the
# session ran with.
XOGTA_GOGC=${XOGTA_GOGC:-800}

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
# One password for the pair's replication user, generated here and kept here:
# the standby is on this host, so nothing else ever needs it.
# The replication password is the operator's when a standby lives on another
# host, because both ends must agree and only estate.sh talks to both.
if [ -n "${KEYRING_REPL_PASS:-}" ]; then
	PG_REPL_PASS=$KEYRING_REPL_PASS
	[ -r /etc/xogta/keyring-pg.env ] || write_secret_env /etc/xogta/keyring-pg.env "PG_REPL_PASS=$PG_REPL_PASS"
elif [ -r /etc/xogta/keyring-pg.env ]; then
	# shellcheck disable=SC1091
	. /etc/xogta/keyring-pg.env
else
	PG_REPL_PASS=$(rand_hex 24)
	write_secret_env /etc/xogta/keyring-pg.env "PG_REPL_PASS=$PG_REPL_PASS"
fi

# The standby is either a second cluster on this host or a whole host of its
# own. Its own host is the deployment worth testing — the commit waits for a
# network hop, which is what a failover plan actually costs — and it is what
# KEYRING_STANDBY_IP selects.
if [ -n "${KEYRING_STANDBY_IP:-}" ]; then
	PG_ONE_CLUSTER_PER_HOST=yes
	export PG_ONE_CLUSTER_PER_HOST
	pg_create_primary keyring "$PG_PORT" "$PG_REPL_PASS" "$KEYRING_STANDBY_IP/32"
	pg_numa_interleave keyring
	pg_move_datadir keyring "${PG_DATA_ROOT:-/srv/pg}"
	pg_tls keyring
	pg_ctlcluster "$PG_VERSION" keyring restart >/dev/null 2>&1 || true
	# The standby is installing at the same time. It needs this primary
	# listening with the estate's certificate and holding the replication
	# role, so synchronous replication is switched on only once it has
	# actually attached — before that it would block the primary.
	say "primary on $PG_PORT, waiting for the standby on $KEYRING_STANDBY_IP to attach"
	pg_wait_attached "$PG_PORT" 300 ||
		fail "the standby at $KEYRING_STANDBY_IP never attached; artio-keyringd would refuse to mint"
	pg_enable_sync keyring "$PG_PORT"
	pg_wait_sync "$PG_PORT" 120 ||
		fail "the standby at $KEYRING_STANDBY_IP attached but did not become synchronous"
else
	pg_create_primary keyring "$PG_PORT" "$PG_REPL_PASS"
	pg_numa_interleave keyring
	pg_move_datadir keyring "${PG_DATA_ROOT:-/srv/pg}"
	pg_tls keyring
	pg_ctlcluster "$PG_VERSION" keyring restart >/dev/null 2>&1 || true
	pg_create_standby keyring_standby "$PG_STANDBY_PORT" 127.0.0.1 "$PG_PORT" "$PG_REPL_PASS"
	pg_ctlcluster "$PG_VERSION" keyring_standby restart >/dev/null 2>&1 || true
	pg_wait_attached "$PG_PORT" 120 || fail "the local standby never attached"
	pg_enable_sync keyring "$PG_PORT"
	pg_wait_sync "$PG_PORT" || fail "the standby did not reach sync; artio-keyringd would refuse to mint"
fi
say "postgres up: primary $PG_PORT, standby synchronous"

step "database and credentials"
if [ -r /etc/xogta/keyring-db.env ]; then
	# shellcheck disable=SC1091
	. /etc/xogta/keyring-db.env
else
	PG_APP_PASS=$(rand_hex 24)
	write_secret_env /etc/xogta/keyring-db.env "PG_APP_PASS=$PG_APP_PASS"
fi
pg_app_role "$PG_PORT" keyring keyvault_app "$PG_APP_PASS"

ensure_user keyvault
install -d -o keyvault -g keyvault -m 0750 "$STATE"
# The two KEKs are generated on this host and never leave it. That is the
# property worth having and the one worth writing down: restore this box from
# an image without /etc/xogta/keyring.env and every wrapped key in the database
# is scrap. Back this file up the way an HSM partition would be backed up.
if [ ! -r "$ENVFILE" ]; then
	[ -r /etc/xogta/secrets.env ] || fail "missing /etc/xogta/secrets.env (it carries the API token the source system uses)"
	# shellcheck disable=SC1091
	. /etc/xogta/secrets.env
	: "${ARTIO_KEYRING_API_TOKEN:?secrets.env must set ARTIO_KEYRING_API_TOKEN}"
	write_secret_env "$ENVFILE" \
		"ARTIO_KEYRING_DSN=postgres://keyvault_app:$PG_APP_PASS@localhost:$PG_PORT/keyring?sslmode=verify-full&sslrootcert=$TLS/ca.pem&pool_max_conns=$KEYRING_POOL_MAX_CONNS" \
		"ARTIO_KEYRING_KEK=$(rand_hex 32)" \
		"ARTIO_KEYRING_KEK_RESTRICTED=$(rand_hex 32)" \
		"ARTIO_KEYRING_API_TOKEN=$ARTIO_KEYRING_API_TOKEN"
	say "wrote $ENVFILE (two KEKs, generated here; back it up)"
else
	say "keeping the KEKs already in $ENVFILE"
	# An env file written before values were quoted cannot be read by "set -a;
	# . file": the DSN's "&" ends the assignment and the shell runs the rest as
	# a background job, leaving the variable unset — which the migrate step
	# reported as "ARTIO_KEYRING_DSN is required" while the file plainly contained it.
	# Rewritten through write_secret_env, which quotes. The KEKs are carried
	# across unchanged: regenerating them would turn every wrapped key in the
	# database into scrap.
	(
		set --
		while IFS= read -r line; do
			case $line in '' | \#* ) continue ;; esac
			k=${line%%=*}
			v=${line#*=}
			# Strip one layer of surrounding single quotes if this file has
			# already been normalised, so that re-running changes nothing.
			case $v in
				"'"*"'" ) v=${v#\'}; v=${v%\'} ;;
			esac
			# The pool size is configuration, not a secret, and a box
			# installed with the old default of 72 must not keep it: carry
			# the KEKs, re-apply the pool.
			if [ "$k" = ARTIO_KEYRING_DSN ]; then
				case $v in
					*pool_max_conns=* )
						v=$(printf '%s' "$v" | sed "s/pool_max_conns=[0-9]*/pool_max_conns=$KEYRING_POOL_MAX_CONNS/") ;;
					*'?'* ) v="$v&pool_max_conns=$KEYRING_POOL_MAX_CONNS" ;;
					* ) v="$v?pool_max_conns=$KEYRING_POOL_MAX_CONNS" ;;
				esac
			fi
			set -- "$@" "$k=$v"
		done <"$ENVFILE"
		[ "$#" -gt 0 ] && write_secret_env "$ENVFILE" "$@"
	)
fi
# artio-keyringd reads the certificate and key as its own user.
install -o keyvault -g keyvault -m 0640 "$TLS/host.key" "$STATE/tls.key"
install -o keyvault -g keyvault -m 0644 "$TLS/host.crt" "$STATE/tls.crt"
install -o keyvault -g keyvault -m 0644 "$TLS/ca.pem" "$STATE/ca.pem"

step "schema and index"
# shellcheck disable=SC1090
( set -a; . "$ENVFILE"; set +a; "$XOGTA_INSTALL_DIR/current/bin/artio-keyringd" -migrate )
( set -a; . "$ENVFILE"; set +a; "$XOGTA_INSTALL_DIR/current/bin/artio-keyringd" \
	-index "$STATE/resolve.idx" -build-index )
chown keyvault:keyvault "$STATE/resolve.idx"

step "service"
install_unit xogta-artio-keyringd.service <<EOF
[Unit]
Description=xogtatech keyring key vault
After=network-online.target postgresql@$PG_VERSION-keyring.service
Wants=network-online.target
Requires=postgresql@$PG_VERSION-keyring.service

[Service]
Type=simple
User=keyvault
Group=keyvault
EnvironmentFile=$ENVFILE
Environment=GOGC=$XOGTA_GOGC
ExecStart=$XOGTA_INSTALL_DIR/current/bin/artio-keyringd \\
  -addr $THIS_BIND_IP:$KEYRING_PORT \\
  -admin-addr $THIS_BIND_IP:$KEYRING_ADMIN_PORT \\
  -index $STATE/resolve.idx \\
  -tls-cert $STATE/tls.crt -tls-key $STATE/tls.key -client-ca $STATE/ca.pem \\
  -kek-version 1
Restart=on-failure
RestartSec=5s
# artio-keyringd locks its heap so keys cannot reach swap or a core dump. Without
# these two it refuses to start, which is the behaviour we want: it is the
# difference between a vault and a database with opinions.
AmbientCapabilities=CAP_IPC_LOCK
CapabilityBoundingSet=CAP_IPC_LOCK
LimitMEMLOCK=infinity
LimitCORE=0
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$STATE
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictSUIDSGID=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
systemctl restart xogta-artio-keyringd.service

step "metrics"
metrics_node
metrics_postgres "postgresql://keyvault_app:$PG_APP_PASS@localhost:$PG_PORT/keyring?sslmode=verify-full&sslrootcert=$TLS/ca.pem"

step "firewall"
fw_apply "$TRANSPORT" "$PRIVATE_CIDR" "${SSH_PORT:-22}" "$MESH_PORT"

step "ready"
# The admin listener is loopback-only, so readiness is asked for here rather
# than from another host.
if wait_http "http://$THIS_BIND_IP:$KEYRING_ADMIN_PORT/ready" 60; then
	say "artio-keyringd ready on $THIS_BIND_IP:$KEYRING_PORT (TLS, client certificates required)"
else
	journalctl -u xogta-artio-keyringd.service -n 20 --no-pager || true
	fail "artio-keyringd did not become ready"
fi
pg_prewarm_all "$PG_PORT" keyring
say "done: keyring"
