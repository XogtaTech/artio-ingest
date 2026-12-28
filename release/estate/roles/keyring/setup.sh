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
# shellcheck disable=SC1091 # /etc/xogta/secrets.env exists only on an installed host (estate.sh writes it)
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

# shellcheck disable=SC2034 # read by given_up in lib.sh
OF_VAULT=keyring
# The version's own directory, in the unit too: install.sh changes "current" only when this is
# through, and the unit needs the program that it was written for.
BIN=$(readlink -f "$here/..")/bin
vault_opening keyring /etc/xogta/keyring/kek
kd_busy

# kek_of_unit: the version of the KEK that the keyring's unit names, or a drop-in of it.
kek_of_unit() { cat /etc/systemd/system/xogta-artio-keyringd.service /etc/systemd/system/xogta-artio-keyringd.service.d/*.conf 2>/dev/null | sed -n 's/^[^#]*-kek-version[ =]\([0-9][0-9]*\).*/\1/p' | tail -n 1; }
# kek_fits <version> [must]: ends this when a row is under a newer KEK than that. An install by
# 1.0.0.103 or earlier wrote 1 into the unit after a rotation, and people taken in since are
# written under a number that is another key's: which rows those are, a person has to see.
# With must, a database that does not say ends it too. With the KEKs in a KMS the number says
# nothing: each file of the key set has its own.
kek_fits() {
	[ ! -e /etc/xogta/keyring-kms.env ] || return 0
	kf_ask() {
		if [ -n "${primary_at:-}" ]; then vault_db /etc/xogta/keyring/dsn "$1" 2>/dev/null
		else vault_sql "${PG_PORT:-5432}" keyring "$1" 2>/dev/null; fi
	}
	kf_max=$(kf_ask "SELECT to_regclass('public.subject') IS NOT NULL AND to_regclass('public.retained_copy') IS NOT NULL") || kf_max=""
	case $kf_max in
		t ) kf_max=$(kf_ask 'SELECT coalesce(max(v), 0) FROM (SELECT max(dek_version) v FROM subject WHERE dek_ct IS NOT NULL UNION ALL SELECT max(dek_version) FROM retained_copy) x') || kf_max="" ;;
		f ) kf_max=0 ;;
	esac
	[ -n "$kf_max" ] || [ -z "${2:-}" ] || fail "the database did not say under which version of the KEK its keys are. Nothing was changed. Bring it up, and run this again"
	[ "${kf_max:-0}" -le "$1" ] ||
		fail "this vault has keys under version $kf_max of the KEK, and its unit names version $1. An install by 1.0.0.103 or earlier writes that after a rotation, and whoever was taken in since is written under a wrong number. Nothing was changed. What to do is in docs/ESTATE.md, \"A vault whose keys were rotated on 1.0.0.103\""
}
# What the service only reads is root's, before anything here goes by it.
ensure_user keyvault
# shellcheck disable=SC2034 # read by set_rights in lib.sh
SECRETS=/etc/xogta/keyring KEYS=/etc/xogta/keyring/kms VAULT=keyring ACCOUNT=keyvault
kms_known
roots_own "$SECRETS" "$ACCOUNT"
set_rights
dsn_readable "$SECRETS/dsn" keyring
# Before anything is touched, where the database answers.
if [ -z "$(db_elsewhere /etc/xogta/keyring/dsn)" ] && [ "$(local_db "$PG_PORT" postgres "SELECT count(*) FROM pg_database WHERE datname = 'keyring'" 2>/dev/null)" = 1 ]; then
	vault_roles "$PG_PORT"
	vault_settings "$PG_PORT" keyring
fi
kek_now=$(kek_of_unit); [ -z "$kek_now" ] || kek_fits "$kek_now"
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
# One password for the pair's replication user, generated here and kept here:
# the standby is on this host, so nothing else ever needs it.
# The replication password is the operator's when a standby lives on another
# host, because both ends must agree and only estate.sh talks to both.
if [ -n "${KEYRING_REPL_PASS:-}" ]; then
	PG_REPL_PASS=$KEYRING_REPL_PASS
	[ -s /etc/xogta/keyring-pg.env ] || write_secret_env /etc/xogta/keyring-pg.env "PG_REPL_PASS=$PG_REPL_PASS"
elif [ -s /etc/xogta/keyring-pg.env ]; then
	# shellcheck disable=SC1091 # /etc/xogta/keyring-pg.env exists only on the host: this script or an earlier run wrote it (write_secret_env)
	. /etc/xogta/keyring-pg.env
else
	PG_REPL_PASS=$(rand_hex 24)
	write_secret_env /etc/xogta/keyring-pg.env "PG_REPL_PASS=$PG_REPL_PASS"
fi

# The standby is either a second cluster on this host or a whole host of its
# own. Its own host is the deployment worth testing — the commit waits for a
# network hop, which is what a failover plan actually costs — and it is what
# KEYRING_STANDBY_IP selects.
primary_at=$(db_elsewhere /etc/xogta/keyring/dsn)
trap pg_private_ends EXIT; trap 'exit 1' HUP INT TERM PIPE
if [ -n "$primary_at" ]; then
	# Failed over, or a lost host brought back (estate.sh restore): the database is
	# where the DSN file says, and nothing is made here in its place.
	PG_ONE_CLUSTER_PER_HOST=yes
	export PG_ONE_CLUSTER_PER_HOST
	pg_follow keyring "$PG_PORT" "$primary_at" "$PG_REPL_PASS"
elif [ -n "${KEYRING_STANDBY_IP:-}" ]; then
	PG_ONE_CLUSTER_PER_HOST=yes
	export PG_ONE_CLUSTER_PER_HOST
	pg_create_primary keyring "$PG_PORT" "$PG_REPL_PASS" "$KEYRING_STANDBY_IP/32"
	pg_numa_interleave keyring
	pg_move_datadir keyring "${PG_DATA_ROOT:-/srv/pg}"
	pg_tls keyring
	pg_ctlcluster "$PG_VERSION" keyring restart >/dev/null 2>&1 || true
	pg_in_force keyring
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
	pg_in_force keyring
	pg_create_standby keyring_standby "$PG_STANDBY_PORT" 127.0.0.1 "$PG_PORT" "$PG_REPL_PASS"
	pg_ctlcluster "$PG_VERSION" keyring_standby restart >/dev/null 2>&1 || true
	pg_in_force keyring_standby
	pg_wait_attached "$PG_PORT" 120 || fail "the local standby never attached"
	pg_enable_sync keyring "$PG_PORT"
	pg_wait_sync "$PG_PORT" || fail "the standby did not reach sync; artio-keyringd would refuse to mint"
fi
[ -n "$primary_at" ] || say "postgres up: primary $PG_PORT, standby synchronous"
# Beside a primary it does nothing. It is there for the day this side is the standby, and after a
# failover it is that.
gate_files keyring "$here/lib.sh"
if [ -n "$primary_at" ]; then gate_on keyring "$here/lib.sh"
elif [ -z "${KEYRING_STANDBY_IP:-}" ]; then gate_on keyring_standby "$here/lib.sh"; fi

step "database and credentials"
if [ -s /etc/xogta/keyring-db.env ]; then
	# shellcheck disable=SC1091 # /etc/xogta/keyring-db.env exists only on the host: this script wrote it on an earlier run (write_secret_env below)
	. /etc/xogta/keyring-db.env
elif [ -n "$primary_at" ]; then
	fail "the database is on $primary_at and /etc/xogta/keyring-db.env, with its password, is missing. Restore it (estate.sh restore keyring)"
else
	PG_APP_PASS=$(rand_hex 24)
	write_secret_env /etc/xogta/keyring-db.env "PG_APP_PASS=$PG_APP_PASS"
fi
[ -n "$primary_at" ] || { vault_roles "$PG_PORT"; vault_settings "$PG_PORT" keyring; }
[ -n "$primary_at" ] || pg_password_fits "$PG_PORT" keyring keyvault_app "$PG_APP_PASS" || { PG_APP_PASS=$(rand_hex 24); write_secret_env /etc/xogta/keyring-db.env "PG_APP_PASS=$PG_APP_PASS"; }
[ -n "$primary_at" ] || { pg_app_role "$PG_PORT" keyring keyvault_app "$PG_APP_PASS"; pg_password_new "$PG_PORT" keyvault_app "$PG_APP_PASS" /etc/xogta/keyring/dsn; }

install -d -o keyvault -g keyvault -m 0750 "$STATE"
kr_notes
# Every secret artio-keyringd reads is a file of its own under $SECRETS, mode
# 0400 and owned by keyvault in a directory of root's, and $ENVFILE holds only the *_FILE variables
# naming them (and any non-secret setting an operator added). The daemon runs
# with -require-secret-files, so a secret in a plain variable is refused at
# startup rather than read; a variable can be read back from
# /proc/<pid>/environ for the life of the process, a file cannot.
#
# The two KEKs are generated on this host and never leave it. That is the
# property worth having and the one worth writing down: restore this box from
# an image without $SECRETS and every wrapped key in the database is scrap.
# Back that directory up the way an HSM partition would be backed up.
#
sync /etc/xogta

# file:VARIABLE for every secret artio-keyringd reads.
KEYRING_SECRETS="dsn:ARTIO_KEYRING_DSN
kek:ARTIO_KEYRING_KEK
kek-restricted:ARTIO_KEYRING_KEK_RESTRICTED
kek-prior:ARTIO_KEYRING_KEK_PRIOR
kek-restricted-prior:ARTIO_KEYRING_KEK_RESTRICTED_PRIOR
restricted-capability:ARTIO_KEYRING_RESTRICTED_CAPABILITY
api-token:ARTIO_KEYRING_API_TOKEN"

# envfile_get FILE KEY prints KEY's value as write_secret_env writes it
# (single-quoted, a quote inside as '\'') or as installs before that did
# (bare); nothing when FILE or KEY is absent. The file is read, not sourced:
# an old, unquoted DSN's "&" would run the rest of the line as a command.
envfile_get() {
	[ -r "$1" ] || return 0
	sed -n "s/^$2=//p" "$1" | tail -n 1 | sed -e "s/^'\\(.*\\)'\$/\\1/" -e "s/'\\\\''/'/g"
}

# keyring_put NAME VALUE writes $SECRETS/NAME, 0400, owned by keyvault. It is on the
# disk when this returns: no row is wrapped under a KEK that a power cut could take.
# printf is a builtin: the value is never on a command line.
keyring_put() { printf '%s\n' "$2" | put_file "$SECRETS/$1" 0400 keyvault:keyvault; }

# 1. What a new host does not have yet. The KEKs only for a vault that has never
# had any. An env file without them, one KEK without the other, a wrapped KEK, or
# a row in the database each say that there were some, and that something was
# lost: generating would hide it, and make those rows scrap.
#
# A vault whose KEKs are in a KMS (key-custody.sh) has a key set in $SECRETS/kms and may
# have no hex left; none is made.
KMS_STATE=/etc/xogta/keyring-kms.env keks_made=no
if [ -e "$KMS_STATE" ]; then
	for f in set.json operational. restricted.; do
		ls "$SECRETS/kms/active/current/$f"* >/dev/null 2>&1 ||
			fail "$KMS_STATE says the KEKs are in a KMS, and $SECRETS/kms/active/current/$f* is missing. Restore it (estate.sh restore keyring, or your backup)."
	done
	say "the KEKs are kept in a KMS; the key set stays as it is"
elif [ ! -s "$SECRETS/kek" ] || [ ! -s "$SECRETS/kek-restricted" ]; then
	for k in kek kek-restricted; do
		# Empty and not missing: a host that lost power while it was being installed by
		# v1.10.7 or earlier.
		[ ! -e "$SECRETS/$k" ] || [ -s "$SECRETS/$k" ] || [ -e /etc/xogta/opening-keyring ] || fail "$SECRETS/$k is there and empty, as a power cut can leave a file. No KEK was made.
  Put back your copy of $SECRETS, if there is one, and run this again.
  If there is none, nobody can read what was written under that KEK, and no new one changes that. To give it up and begin with an
  empty vault: pg_dropcluster --stop $PG_VERSION keyring here and pg_dropcluster --stop $PG_VERSION keyring_standby on the
  standby's host, rm -r $SECRETS $ENVFILE here, and install both again."
	done
	[ ! -e "$SECRETS/kms/active" ] ||
		fail "$SECRETS/kms holds a key set, and $KMS_STATE, which puts the vault on it, is missing. Restore it (estate.sh restore keyring, or your backup). No KEK was made."
	# A database on another host is of a vault that was: failed over, or restored.
	{ [ -z "$primary_at" ] && ! holds_rows keyring "$PG_PORT" keyring subject retained_copy; } ||
		fail "the database holds keys that the KEKs wrapped, and a KEK is missing from $SECRETS. No KEK was made: a new one would make them unreadable. Restore $SECRETS from your backup."
	[ -e /etc/xogta/opening-keyring ] || { [ ! -e "$SECRETS/kek" ] && [ ! -e "$SECRETS/kek-restricted" ] && [ ! -e "$ENVFILE" ]; } ||
		fail "a KEK is missing from $SECRETS (and $ENVFILE does not hold it). Restore it from backup; generating a new one would make every wrapped key in the database unreadable."
	# An install that was cut before this vault was ever opened may have left one of them.
	[ -s "$SECRETS/kek" ] || keyring_put kek "$(rand_hex 32)"
	[ -s "$SECRETS/kek-restricted" ] || keyring_put kek-restricted "$(rand_hex 32)"
	keks_made=yes
	say "generated the two KEKs in $SECRETS (back the directory up)"
fi
if [ ! -s "$SECRETS/api-token" ]; then
	: "${ARTIO_KEYRING_API_TOKEN:?secrets.env must set ARTIO_KEYRING_API_TOKEN}"
	keyring_put api-token "$ARTIO_KEYRING_API_TOKEN"
fi
# Made anew each time, for the database that it named. The pool size is configuration, not a secret,
# and a box installed with the old default of 72 must not keep it.
dsn=""; [ ! -s "$SECRETS/dsn" ] || dsn=$(dsn_clean "$SECRETS/dsn")
dsn=${dsn#*@}
dsn=${dsn%%/*}
newdsn="postgres://keyvault_app:$PG_APP_PASS@${dsn:-localhost:$PG_PORT}/keyring?sslmode=verify-full&sslrootcert=$TLS/ca.pem&pool_max_conns=$KEYRING_POOL_MAX_CONNS"
[ -s "$SECRETS/dsn" ] && [ "$newdsn" = "$(cat "$SECRETS/dsn")" ] || keyring_put dsn "$newdsn"
unset dsn newdsn

# 2. The env file: a *_FILE for each secret file there is, and every other
# setting carried as it was. Written last, so an install stopped part-way
# still has each secret in one place or the other.
(
	set --
	for pair in $KEYRING_SECRETS; do
		name=${pair%%:*} var=${pair#*:}
		[ -s "$SECRETS/$name" ] && set -- "$@" "${var}_FILE=$SECRETS/$name"
	done
	if [ -r "$ENVFILE" ]; then
		for k in $(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$ENVFILE" | sort -u); do
			secret=no
			for pair in $KEYRING_SECRETS; do
				case $k in "${pair#*:}" | "${pair#*:}_FILE" ) secret=yes ;; esac
			done
			[ "$secret" = yes ] || set -- "$@" "$k=$(envfile_get "$ENVFILE" "$k")"
		done
	fi
	write_secret_env "$ENVFILE" "$@"
)
say "secrets in $SECRETS (0400, keyvault); $ENVFILE names them"
# artio-keyringd reads the certificate and key as its own user.
tls_for "$STATE" keyvault:keyvault

# Which version the KEK is: a rotation makes it 2 and more, and the unit names it. Under a
# wrong number the vault opens nobody it has, and wraps new people so that they do not open
# once the number is right. So what the unit says stays, and nothing is assumed for a KEK
# that this install did not make.
kek_version=$(kek_of_unit)
# A host that was replaced has no unit yet, and its key set says it.
[ -n "$kek_version" ] || [ ! -e "$KMS_STATE" ] || KEK_VERSION="" kek_version=$(find "$SECRETS/kms/active/current/" -name 'operational.[0-9]*' | sed 's/.*\.//' | sort -n | tail -n 1)
if [ -n "${KEK_VERSION:-}" ]; then
	case $KEK_VERSION in *[!0-9]* | 0* ) fail "KEK_VERSION is the number of a version, 1 or more" ;; esac
	[ -z "$kek_version" ] || [ "$kek_version" = "$KEK_VERSION" ] ||
		fail "xogta-artio-keyringd runs with -kek-version $kek_version, and the inventory has KEK_VERSION=$KEK_VERSION. Nothing was changed. If the unit is wrong, change it there (systemctl edit --full xogta-artio-keyringd); else take KEK_VERSION out"
	kek_version=$KEK_VERSION
elif [ -z "$kek_version" ]; then
	[ "$keks_made" = yes ] || [ -e /etc/xogta/opening-keyring ] ||
		fail "this host has a KEK, and no unit that says which version it is (-kek-version). Nothing was changed: with the wrong one nobody in the vault can be read, and new people are written so that they cannot be read later.
  Say which with KEK_VERSION=<number> on this host's line in the inventory, and install again. It is 1 if no KEK of this vault was ever rotated"
	kek_version=1
fi
kek_fits "$kek_version" must
say "the KEK in use is version $kek_version"

step "schema and index"
# As the service's account, with the same files and the same strict mode. Any secret
# variable this shell holds (secrets.env sets the API token) is dropped first:
# beside its _FILE it would be refused as given twice.
keyringd_once() {
	(
		for pair in $KEYRING_SECRETS; do unset "${pair#*:}"; done
		set -a
		# shellcheck disable=SC1090 # $ENVFILE is /etc/xogta/keyring.env, which this script writes above
		. "$ENVFILE"
		# shellcheck disable=SC1090 # written by key-custody.sh when the KEKs are in a KMS
		[ ! -e "$KMS_STATE" ] || . "$KMS_STATE"
		set +a
		# shellcheck disable=SC2034 # read by run_as in lib.sh
		RUN_AS_ENV=$(cat "$ENVFILE" "$KMS_STATE" 2>/dev/null | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' | sort -u | xargs)
		# shellcheck disable=SC2086 # KEYRING_CUSTODY_ARGS is flags, one to a word, or nothing
		run_as keyvault "$BIN/artio-keyringd" -require-secret-files -kek-version "$kek_version" ${KEYRING_CUSTODY_ARGS:-} "$@"
	)
}
until_in_sync keyring "$PG_PORT" "$SECRETS/dsn" "a change of the tables"
kd_migrated "$SECRETS/dsn" keyringd_once -migrate || {
	views=""; [ -n "$primary_at" ] || views=$(vault_sql "$PG_PORT" keyring "SELECT string_agg(relname, ', ' ORDER BY relname) FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('v', 'm', 'f') AND NOT EXISTS (SELECT 1 FROM pg_depend WHERE objid = pg_class.oid AND deptype = 'e')" | LC_ALL=C tr -cd ' -~') || views=""
	[ -z "$views" ] || fail "the keyring's tables could not be brought up to this release, and its database has something in the place of a table, or beside them: $views. The keyring has tables only. Whoever made it had the login of the vault: see docs/ESTATE.md, \"What a stolen login of a vault's database can do\", before you take it away. The vault that was here goes on as it was"
	fail "the keyring's tables could not be brought up to this release (above). The vault that was here goes on as it was. When somebody's transaction holds them, as a pg_dump does, run this again after it"
}
# What an install that was killed left of it can be root's, and is in the way.
as_owner_of "$STATE" rm -rf "$STATE/resolve.idx.building"
# A file that the vault does not know of yet it writes down first, with a standby in sync, and otherwise there is no file. The standby's host is being installed
# just now, and that cuts its connection for a moment. So on this answer alone it is waited for, two minutes at most, and asked again. Nothing is left of a
# try that was refused but the file's own name, which the next one takes.
index_log=$(mktemp) index_n=0
until keyringd_once -index "$STATE/resolve.idx" -build-index >"$index_log" 2>&1; do
	cat "$index_log" >&2
	[ "$index_n" -lt 5 ] && grep -q "synchronous replication is not being enforced" "$index_log" || { rm -f "$index_log"; exit 1; }
	index_n=$((index_n + 1))
	until_in_sync keyring "$PG_PORT" "$SECRETS/dsn" "the keyring's index file"
	say "the index file once more, as the standby is there"
	sleep 2
done
cat "$index_log"; rm -f "$index_log"

step "reveal"
# Authorised reads (artio-ingest ADR 0004): POST /v1/reveal/decrypt, routed
# when estate.sh has given this host a reveal policy, the grants for this
# estate's reveal principal and the issuer whose workload tokens it trusts.
# Public keys only: the issuer's signing key is never on a vault host.
reveal_args=""
if [ -s /etc/xogta/reveal/policy-keyring.json ]; then
	copy_file /etc/xogta/reveal/policy-keyring.json "$STATE/reveal-policy.json" 0640 keyvault:keyvault
	copy_file /etc/xogta/reveal/jwks.json "$STATE/jwks.json" 0644 keyvault:keyvault
	reveal_args="-reveal-policy $STATE/reveal-policy.json -reveal-audience ${REVEAL_AUDIENCE:-artio-keyring}"
	say "reveal policy installed: audience ${REVEAL_AUDIENCE:-artio-keyring}"
else
	rm -f "$STATE/reveal-policy.json" "$STATE/jwks.json"
	say "no reveal policy for this host; /v1/reveal/decrypt stays off"
fi

step "service"
unit_new xogta-artio-keyringd.service <<EOF
[Unit]
Description=xogtatech keyring key vault
After=network-online.target postgresql@$PG_VERSION-keyring.service
Wants=network-online.target
# After this host's cluster and not dependent on it: once the vault has failed over its
# database is on the other host, and a cluster here that is down, or is restarted, must
# not take the vault with it. With its KEKs in a KMS that is down, the daemon tries for
# 45 seconds and exits, and has to be started again for as long as that lasts.
StartLimitIntervalSec=0

[Service]
Type=simple
User=keyvault
Group=keyvault
EnvironmentFile=$ENVFILE
# KEYRING_CUSTODY_ARGS, the key set, when the KEKs are in a KMS; nothing on hex files.
Environment=KEYRING_CUSTODY_ARGS=
EnvironmentFile=-$KMS_STATE
# A power cut between a change of its key set and that set's rights.
ExecStartPre=-+/bin/sh $BIN/../role/key-custody.sh rights
Environment=GOGC=$XOGTA_GOGC
# Its reveal audit lines, one per request, are the record of who opened what;
# journald's default rate limit would drop them under a bulk reveal.
LogRateLimitIntervalSec=0
ExecStart=$BIN/artio-keyringd \\
  -addr $THIS_BIND_IP:$KEYRING_PORT \\
  -admin-addr $THIS_BIND_IP:$KEYRING_ADMIN_PORT \\
  -index $STATE/resolve.idx \\
  -tls-cert $STATE/tls.crt -tls-key $STATE/tls.key -client-ca $STATE/ca.pem \\
  -kek-version $kek_version -require-secret-files${reveal_args:+ $reveal_args} \$KEYRING_CUSTODY_ARGS
# Follow the database its DSN file names, with the KEKs it holds: a failover
# must not need a restart (estate.sh promote).
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5s
# systemd takes an end by SIGHUP for a clean one and would leave it down.
RestartForceExitStatus=SIGHUP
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
ReadWritePaths=$STATE -$KR_NOTES/daemon
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictSUIDSGID=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
# Before the vault opens: nothing after that installs a package or moves what it needs.
step "metrics"
metrics_node
metrics_postgres "postgresql://keyvault_app:$PG_APP_PASS@localhost:$PG_PORT/keyring?sslmode=verify-full&sslrootcert=$TLS/ca.pem"

step "firewall"
fw_apply "$TRANSPORT" "$PRIVATE_CIDR" "${SSH_PORT:-22}" "$MESH_PORT"

step "open"
units_in xogta-artio-keyringd.service
vault_opens keyring
systemctl restart xogta-artio-keyringd.service

step "ready"
# The admin listener is loopback-only, so readiness is asked for here rather
# than from another host.
if wait_http "http://$THIS_BIND_IP:$KEYRING_ADMIN_PORT/ready" 60; then
	say "artio-keyringd ready on $THIS_BIND_IP:$KEYRING_PORT (TLS, client certificates required)"
else
	journalctl -u xogta-artio-keyringd.service -n 20 --no-pager || true
	fail "artio-keyringd did not become ready"
fi
# What the operator's CLI needs to reach this vault, by name: artio-keyring
# reads each credential from the file it is given. Nothing here is a secret,
# but every file it names is, so only root can use it.
OPERATOR_ENV=/etc/xogta/keyring-operator.env
{
	printf 'ARTIO_KEYRING_URI=https://%s:%s\n' "$THIS_BIND_IP" "$KEYRING_PORT"
	printf 'ARTIO_KEYRING_CA=%s\nARTIO_KEYRING_CLIENT_CERT=%s\nARTIO_KEYRING_CLIENT_KEY=%s\n' \
		"$TLS/ca.pem" "$TLS/host.crt" "$TLS/host.key"
	printf 'ARTIO_KEYRING_API_TOKEN_FILE=%s\n' "$SECRETS/api-token"
	[ ! -s "$SECRETS/restricted-capability" ] ||
		printf 'ARTIO_KEYRING_RESTRICTED_CAPABILITY_FILE=%s\n' "$SECRETS/restricted-capability"
} | put_file "$OPERATOR_ENV" 0600
if [ -s "$SECRETS/restricted-capability" ]; then
	say "operator: set -a; . $OPERATOR_ENV; set +a; artio-keyring status -subject <type:id>"
else
	say "erasure, links and rotation are off until $SECRETS/restricted-capability exists (docs/ESTATE.md, \"Erasing a person\")"
fi
[ -n "$primary_at" ] || pg_prewarm_all "$PG_PORT" keyring
if [ ! -e "$KMS_STATE" ]; then warn "the two KEKs are in $SECRETS on this host and nowhere else. If they are lost, nothing in this vault can be read again. Make a copy for whoever keeps such keys: estate.sh backup-keys keyring --for <certificate> (docs/ESTATE.md, \"A copy of the keyring's keys\")"; fi
step "the day"
kd_files "$here/lib.sh"
[ ! -e "$KMS_STATE" ] || say_old_sets
say "done: keyring"
