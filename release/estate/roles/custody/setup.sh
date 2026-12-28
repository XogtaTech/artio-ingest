#!/bin/sh
# Make this host the PCI vault.
#
# What ends up running, in the order they have to start:
#
#   vault      HashiCorp Vault, file storage, TLS, holding k_index and the DEK
#   hmacsvc    no listener at all — a unix socket, and k_index
#   vaultsvc   the DEK and the vault table; TLS, client certificates required
#   tokenize   the token assignment path; TLS, and a certificate of its own
#              to present to vaultsvc
#   gateway    the only door reachable from another host
#
# The test environment segments these with docker networks. There are no docker
# networks here, so the segmentation is: every service but the gateway binds
# loopback, the gateway binds the mesh, and the firewall drops the rest.
# hmacsvc has no TCP listener in any deployment — it is a unix socket, which is
# also why it cannot be moved off this host.
#
# Vault runs with file storage rather than the test environment's dev mode. Dev
# mode keeps its keys in memory, so a restart orphans every token and DEK the
# estate has issued.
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
: "${PARTITIONS:=64}"

TLS=/etc/xogta/tls
for f in ca.pem host.crt host.key; do
	[ -r "$TLS/$f" ] || fail "missing $TLS/$f (estate.sh issues it from the estate CA)"
done
[ -r /etc/xogta/secrets.env ] || fail "missing /etc/xogta/secrets.env (estate.sh writes it)"
# shellcheck disable=SC1091 # /etc/xogta/secrets.env exists only on an installed host (estate.sh writes it)
. /etc/xogta/secrets.env
: "${CUSTODY_SOURCE_CREDENTIAL:?secrets.env must set CUSTODY_SOURCE_CREDENTIAL}"

GATEWAY_PORT=${GATEWAY_PORT:-8443}
TOKENIZE_PORT=${TOKENIZE_PORT:-8081}
VAULTSVC_PORT=${VAULTSVC_PORT:-8444}
VAULT_PORT=${VAULT_PORT:-8200}
PG_PORT=${CUSTODY_PG_PORT:-5432}
PG_STANDBY_PORT=${CUSTODY_PG_STANDBY_PORT:-5433}

CONF=/etc/xogta/custody
STATE=/var/lib/tokenization
RUN=/run/tokenization
# The version's own directory, in the units too: install.sh changes "current" only when this is
# through, and each unit needs the programs that it was written for.
BIN=$(readlink -f "$here/..")/bin

# shellcheck disable=SC2034 # read by given_up in lib.sh
OF_VAULT=custody
vault_opening custody /var/lib/vault/core
# What the services only read is root's, before anything here goes by it.
ensure_user tok
# shellcheck disable=SC2034 # read by set_rights in lib.sh
KEYS=$CONF/kms VAULT=custody ACCOUNT=tok
kms_known
roots_own "$CONF" "$ACCOUNT"
set_rights
dsn_readable "$CONF/vaultsvc-dsn" custody
# Before anything is touched, where the database answers. The step "schema and shards" looks
# again, where it must, and once nothing can be added any more.
if [ -z "$(db_elsewhere "$CONF/vaultsvc-dsn")" ] && [ "$(local_db "$PG_PORT" postgres "SELECT count(*) FROM pg_database WHERE datname = 'tokenization'" 2>/dev/null)" = 1 ]; then
	vault_roles "$PG_PORT"
	vault_settings "$PG_PORT" tokenization
	pg_socket_login "$PG_PORT" || true # for whoever has to look inside, if this ends here
	custody_ours "$PG_PORT" "Nothing was changed, and the release that was here runs on."
fi
# The new services do not start without the tables that this release adds. They are made by the superuser of the database's own host, which is
# another one after a failover. So then they have to be there already.
elsewhere=$(db_elsewhere "$CONF/vaultsvc-dsn")
if [ -n "$elsewhere" ]; then
	command -v psql >/dev/null 2>&1 || pg_install >/dev/null # a host that replaces a lost one has no client yet
	wants=$("$BIN/tok-schemagen" -key-custody | sed -nE 's/^CREATE TABLE (IF NOT EXISTS )?([a-z0-9_]+)[ (].*/\2/p' | sort -u) && [ -n "$wants" ] || fail "tok-schemagen does not say which tables this release has. Nothing was changed"
	has=$(vault_db "$CONF/vaultsvc-dsn" "SELECT 'has ' || tablename FROM pg_tables WHERE schemaname = 'public' UNION ALL SELECT 'end'") && printf '%s\n' "$has" | grep -qx end || fail "custody's database on $elsewhere does not say which tables it has. Nothing was changed. Run this again when it answers"
	lacks=$(for t in $wants; do printf '%s\n' "$has" | grep -qx "has $t" || echo "$t"; done | paste -sd' ' -)
	[ -z "$lacks" ] || fail "custody's database is on $elsewhere since a failover, and is from a release that had no $lacks. The new services do not start without, and only an install beside the database can add them. Nothing was changed, and custody runs on. First bring the database back to this host, with the release that is here: estate.sh promote custody. Then install again"
fi
gate_renew "$here/lib.sh"
tls_prepare

step "packages"
pkg_install ca-certificates curl openssl gnupg jq

step "network"
net_setup "$TRANSPORT"

step "host"
host_tune

step "storage"
storage_prepare "${PG_DATA_ROOT:-/srv/pg}"

step "users and directories"
# One account for the four services, sharing the socket directory. The
# implementation guide's separation is stronger than this — its services cannot
# read each other's memory or key material — and on a single host that
# separation is Vault's policy split below rather than the unix user. A
# deployment that wants both gives each service its own account and a group for
# the socket.
# The services write below $STATE/shards, and nothing beside it.
install -d -o root -g tok -m 0750 "$STATE"
[ ! -L "$STATE/shards" ] || fail "$STATE/shards is a link to $(readlink "$STATE/shards"), and Artio makes none there. Look where it leads, remove it, and run this again"
install -d -o tok -g tok -m 0750 "$STATE/shards"
sync /etc/xogta
install -d -o tok -g tok -m 0750 "$RUN"
printf 'd %s 0750 tok tok -\n' "$RUN" | put_file /etc/tmpfiles.d/xogta-tokenization.conf 0644
tls_for "$CONF" tok:tok

step "hashicorp vault"
if ! command -v vault >/dev/null 2>&1; then
	apt_source hashicorp https://apt.releases.hashicorp.com/gpg \
		"deb [SIGNED] https://apt.releases.hashicorp.com $OS_CODENAME main" || fail "could not fetch HashiCorp's signing key"
	pkg_install vault
fi
install -d -o vault -g vault -m 0750 /var/lib/vault
roots_own /etc/vault.d vault
tls_for "/etc/vault.d" vault:vault
put_file /etc/vault.d/vault.hcl 0640 vault:vault <<EOF
# Loopback only: nothing off this host talks to Vault, and the services that do
# are on this host by design — the key material must not cross a wire at all.
ui = false
disable_mlock = false
storage "file" { path = "/var/lib/vault" }
listener "tcp" {
  address       = "127.0.0.1:$VAULT_PORT"
  tls_cert_file = "/etc/vault.d/tls.crt"
  tls_key_file  = "/etc/vault.d/tls.key"
  tls_min_version = "tls12"
}
api_addr = "https://127.0.0.1:$VAULT_PORT"
EOF
systemctl enable --now vault >/dev/null 2>&1 || systemctl restart vault

# vault: with the token of this install.
unset VAULT_TOKEN
VAULT_PROGRAM=$(command -v vault)
vault() ( [ -z "${VAULT_TOKEN:-}" ] || export VAULT_TOKEN; exec "$VAULT_PROGRAM" "$@" )
export VAULT_ADDR="https://127.0.0.1:$VAULT_PORT" VAULT_CACERT="$TLS/ca.pem"
# vault status exits 0 when unsealed, 2 when sealed (every fresh or restarted
# vault) and 1 when it cannot be asked at all. Only 1 means "not up yet": the
# loop used to wait for 0, so it sat out its full minute on every sealed vault,
# and a vault that never started fell through to the "initialised but the
# unseal key is missing" branch below — a wrong diagnosis that pointed at a
# destructive recovery for a vault that had never been written to.
vault_wait() {
	for _ in $(seq 1 60); do
		rc=0; vault status >/dev/null 2>&1 || rc=$?
		[ "$rc" -ne 1 ] && return 0
		sleep 1
	done
	return 1
}
if ! vault_wait; then
	journalctl -u vault -n 20 --no-pager || true
	fail "HashiCorp Vault is not answering on 127.0.0.1:$VAULT_PORT (see its journal above)"
fi

# ---- What this host keeps of Vault, and what it does not.
#
# Vault's root token is used once, to set Vault up and to issue the installer
# a scoped AppRole (policy xogta-installer: the tokenization paths, the tok-*
# policies and roles, and nothing else), and is then revoked. Every later
# install logs in with that AppRole. Neither the AppRole's secret_id nor the
# unseal key is kept in /etc/xogta: they go to the operator through
# /run/xogta/vault-handoff.env, which estate.sh moves to its state directory
# (<host>/vault-operator.env) and deletes here, and come back for an install
# through /run/xogta/vault-operator.env, which estate.sh deletes afterwards.
# /run is memory: neither file survives a reboot.
#
# VAULT_UNSEAL says what happens after a restart:
#   local   (default) the unseal key is also kept here, encrypted with
#           systemd-creds to this host's credential key (and its TPM, if it
#           has one), mode 0600, and xogta-vault-unseal.service unseals at
#           boot. The services come back without a person. A copy of the disk
#           without the host key is not a copy of the key.
#   manual  no key on this host. After a restart Vault stays sealed and the
#           custody services wait until an operator runs "sh estate.sh unseal",
#           which feeds the key from the operator's machine over ssh's stdin.
#           The production choice: a stolen or imaged host cannot open its
#           vault.
VAULT_UNSEAL=${VAULT_UNSEAL:-local}
case $VAULT_UNSEAL in
	local | manual ) ;;
	* ) fail "VAULT_UNSEAL must be local or manual, not '$VAULT_UNSEAL'" ;;
esac
OPERATOR_ENV=/run/xogta/vault-operator.env
HANDOFF_ENV=/run/xogta/vault-handoff.env
UNSEAL_CRED=/etc/xogta/vault-unseal.cred
UNSEAL_PLAIN=/etc/xogta/vault-unseal.key
install -d -m 0700 /run/xogta

VAULT_UNSEAL_KEY="" VAULT_ROOT_TOKEN="" VAULT_INSTALLER_ROLE_ID="" VAULT_INSTALLER_SECRET_ID=""
handoff=no
# shellcheck disable=SC1090 # $OPERATOR_ENV is /run/xogta/vault-operator.env, written on this host at run time
[ -s "$OPERATOR_ENV" ] && . "$OPERATOR_ENV"

# unseal_key_here prints the key this host keeps (VAULT_UNSEAL=local), if any.
unseal_key_here() {
	if [ -s "$UNSEAL_CRED" ]; then
		systemd-creds decrypt --name=vault-unseal "$UNSEAL_CRED" - 2>/dev/null
	elif [ -s "$UNSEAL_PLAIN" ]; then
		cat "$UNSEAL_PLAIN"
	fi
}
[ -n "$VAULT_UNSEAL_KEY" ] || VAULT_UNSEAL_KEY=$(unseal_key_here || true)

# opens_keys: whether the key set opens now, with the services' own logins and every
# version there is. Not with this install's own token for the Vault on this host.
KMS_STATE=/etc/xogta/custody-kms.env
opens_keys() {
	for k in k_index dek; do (unset VAULT_TOKEN; "$BIN/tok-keys" set check -base "$CONF/kms" -kind "$k") >/dev/null 2>&1 || return 1; done
}
set_versions() { (cd "$CONF/kms/active/current" 2>/dev/null && ls "$1".[0-9]* 2>/dev/null) | sed 's/.*\.//' | sort -n; }

# deks_cover: whether every card is sealed under a DEK that is in the key set. No answer
# from the database is no.
deks_cover() {
	have=$(set_versions dek | paste -sd, -)
	[ -n "$have" ] && [ "$(vault_db "$CONF/vaultsvc-dsn" "SELECT count(*) FROM (SELECT 1 FROM vault WHERE dek_version NOT IN ($have) LIMIT 1) s" 2>/dev/null)" = 0 ]
}

# cards_here: whether this host's database holds cards, which only the keys that
# were there open. No key is made, and no Vault destroyed, beside them.
# A database on another host is of a vault that was: failed over, or restored. With
# the keys in a KMS, this host's Vault holds none that anything needs, if they do open:
# where they are lost, it can have the last copy.
primary_at=$(db_elsewhere "$CONF/vaultsvc-dsn")
KMS_NOTE=""
cards_here() {
	if [ -e "$KMS_STATE" ]; then
		# On a host that replaces a lost one this comes before Postgres, with its client.
		command -v psql >/dev/null 2>&1 || pg_install >/dev/null
		if ! opens_keys; then KMS_NOTE=" This vault's keys are in a KMS, and the key set in $CONF/kms does not open now, so this Vault may have the only copy."
		elif ! deks_cover; then KMS_NOTE=" This vault's keys are in a KMS, and the database at ${primary_at:-this host} did not say that every card is sealed under a DEK of the key set, so this Vault may have the only copy."
		else return 1; fi
	fi
	[ -z "$primary_at" ] || return 0
	holds_rows custody "$PG_PORT" tokenization vault pan_index index_key_check
}

# UNUSED is there from before this host's Vault is initialised until the operator has its
# unseal key. No key is made in it before that, so a run that was cut in between has lost
# a Vault with nothing in it, and the next one begins again.
UNUSED=/etc/xogta/vault-unused
vault_init() {
	put_file "$UNUSED" 0600 </dev/null
	out=$(vault operator init -key-shares=1 -key-threshold=1 -format=json)
	VAULT_UNSEAL_KEY=$(printf '%s' "$out" | jq -r '.unseal_keys_b64[0]')
	VAULT_ROOT_TOKEN=$(printf '%s' "$out" | jq -r '.root_token')
	is_word "$VAULT_UNSEAL_KEY" && is_word "$VAULT_ROOT_TOKEN" || fail "Vault did not say its unseal key. Nothing is in it yet: run the install again"
	# Handed over at once, before anything else can fail: a vault whose only
	# key died with a half-finished install is a vault nobody can open.
	write_secret_env "$HANDOFF_ENV" "VAULT_UNSEAL_KEY=$VAULT_UNSEAL_KEY"
	handoff=yes
	rm -f "$UNSEAL_CRED" "$UNSEAL_PLAIN"
}

vault_reset() {
	systemctl stop vault >/dev/null 2>&1 || true
	# Beside it, not removed: somebody may have put a backup back there.
	aside=/var/lib/vault.set-aside-$(date -u +%Y%m%dT%H%M%SZ)
	# What is in it, and not the directory, which can be a disk of its own.
	install -d -o vault -g vault -m 0700 "$aside"
	as_owner_of /var/lib/vault find /var/lib/vault -mindepth 1 -maxdepth 1 -exec mv -t "$aside" {} +
	sync
	warn "what was in /var/lib/vault is in $aside. If you need nothing of it, remove it"
	systemctl start vault
	vault_wait || fail "HashiCorp Vault did not come back after the reset"
	vault_init
}

# vault_says <vault's words>...: what Vault answers. A pipe behind it hides that it did not answer, and an
# empty role id or secret id leaves the services down. So it is asked by itself, and the install ends here.
vault_says() {
	vs_a=$(vault "$@") && [ -n "$vs_a" ] || fail "Vault did not answer \"vault $*\" (above). Run the install again"
	vs_a=$(printf '%s\n' "$vs_a" | tr -d '\r')
	case "$*" in *-field=* ) is_word "$vs_a" || fail "what Vault answered to \"vault $*\" is no id. Run the install again" ;; esac
	printf '%s\n' "$vs_a"
}
# vault_unseal opens this host's Vault with the key at hand.
vault_unseal() {
	printf '{"key":"%s"}' "$VAULT_UNSEAL_KEY" |
		curl -fsS --cacert "$VAULT_CACERT" -X PUT --data-binary @- "$VAULT_ADDR/v1/sys/unseal" >/dev/null
	vault status -format=json | jq -e '.sealed == false' >/dev/null
}

# root_again makes a root token with the unseal key, to issue the installer's credential
# once more: one that was made and never reached the operator is of use to nobody. Vault
# answers that request without a token only if its configuration says so. For these moments
# it runs on another one, on this host's loopback as always. That is in /run, so a restart
# of the host ends it, and a timer does after two minutes, whatever becomes of this
# script. Each step is in the journal (journalctl -t xogta-custody).
OPENED=/run/systemd/system/vault.service.d/xogta-generate-root.conf OPEN_HCL=/run/xogta-vault-open.hcl
said() { logger -t xogta-custody "$1"; }
root_close() {
	if [ -e "$OPENED" ]; then
		rm -f "$OPENED" "$OPEN_HCL"
		systemctl daemon-reload
		systemctl restart vault
		said "HashiCorp Vault answers generate-root only with a token again"
	fi
	# The timer goes last: until here it was what would close it. That of a run that was killed
	# would keep the next from having its own; when it is at work already, it is waited for.
	systemctl stop xogta-generate-root-close.timer >/dev/null 2>&1 || true
	n=0; while systemctl is-active --quiet xogta-generate-root-close.service && [ $n -lt 60 ]; do n=$((n + 1)); sleep 1; done
	systemctl reset-failed xogta-generate-root-close.timer xogta-generate-root-close.service >/dev/null 2>&1 || true
}
root_again() {
	{ cat /etc/vault.d/vault.hcl; echo 'enable_unauthenticated_access = ["generate-root"]'; } >"$OPEN_HCL"
	chown root:vault "$OPEN_HCL"; chmod 0640 "$OPEN_HCL"
	systemd-run -q --on-active=120 --unit=xogta-generate-root-close sh -c "rm -f $OPENED $OPEN_HCL; systemctl daemon-reload; systemctl restart vault; systemctl restart xogta-vault-unseal; logger -t xogta-custody 'closed by its timer: HashiCorp Vault answers generate-root only with a token again'" ||
		{ rm -f "$OPEN_HCL"; again_why="the timer that closes this again could not be set, so it was not opened"; return 1; }
	mkdir -p "$(dirname "$OPENED")"
	printf '[Service]\nExecStart=\nExecStart=%s server -config=%s\n' "$VAULT_PROGRAM" "$OPEN_HCL" >"$OPENED"
	systemctl daemon-reload
	said "HashiCorp Vault answers generate-root without a token, for at most two minutes: the installer's credential was lost"
	systemctl restart vault && vault_wait && vault_unseal &&
		otp=$(vault operator generate-root -generate-otp) &&
		nonce=$(vault operator generate-root -init -otp="$otp" -format=json | jq -r .nonce) &&
		token=$(printf '%s' "$VAULT_UNSEAL_KEY" | vault operator generate-root -nonce="$nonce" -format=json - | jq -r '.encoded_root_token // .encoded_token') &&
		VAULT_ROOT_TOKEN=$(printf '%s' "$token" | vault operator generate-root -decode=- -otp="$otp") || VAULT_ROOT_TOKEN=""
	root_close
	if ! vault_wait || ! vault_unseal || [ -z "$VAULT_ROOT_TOKEN" ]; then
		again_why="Vault did not make a root token with its unseal key"
		# If it was made, it goes now, or with the next install, which revokes earlier ones.
		[ -z "$VAULT_ROOT_TOKEN" ] || (VAULT_TOKEN=$VAULT_ROOT_TOKEN; vault token revoke -self) >/dev/null 2>&1 || true
		return 1
	fi
	made=$(VAULT_TOKEN=$VAULT_ROOT_TOKEN; vault token lookup -format=json) || made=""
	said "a root token was made with the unseal key, to issue the installer's credential; its accessor is $(printf '%s\n' "$made" | jq -r .data.accessor)"
}
root_close # what an install that was killed left open

if [ -e "$UNUSED" ] && ! cards_here && vault status -format=json 2>/dev/null | jq -e '.initialized == true' >/dev/null; then
	vault_reset
	say "vault initialised again: an earlier install stopped before the operator had its unseal key, and nothing was in it"
elif vault status -format=json 2>/dev/null | jq -e '.initialized == false' >/dev/null; then
	! cards_here ||
		fail "the database on this host holds cards, and HashiCorp Vault at /var/lib/vault is empty. Nothing was made: new keys would give every card a second token and open none. Restore /var/lib/vault from your backup.$KMS_NOTE"
	vault_init
	say "vault initialised"
elif [ -z "$VAULT_UNSEAL_KEY" ] && [ "${XOGTA_VAULT_RESET:-no}" = yes ]; then
	# The recovery from a half-finished install: Vault was initialised and
	# its unseal key never reached anyone, so nothing can open it again.
	# Wiping is safe only because a vault nobody can unseal holds nothing
	# anybody can read — but it is opt-in, and it says what it is doing,
	# because the same command against a working vault would destroy every
	# token and DEK this estate has issued.
	! cards_here ||
		fail "XOGTA_VAULT_RESET=yes would destroy the keys of the cards in this host's database. Nothing was destroyed. Restore estate-state/<host>/vault-operator.env, which has the unseal key, or /var/lib/vault, from your backup.$KMS_NOTE"
	warn "XOGTA_VAULT_RESET=yes: setting the unopenable vault at /var/lib/vault aside and starting again"
	vault_reset
	say "vault re-initialised"
elif [ -z "$VAULT_UNSEAL_KEY" ] && vault status -format=json 2>/dev/null | jq -e '.sealed == true' >/dev/null; then
	fail "vault at /var/lib/vault is sealed and no unseal key is available to this install. If there is none anywhere, nobody can read the keys in it, nor any card sealed with them.
  estate.sh supplies it from estate-state/<host>/vault-operator.env (VAULT_UNSEAL=manual), or this host
  keeps it in $UNSEAL_CRED (VAULT_UNSEAL=local). Restore that file, or unseal by hand and re-run.
  If this host has never held real keys — a failed first install, which is the usual cause — recover with:
      XOGTA_VAULT_RESET=yes sh $here/setup.sh"
fi
# opened: the key at hand has opened this Vault just now. While it is open nobody can tell.
opened=no
if vault status -format=json | jq -e '.sealed == true' >/dev/null; then
	if ! vault_unseal; then
		# The operator's may be of another Vault than the one that is here, and this host's not.
		at_hand=$VAULT_UNSEAL_KEY VAULT_UNSEAL_KEY=$(unseal_key_here || true)
		[ -n "$VAULT_UNSEAL_KEY" ] && [ "$VAULT_UNSEAL_KEY" != "$at_hand" ] && vault_unseal ||
			fail "the unseal key did not open this Vault. If /var/lib/vault was put back from a backup, its key is the one of that time: look beside estate-state/<host>/vault-operator.env for an older file, and put it back as that"
	fi
	opened=yes
fi

# An install of v1.10.7 or earlier that was cut before it ended left keys in use, and the
# installer's credential and perhaps the unseal key with nobody.
if [ -z "$VAULT_ROOT_TOKEN" ] && [ -z "$VAULT_INSTALLER_SECRET_ID" ] && [ -n "$VAULT_UNSEAL_KEY" ]; then
	root_again || fail "no credential for this Vault reached the operator, and another could not be made just now: $again_why. The keys in it are untouched, and custody goes on. Run estate.sh install again. If that ends the same way, keep a copy of /var/lib/vault and of the unseal key before anything else: $UNSEAL_CRED has it"
	write_secret_env "$HANDOFF_ENV" "VAULT_UNSEAL_KEY=$VAULT_UNSEAL_KEY"
	handoff=yes
	say "this Vault's credential never reached the operator; making another with its unseal key"
fi

# ---- An administrative token for this install.
if [ -n "$VAULT_ROOT_TOKEN" ]; then
	VAULT_TOKEN=$VAULT_ROOT_TOKEN
	# However this ends, the root token does not outlive it. One that an install which was
	# killed left behind goes now: nobody has it, and it would never expire.
	trap 'vault token revoke -self >/dev/null 2>&1 || true; rm -f "$OPERATOR_ENV"' EXIT
	it_says=$(vault_says token lookup -format=json); mine=$(printf '%s\n' "$it_says" | jq -r .data.accessor)
	[ -n "$mine" ] && [ "$mine" != null ] || fail "Vault did not say which token this is. Run the install again"
	it_says=$(vault_says list -format=json auth/token/accessors)
	for a in $(printf '%s\n' "$it_says" | jq -r '.[]'); do
		[ "$a" != "$mine" ] || continue
		it_says=$(vault token lookup -format=json -accessor "$a" 2>&1) ||
			{ case $it_says in *"invalid accessor"* ) continue ;; esac # it has ended since the list was made
			warn "what the Vault token with the accessor $a may do could not be asked. If it is there still, and is a root token of an earlier install that was killed, revoke it: vault token revoke -accessor $a"; continue; }
		if printf '%s\n' "$it_says" | jq -e '.data.policies | index("root")' >/dev/null; then
			vault token revoke -accessor "$a" >/dev/null
			logger -t xogta-custody "revoked an earlier root token, accessor $a"
		fi
	done
	# Set up with the root token, once: the mounts, and the installer's own
	# AppRole that every later install uses instead.
	vault secrets list -format=json | jq -e '."secret/"' >/dev/null 2>&1 ||
		vault secrets enable -path=secret -version=2 kv >/dev/null
	vault auth list -format=json | jq -e '."approle/"' >/dev/null 2>&1 ||
		vault auth enable approle >/dev/null
	# A new Vault beside keys in a KMS, on a host that replaces a lost one: with the same marks
	# as "forget" leaves, so that an install of 1.0.0.103 makes no keys here.
	if [ -e "$KMS_STATE" ]; then
		for key in k_index dek; do vault kv metadata put -cas-required=true "secret/tokenization/$key" >/dev/null || fail "$key could not be marked as one that is in a KMS"; done
	fi
	# Create, not update, on the keys: the installer can lay a key down where
	# there is none and never read or replace one. Metadata read is how it
	# tells which.
	vault policy write xogta-installer - >/dev/null <<'POLICY'
path "sys/mounts" { capabilities = ["read"] }
path "sys/auth" { capabilities = ["read"] }
path "secret/metadata/tokenization/*" { capabilities = ["read"] }
path "secret/data/tokenization/*" { capabilities = ["create"] }
path "sys/policies/acl/tok-*" { capabilities = ["create", "update", "read"] }
path "auth/approle/role/tok-*" { capabilities = ["create", "update", "read"] }
POLICY
	vault write auth/approle/role/xogta-installer token_policies=xogta-installer \
		token_ttl=30m token_max_ttl=1h secret_id_ttl=0 >/dev/null
	VAULT_INSTALLER_ROLE_ID=$(vault_says read -field=role_id auth/approle/role/xogta-installer/role-id)
	VAULT_INSTALLER_SECRET_ID=$(vault_says write -f -field=secret_id auth/approle/role/xogta-installer/secret-id)
	write_secret_env "$HANDOFF_ENV" "VAULT_UNSEAL_KEY=$VAULT_UNSEAL_KEY" \
		"VAULT_INSTALLER_ROLE_ID=$VAULT_INSTALLER_ROLE_ID" "VAULT_INSTALLER_SECRET_ID=$VAULT_INSTALLER_SECRET_ID"
	handoff=yes
	# The root token's work is done. Revoked, and proved revoked: a root
	# token that still works anywhere is the vault's every key.
	vault token revoke -self >/dev/null
	if (VAULT_TOKEN=$VAULT_ROOT_TOKEN; vault token lookup) >/dev/null 2>&1; then
		fail "the root token still works after revoke-self"
	fi
	logger -t xogta-custody "the root token with accessor $mine is revoked"
	say "root token revoked; later installs use the xogta-installer AppRole"
	VAULT_ROOT_TOKEN=""
fi
# The unseal key and the installer's credential are in memory here until the operator has
# them on disk. No key is made in this Vault, and so no card taken, before that: after a
# power cut nobody could open them, or go on with the install. estate.sh takes them while
# this runs, and removes them here.
if [ "$handoff" = yes ]; then
	say "waiting for the operator's machine to take this Vault's unseal key ($HANDOFF_ENV)"
	n=0; while [ -e "$HANDOFF_ENV" ]; do
		n=$((n + 1))
		[ "$n" -le "${HANDOFF_TRIES:-120}" ] || fail "nobody has taken $HANDOFF_ENV, which has the only unseal key. Nothing was put in this Vault. Move that file to your secure store, put a copy at $OPERATOR_ENV and run this again"
		sleep 5
	done
fi
rm -f "$UNUSED"
sync /etc/xogta
[ -n "$VAULT_INSTALLER_ROLE_ID" ] && [ -n "$VAULT_INSTALLER_SECRET_ID" ] ||
	fail "no credential for Vault: estate.sh supplies the installer AppRole from estate-state/<host>/vault-operator.env.
  Run this role through \"sh estate.sh install\", or put that file at $OPERATOR_ENV first."
VAULT_TOKEN=$(vault write -field=token auth/approle/login \
	role_id="$VAULT_INSTALLER_ROLE_ID" secret_id=- <<EOS
$VAULT_INSTALLER_SECRET_ID
EOS
) || fail "the installer AppRole was refused by Vault"
# The hmacsvc that the k_index is proved with ("k_index", below) holds that key. It ends with the
# install, and one that a killed install left ends here.
prove_unit=/run/systemd/system/xogta-tok-prove.service prove_run=/run/tokenization-prove
prove_ends() { systemctl stop xogta-tok-prove.service >/dev/null 2>&1 || true; [ ! -e "$prove_unit" ] || { rm -f "$prove_unit"; systemctl daemon-reload; }; }
prove_ends
# Revoked when the install ends, however it ends.
trap 'prove_ends; pg_private_ends; vault token revoke -self >/dev/null 2>&1 || true; rm -f "$OPERATOR_ENV"' EXIT
trap 'exit 1' HUP INT TERM PIPE

# ---- The unseal key, by VAULT_UNSEAL.
if [ "$VAULT_UNSEAL" = local ]; then
	local_key=$(unseal_key_here || true)
	# The one kept here is another after /var/lib/vault was put back from a backup: this Vault
	# would not open by itself at the next restart.
	if [ -n "$local_key" ] && [ "$local_key" != "$VAULT_UNSEAL_KEY" ] && [ "$opened" = no ]; then
		warn "the unseal key that this host keeps is another than the operator's, and which one opens this Vault cannot be told while it is open. Nothing was changed. When nobody uses the vault: systemctl restart vault, and then this install again"
	elif [ "$local_key" != "$VAULT_UNSEAL_KEY" ]; then
		rm -f "$UNSEAL_CRED" "$UNSEAL_PLAIN"
		if command -v systemd-creds >/dev/null 2>&1 &&
			printf '%s' "$VAULT_UNSEAL_KEY" | (umask 077; systemd-creds encrypt --name=vault-unseal - "$UNSEAL_CRED") >/dev/null 2>&1 &&
			[ "$(systemd-creds decrypt --name=vault-unseal "$UNSEAL_CRED" - 2>/dev/null)" = "$VAULT_UNSEAL_KEY" ]; then
			sync "$UNSEAL_CRED"; sync "$(dirname "$UNSEAL_CRED")"
			say "unseal key kept here encrypted to this host ($UNSEAL_CRED)"
		else
			rm -f "$UNSEAL_CRED"
			printf '%s\n' "$VAULT_UNSEAL_KEY" | put_file "$UNSEAL_PLAIN" 0400
			warn "systemd-creds cannot encrypt here; unseal key kept as a plain 0400 file, $UNSEAL_PLAIN"
		fi
	fi
	chmod 0600 "$UNSEAL_CRED" 2>/dev/null || true
else
	rm -f "$UNSEAL_CRED" "$UNSEAL_PLAIN"
	say "VAULT_UNSEAL=manual: no unseal key on this host; after a restart, run \"sh estate.sh unseal\""
fi
if [ "$handoff" = yes ] && [ -s "$HANDOFF_ENV" ]; then
	say "Vault's unseal key and the installer's credential are in $HANDOFF_ENV for the operator."
	say "estate.sh moves them to its state directory; installed by hand, move the file to your secure store now."
fi

# The unseal step at boot, and its script. local: unseal from the credential
# systemd decrypts into this unit alone. manual: wait, however long, for a
# person; the custody services require this unit, so they start the moment
# the vault opens. Through Vault's HTTP API on stdin, so the key is on no
# command line.
install -d -m 0755 /usr/local/lib/xogta
put_file /usr/local/lib/xogta/vault-unseal.sh 0755 <<'UNSEAL'
#!/bin/sh
# Written by the custody role. $1: local or manual.
set -u
url="$VAULT_ADDR/v1/sys"
sealed() { ! curl -fsS --cacert "$VAULT_CACERT" "$url/seal-status" 2>/dev/null | grep -q '"sealed":false'; }
for _ in $(seq 1 60); do curl -fsS --cacert "$VAULT_CACERT" "$url/seal-status" >/dev/null 2>&1 && break; sleep 1; done
sealed || exit 0
if [ "$1" = local ]; then
	if [ -n "${CREDENTIALS_DIRECTORY:-}" ] && [ -s "$CREDENTIALS_DIRECTORY/vault-unseal" ]; then
		key=$(cat "$CREDENTIALS_DIRECTORY/vault-unseal")
	else
		key=$(cat /etc/xogta/vault-unseal.key)
	fi
	printf '{"key":"%s"}' "$key" | curl -fsS --cacert "$VAULT_CACERT" -X PUT --data-binary @- "$url/unseal" >/dev/null
	sealed && { echo "vault is still sealed after unsealing" >&2; exit 1; }
	exit 0
fi
echo "vault is sealed (VAULT_UNSEAL=manual); waiting for an operator: sh estate.sh unseal"
while sealed; do sleep 5; done
echo "vault unsealed"
UNSEAL
unseal_cred_line=""
if [ "$VAULT_UNSEAL" = local ] && [ -s "$UNSEAL_CRED" ]; then
	unseal_cred_line="LoadCredentialEncrypted=vault-unseal:$UNSEAL_CRED"
fi
install_unit xogta-vault-unseal.service <<UNIT
[Unit]
Description=unseal HashiCorp Vault for the custody services ($VAULT_UNSEAL)
After=vault.service
Requires=vault.service
Before=xogta-tok-hmacsvc.service

[Service]
Type=oneshot
RemainAfterExit=true
TimeoutStartSec=infinity
Environment=VAULT_ADDR=https://127.0.0.1:$VAULT_PORT
Environment=VAULT_CACERT=$TLS/ca.pem
$unseal_cred_line
ExecStart=/usr/local/lib/xogta/vault-unseal.sh $VAULT_UNSEAL

[Install]
WantedBy=multi-user.target
UNIT

step "key material and policies"
# Generated here, so a copy of this script is not a copy of the keys. One
# version of each: a KV version is a key generation, and k2 exists only after a
# rotation makes it. Asked of the metadata: the installer may create a key
# but never read one.
# Not when they are in a KMS (key-custody.sh), where the KV may hold none.
if [ -e "$KMS_STATE" ]; then
	for f in set.json k_index. dek.; do
		ls "$CONF/kms/active/current/$f"* >/dev/null 2>&1 ||
			fail "custody's keys are in a KMS, and $CONF/kms/active/current/$f* is missing. Restore it (estate.sh restore custody, or your backup)."
	done
	# The services do not read this host's Vault, and do not wait for it.
	unseal_requires=""
	say "k_index and the DEK are kept in a KMS; the key set stays as it is"
else
	for key in k_index dek; do
		if said=$(vault kv metadata get -format=json "secret/tokenization/$key" 2>&1); then
			there=$(printf '%s' "$said" | jq '[(.data.versions // {})[] | select(.destroyed | not)] | length') || there=""
			case $there in
				"" | *[!0-9]* ) fail "Vault did not say which versions of $key it has, so nothing was changed: $said" ;;
				0 ) fail "every version of $key in the KV was destroyed, as \"key-custody custody forget\" does when the keys are in a KMS, and $KMS_STATE, which puts custody on them, is missing. Restore it and $CONF/kms (estate.sh restore custody, or your backup). No key was made." ;;
			esac
			continue
		fi
		case $said in *"No value found"* ) ;; * ) fail "Vault did not say whether it holds $key, so none was made: $said" ;; esac
		[ ! -e "$CONF/kms/active" ] ||
			fail "the KV holds no $key, $CONF/kms holds a key set, and $KMS_STATE, which puts custody on it, is missing. Restore it (estate.sh restore custody, or your backup). No key was made."
		! cards_here ||
			fail "the database holds cards, and Vault holds no $key. None was made: a new one would give every card a second token, or open none. Restore /var/lib/vault from your backup."
		vault kv put "secret/tokenization/$key" key="$(rand_hex 32)" >/dev/null
	done
	# Vault's file storage does not sync what it writes. No card is tokenized under a
	# key that a power cut could take.
	sync
	unseal_requires="Requires=xogta-vault-unseal.service"
fi

# The capability split, as policy. This is the part the code cannot do for
# itself: the two services must be unable to hold each other's key, and here
# Vault refuses rather than a process declining to ask.
printf 'path "secret/data/tokenization/k_index" { capabilities = ["read"] }\npath "secret/metadata/tokenization/k_index" { capabilities = ["read"] }\n' |
	vault policy write tok-hmac - >/dev/null
printf 'path "secret/data/tokenization/dek" { capabilities = ["read"] }\npath "secret/metadata/tokenization/dek" { capabilities = ["read"] }\n' |
	vault policy write tok-vault - >/dev/null
# The rotation tool is the documented exception: recomputing needs both keys at
# once, and it is the only identity granted both. Its role exists; its
# secret_id is issued when a rotation is run, not kept.
printf 'path "secret/data/tokenization/*" { capabilities = ["read"] }\npath "secret/metadata/tokenization/*" { capabilities = ["read"] }\n' |
	vault policy write tok-rotate - >/dev/null

# The services' secret_ids go straight into their files (services, below);
# nothing else on this host holds them.
for role in hmac vault rotate; do
	vault write "auth/approle/role/tok-$role" \
		token_policies="tok-$role" token_ttl=1h token_max_ttl=4h >/dev/null
done
HMAC_RID=$(vault_says read -field=role_id auth/approle/role/tok-hmac/role-id)
VAULT_RID=$(vault_says read -field=role_id auth/approle/role/tok-vault/role-id)
HMAC_SID=$(vault_says write -f -field=secret_id auth/approle/role/tok-hmac/secret-id)
VAULT_SID=$(vault_says write -f -field=secret_id auth/approle/role/tok-vault/secret-id)
say "policies and AppRoles issued: one identity per service"

step "postgres $PG_VERSION"
pg_install
# The replication password is the operator's when a standby lives on another
# host, because both ends must agree and only estate.sh talks to both.
# Read first, always. The application password lives only in this file, and
# when the estate supplies the replication password the branch below used to
# skip the read entirely: PG_APP_PASS came back empty, a fresh one was
# generated, and the services were handed a password that the existing tok_app
# role did not have. Every re-install broke its own database login.
if [ -s /etc/xogta/custody-pg.env ]; then
	# shellcheck disable=SC1091 # /etc/xogta/custody-pg.env exists only on the host: this script wrote it on an earlier run (write_secret_env below)
	. /etc/xogta/custody-pg.env
fi
if [ -n "${CUSTODY_REPL_PASS:-}" ]; then
	PG_REPL_PASS=$CUSTODY_REPL_PASS
	[ -s /etc/xogta/custody-pg.env ] || write_secret_env /etc/xogta/custody-pg.env "PG_REPL_PASS=$PG_REPL_PASS"
elif [ -s /etc/xogta/custody-pg.env ]; then
	:
else
	PG_REPL_PASS=$(rand_hex 24)
	PG_APP_PASS=$(rand_hex 24)
	write_secret_env /etc/xogta/custody-pg.env "PG_REPL_PASS=$PG_REPL_PASS" "PG_APP_PASS=$PG_APP_PASS"
fi
if [ -z "${PG_APP_PASS:-}" ]; then
	PG_APP_PASS=$(rand_hex 24)
	write_secret_env /etc/xogta/custody-pg.env "PG_REPL_PASS=$PG_REPL_PASS" "PG_APP_PASS=$PG_APP_PASS"
fi
if [ -n "$primary_at" ]; then
	# Failed over, or a lost host brought back (estate.sh restore): the database is
	# where the DSN file says, and nothing is made here in its place.
	PG_ONE_CLUSTER_PER_HOST=yes
	export PG_ONE_CLUSTER_PER_HOST
	pg_follow custody "$PG_PORT" "$primary_at" "$PG_REPL_PASS"
elif [ -n "${CUSTODY_STANDBY_IP:-}" ]; then
	PG_ONE_CLUSTER_PER_HOST=yes
	export PG_ONE_CLUSTER_PER_HOST
	pg_create_primary custody "$PG_PORT" "$PG_REPL_PASS" "$CUSTODY_STANDBY_IP/32"
	pg_numa_interleave custody
	pg_move_datadir custody "${PG_DATA_ROOT:-/srv/pg}"
	pg_tls custody
	pg_takes custody
	# The standby is installing at the same time. It needs this primary
	# listening with the estate's certificate and holding the replication
	# role, so synchronous replication is switched on only once it has
	# actually attached — before that it would block the primary.
	say "primary on $PG_PORT, waiting for the standby on $CUSTODY_STANDBY_IP to attach"
	pg_wait_attached "$PG_PORT" 300 ||
		fail "the standby at $CUSTODY_STANDBY_IP never attached; the tokenize service would refuse to assign"
	pg_enable_sync custody "$PG_PORT"
	pg_wait_sync "$PG_PORT" 120 ||
		fail "the standby at $CUSTODY_STANDBY_IP attached but did not become synchronous"
else
	pg_create_primary custody "$PG_PORT" "$PG_REPL_PASS"
	pg_numa_interleave custody
	pg_move_datadir custody "${PG_DATA_ROOT:-/srv/pg}"
	pg_tls custody
	pg_takes custody
	pg_create_standby custody_standby "$PG_STANDBY_PORT" 127.0.0.1 "$PG_PORT" "$PG_REPL_PASS"
	pg_takes custody_standby
	pg_wait_attached "$PG_PORT" 120 || fail "the local standby never attached"
	pg_enable_sync custody "$PG_PORT"
	pg_wait_sync "$PG_PORT" || fail "the standby did not reach sync; the tokenize service would refuse to assign"
fi
# When Postgres was started again above, tokenize ended with it, and asks for the standby at each start. systemd tries that every five seconds, and the standby is
# in sync just now.
[ "$(systemctl is-active xogta-tok-tokenize.service 2>/dev/null)" != activating ] || systemctl restart xogta-tok-tokenize.service xogta-tok-gateway.service || true
# As in the keyring's role.
gate_files custody "$here/lib.sh"
if [ -n "$primary_at" ]; then gate_on custody "$here/lib.sh"
elif [ -z "${CUSTODY_STANDBY_IP:-}" ]; then gate_on custody_standby "$here/lib.sh"; fi
[ -n "$primary_at" ] || { vault_roles "$PG_PORT"; vault_settings "$PG_PORT" tokenization; }
[ -n "$primary_at" ] || pg_password_fits "$PG_PORT" tokenization tok_app "$PG_APP_PASS" || { PG_APP_PASS=$(rand_hex 24); write_secret_env /etc/xogta/custody-pg.env "PG_REPL_PASS=$PG_REPL_PASS" "PG_APP_PASS=$PG_APP_PASS"; }
[ -n "$primary_at" ] || { pg_app_role "$PG_PORT" tokenization tok_app "$PG_APP_PASS" postgres; pg_password_new "$PG_PORT" tok_app "$PG_APP_PASS" "$CONF/tokenize-dsn" "$CONF/vaultsvc-dsn"; }
# Before anything is written there. The services write once which vault this is and what k_index was. Until both are there their login may, and from then
# on it only reads them, during an install too. If that cannot be told, as in the tables of an earlier release, it is as before, and the end of the install sets it.
written=""; [ -n "$primary_at" ] || [ "$(vault_sql "$PG_PORT" tokenization "SELECT to_regclass('public.key_version') IS NOT NULL AND EXISTS (SELECT 1 FROM public.custody_vault) AND EXISTS (SELECT 1 FROM public.index_key_check WHERE generation = to_regclass('public.pan_index')::oid)" 2>/dev/null)" != t ] || written=keys
# shellcheck disable=SC2086 # no argument when it is empty
[ -n "$primary_at" ] || { keys_login_ends "$PG_PORT" && custody_rights "$PG_PORT" $written; } || fail "the rights of tok_app in custody's database could not be set (above). Run this again"
# Each of vaultsvc and tokenize opens its own pool from this DSN. Unset, pgx
# takes max(4, NumCPU). The rule is keyring's (its README, "Sizing the
# connection pool"): the pool must exceed the concurrent callers. Artio Custody runs
# its replication gate before a batch writes anything, so it never holds one
# connection while waiting for another the way keyring did; but one batch
# commits per partition in parallel and can hold several connections at once,
# so the 2x is kept as margin: 6 sources x XOGTA_CUSTODY_CONC 16 x 2 = 192,
# plus headroom, 256 per service. Two services make 512 on this cluster,
# inside lib.sh's max_connections of 1000. On 25 Sep two pools of 600 against
# max_connections=1200 refused even the operator, so the sum is what to watch.
CUSTODY_POOL_MAX_CONNS=${CUSTODY_POOL_MAX_CONNS:-256}
DSN="postgres://tok_app:$PG_APP_PASS@${primary_at:-localhost:$PG_PORT}/tokenization?sslmode=verify-full&sslrootcert=$TLS/ca.pem&pool_max_conns=$CUSTODY_POOL_MAX_CONNS"
# vaultsvc spent two thirds of its CPU in the garbage collector during a mint
# with no GOGC set (25 Sep, "vaultsvc was spending two thirds of its CPU
# collecting garbage"): GOGC=800 gave +56% mint rate for 5.4x less CPU.
# tokenize gets the same; artio-keyringd gets it in roles/keyring.
XOGTA_GOGC=${XOGTA_GOGC:-800}

step "schema and shards"
until_in_sync custody "$PG_PORT" "$CONF/vaultsvc-dsn" "a change of the tables"
# The schema is generated rather than shipped: the partition count is a
# deployment decision and the tables are written to match it.
# Only when the schema is absent. The generated SQL is plain CREATE TABLE, so
# applying it to a database that already has the tables stops the install with
# "relation \"pan_index\" already exists" — and everything after it, including
# the grants, never runs.
# The names in it have no schema. In public nobody but postgres makes anything (custody_rights).
schema_in() { su postgres -c "PGOPTIONS='-c search_path=public' psql -X -p $PG_PORT -d tokenization -q -v ON_ERROR_STOP=1"; }
if [ -n "$primary_at" ]; then
	say "the schema is the one of the database on $primary_at"
elif local_db "$PG_PORT" tokenization "SELECT 1 FROM pg_tables WHERE schemaname = 'public' AND tablename = 'pan_index'" | grep -q 1; then
	say "schema already present; leaving it alone"
else
	"$BIN/tok-schemagen" -partitions "$PARTITIONS" | schema_in >/dev/null
fi
# The three tables a database from an earlier release lacks; safe to apply again.
# They wait for whoever holds one of them, and every reveal waits behind them: five seconds, and then again.
if [ -z "$primary_at" ]; then
	st_log=$(mktemp) st_sql=$(mktemp) st_n=0
	{ echo "SET lock_timeout = '5s';" && "$BIN/tok-schemagen" -key-custody; } >"$st_sql" && grep -q '^CREATE TABLE' "$st_sql" || fail "tok-schemagen does not say which tables custody's database has to have"
	until schema_in <"$st_sql" >/dev/null 2>"$st_log"; do
		st_n=$((st_n + 1)); grep -q "lock timeout" "$st_log" && [ "$st_n" -lt 12 ] || { grep -v '^$' "$st_log" | tail -n 3 >&2; rm -f "$st_log"; fail "could not add the key custody tables to the database$([ "$st_n" -lt 12 ] || echo ": for two minutes somebody held one of them: $(custody_held "$PG_PORT"). What runs here goes on. Run this again when that has ended")"; }
		sleep 5
	done
	rm -f "$st_log" "$st_sql"
fi
custody_put() { printf '%s\n' "$2" | put_file "$CONF/$1" 0400 tok:tok; }
cus_db() {
	if [ -n "$primary_at" ]; then
		custody_put restore-dsn "$DSN"
		rc=0; vault_db "$CONF/restore-dsn" "$1" || rc=$?
		rm -f "$CONF/restore-dsn"
		return $rc
	fi
	vault_sql "$PG_PORT" tokenization "$1"
}
chown -R tok:tok "$STATE/shards" # an install that was killed can have left some that are root's
if [ ! -f "$STATE/shards/.initialised" ]; then
	as_owner_of "$STATE/shards" "$BIN/tok-shardinit" -dir "$STATE/shards" -partitions "$PARTITIONS" >/dev/null
	# New shards hold nothing, so the tokenize service has to read every row again
	# and not only those after what the old shards held.
	cus_db "UPDATE delta_watermark SET token_id = 0 WHERE token_id > 0" >/dev/null
	as_owner_of "$STATE/shards" touch "$STATE/shards/.initialised"
fi
say "schema for $PARTITIONS partitions, shard files laid out"

step "reveal"
# Authorised reads (artio-ingest ADR 0004): the gateway serves
# POST /v1/reveal/detokenize when estate.sh has given this host a reveal
# policy, the grants for this estate's reveal principal and the issuer whose
# workload tokens it trusts (Artio Orchestra's when the estate has one). The
# policy and the issuer's public keys only: the signing key is never here.
#
# The gateway resolves a reveal through vaultsvc's fetch, in batches of
# REVEAL_UPSTREAM_BATCH tokens, REVEAL_UPSTREAM_CONCURRENCY at once per
# request. Both are in custody-reveal.env, which the gateway's unit reads, so
# "estate.sh reveal-upstream" can change them without a reinstall. vaultsvc
# allows the gateway's principal fetches of up to REVEAL_FETCH_MAX tokens
# (section 13's row ceiling for that principal), so the batch is held under it.
# 4,096 is an engine's whole request in one fetch: on the rehearsal estate it
# detokenised 9% faster than the gateway's own default of 1,000, and 250 was
# 18% slower (docs/measurements/2026-12-19-reveal).
REVEAL_FETCH_MAX=${REVEAL_FETCH_MAX:-4096}
REVEAL_UPSTREAM_BATCH=${REVEAL_UPSTREAM_BATCH:-4096}
REVEAL_UPSTREAM_CONCURRENCY=${REVEAL_UPSTREAM_CONCURRENCY:-4}
[ "$REVEAL_UPSTREAM_BATCH" -le "$REVEAL_FETCH_MAX" ] ||
	fail "REVEAL_UPSTREAM_BATCH ($REVEAL_UPSTREAM_BATCH) exceeds REVEAL_FETCH_MAX ($REVEAL_FETCH_MAX), the gateway's ceiling at vaultsvc"
reveal_args=""
if [ -s /etc/xogta/reveal/policy-custody.json ]; then
	copy_file /etc/xogta/reveal/policy-custody.json "$CONF/reveal-policy.json" 0640 tok:tok
	copy_file /etc/xogta/reveal/jwks.json "$CONF/jwks.json" 0644 tok:tok
	write_secret_env /etc/xogta/custody-reveal.env \
		"REVEAL_UPSTREAM_BATCH=$REVEAL_UPSTREAM_BATCH" "REVEAL_UPSTREAM_CONCURRENCY=$REVEAL_UPSTREAM_CONCURRENCY"
	reveal_args="-reveal-policy $CONF/reveal-policy.json -reveal-audience ${REVEAL_AUDIENCE:-artio-custody} \\
  -reveal-upstream-batch \${REVEAL_UPSTREAM_BATCH} -reveal-upstream-concurrency \${REVEAL_UPSTREAM_CONCURRENCY}"
	say "reveal policy installed: audience ${REVEAL_AUDIENCE:-artio-custody}, upstream $REVEAL_UPSTREAM_BATCH x $REVEAL_UPSTREAM_CONCURRENCY"
else
	rm -f "$CONF/reveal-policy.json" "$CONF/jwks.json" /etc/xogta/custody-reveal.env
	say "no reveal policy for this host; /v1/reveal/detokenize stays off"
fi

step "principals"
# Credentials are generated here and the one a source system uses comes from
# estate.sh, so the same string is installed on the source box and nowhere else.
GATEWAY_VAULT_CRED=${GATEWAY_VAULT_CRED:-$(rand_hex 16)}
# The tokenize service's credential is kept once issued, in its file.
if [ -z "${TOKENIZE_STORE_CRED:-}" ] && [ -s "$CONF/tokenize-vault-credential" ]; then
	TOKENIZE_STORE_CRED=$(cat "$CONF/tokenize-vault-credential")
	case $TOKENIZE_STORE_CRED in *[!A-Za-z0-9]* ) TOKENIZE_STORE_CRED="" ;; esac # not one of the installer's
fi
TOKENIZE_STORE_CRED=${TOKENIZE_STORE_CRED:-$(rand_hex 16)}
custody_vault_principals "$TOKENIZE_STORE_CRED" "$GATEWAY_VAULT_CRED" "$REVEAL_FETCH_MAX" | put_file "$CONF/vault-principals.json" 0600 tok:tok
put_file "$CONF/gw-principals.json" 0600 tok:tok <<EOF
{
  "$CUSTODY_SOURCE_CREDENTIAL": {
    "name": "source-system", "capabilities": ["api:batch-tokenize", "api:tokenize", "api:lookup"],
    "max_rows": ${CUSTODY_SOURCE_MAX_ROWS:-1000000},
    "rate_per_second": ${CUSTODY_SOURCE_RATE:-2000000},
    "burst": ${CUSTODY_SOURCE_BURST:-4000000}
  }
}
EOF
put_file "$CONF/gw-upstream.json" 0600 tok:tok <<EOF
{ "tokenize": "unused", "vault": "$GATEWAY_VAULT_CRED" }
EOF
# Each credential lives in the one file the service that uses it reads: the
# gateway's in gw-upstream.json and vault-principals.json, the tokenize
# service's in its credential file.

step "services"
# Every credential a service reads is a file of its own in $CONF, mode 0400 and
# owned by tok, and each service is started with -require-secret-files, so a
# credential in a variable or on its command line is refused rather than
# read: a variable can be read back from /proc/<pid>/environ, and a command
# line by anyone who can list processes. The runtime environment file names
# the DSN files and holds nothing secret.
custody_put hmac-secret-id "$HMAC_SID"
custody_put vaultsvc-secret-id "$VAULT_SID"
custody_put tokenize-vault-credential "$TOKENIZE_STORE_CRED"
custody_put tokenize-dsn "$DSN"
custody_put vaultsvc-dsn "$DSN"
write_secret_env /etc/xogta/custody-runtime.env \
	"TOKENIZE_DSN_FILE=$CONF/tokenize-dsn" "VAULT_DSN_FILE=$CONF/vaultsvc-dsn" \
	"VAULT_ADDR=https://127.0.0.1:$VAULT_PORT" "VAULT_CACERT=$TLS/ca.pem" \
	"HMAC_RID=$HMAC_RID" "VAULT_RID=$VAULT_RID" \
	"HMAC_CUSTODY_ARGS=-vault-addr https://127.0.0.1:$VAULT_PORT -vault-ca-cert $TLS/ca.pem -vault-role-id $HMAC_RID -vault-secret-id-file $CONF/hmac-secret-id" \
	"VAULT_CUSTODY_ARGS=-vault-addr https://127.0.0.1:$VAULT_PORT -vault-ca-cert $TLS/ca.pem -vault-role-id $VAULT_RID -vault-secret-id-file $CONF/vaultsvc-secret-id"
# Where the two that hold a key get it from: HMAC_CUSTODY_ARGS and
# VAULT_CUSTODY_ARGS, this host's Vault above, or a KMS when key-custody.sh has
# written custody-kms.env, which is read after.

# Which versions of its key a service uses is written in its unit, from the first install on.
# Left out, hmacsvc serves the newest k_index in Vault. In a rotation that is one no card is
# indexed under yet, and a restart would give known cards a second token.
unit_flag() { sed -n "s/.* -$2 \([0-9a-z_,]*\).*/ -$2 \1/p" "/etc/systemd/system/xogta-tok-$1.service" 2>/dev/null | head -n 1; }
versions_of() { # the newest there is
	if [ -e "$KMS_STATE" ]; then set_versions "$1" | tail -n 1
	else vo_m=$(vault_says kv metadata get -format=json "secret/tokenization/$1") && printf '%s\n' "$vo_m" | jq -r .data.current_version; fi
}
hmac_args=$(unit_flag hmacsvc key-version)
if [ -n "${K_INDEX_VERSION:-}" ]; then
	# For a unit that names none. One that does was set by the last step of a rotation, and an
	# old line in the inventory would undo that.
	[ -z "$hmac_args" ] || [ "$hmac_args" = " -key-version $K_INDEX_VERSION" ] ||
		fail "xogta-tok-hmacsvc runs with$hmac_args, and the inventory has K_INDEX_VERSION=$K_INDEX_VERSION. Nothing was changed: the wrong one gives known cards a second token. If the unit is right, take that line out of the inventory. If the inventory is, change the unit"
	hmac_args=" -key-version $K_INDEX_VERSION"
fi
if [ -z "$hmac_args" ]; then
	in_use=$(versions_of k_index)
	# With one, that is it. With more, it is what the service has said at each of its starts.
	[ "$in_use" = 1 ] || in_use=$(journalctl -u xogta-tok-hmacsvc -o cat --no-pager 2>/dev/null | sed -n 's/.*primary_version[":= ]*\([0-9]*\).*/\1/p' | sort -u)
	case $in_use in "" | *[!0-9]* ) fail "Vault has more than one version of k_index, and the log of xogta-tok-hmacsvc does not say which one the cards are indexed under. Nothing was changed.
  It is the one that service used before a rotation, until \"rotate swap\", and the new one after that: primary_version in its log.
  Say which with K_INDEX_VERSION=<number> on this host's line in the inventory, and install again. A wrong one gives known cards a second token" ;; esac
	hmac_args=" -key-version $in_use"
fi
hmac_args="$hmac_args$(unit_flag hmacsvc dual-write-versions)"
# vaultsvc opens each card under the DEK it was sealed with, so it is given all of them.
vault_args=$(unit_flag vaultsvc dek-versions)
newest=$(versions_of dek)
case $newest in "" | *[!0-9]* ) fail "it cannot be told which versions of the DEK there are ('$newest'). Nothing was changed" ;; esac
if [ -z "$vault_args" ] && [ "$newest" != 1 ] && [ ! -e "$KMS_STATE" ]; then
	# Not one that was deleted: vaultsvc does not start without a version that it is told.
	it_says=$(vault_says kv metadata get -format=json secret/tokenization/dek)
	deks=$(printf '%s\n' "$it_says" | jq -r '.data.versions | to_entries[] | select((.value.destroyed or (.value.deletion_time // "") != "") | not) | .key' | sort -n | paste -sd, -)
	case $deks in "" | *[!0-9,]* ) fail "Vault does not say which versions of the DEK it has. Nothing was changed" ;; esac
	vault_args=" -dek-versions $deks"
fi
vault_args="$vault_args$(unit_flag vaultsvc current-dek)"
# On a key set it has every DEK there is, and custody-kms.env says which one new cards get.
[ ! -e "$KMS_STATE" ] || vault_args=""
tokenize_args="$(unit_flag tokenize dual-write-table)$(unit_flag tokenize dual-write-key-version)"
say "keys in use: hmacsvc$hmac_args; vaultsvc${vault_args:- -dek-versions 1}"

unit_new xogta-tok-hmacsvc.service <<EOF
[Unit]
Description=xogtatech custody HMAC service (k_index)
After=vault.service xogta-vault-unseal.service
$unseal_requires
# While whatever opens its key is down it exits, and is started again.
StartLimitIntervalSec=0

[Service]
Type=simple
User=tok
Group=tok
EnvironmentFile=/etc/xogta/custody-runtime.env
EnvironmentFile=-$KMS_STATE
# A power cut between a change of the key set and that set's rights.
ExecStartPre=-+/bin/sh $BIN/../role/key-custody.sh rights
RuntimeDirectory=tokenization
RuntimeDirectoryMode=0750
ExecStart=$BIN/tok-hmacsvc -socket $RUN/hmac.sock$hmac_args -require-secret-files \$HMAC_CUSTODY_ARGS
Restart=on-failure
RestartSec=5s
AmbientCapabilities=CAP_IPC_LOCK
CapabilityBoundingSet=CAP_IPC_LOCK
LimitMEMLOCK=infinity
LimitCORE=0
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$RUN
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
EOF

unit_new xogta-tok-vaultsvc.service <<EOF
[Unit]
Description=xogtatech custody vault service (DEK, sealed card numbers)
After=postgresql@$PG_VERSION-custody.service xogta-vault-unseal.service
$unseal_requires
StartLimitIntervalSec=0

[Service]
Type=simple
User=tok
Group=tok
EnvironmentFile=/etc/xogta/custody-runtime.env
EnvironmentFile=-$KMS_STATE
# A power cut between a change of the key set and that set's rights.
ExecStartPre=-+/bin/sh $BIN/../role/key-custody.sh rights
Environment=GOGC=$XOGTA_GOGC
# Its fetch audit lines are the record of who decrypted what; journald's
# default rate limit (10,000 lines in 30 s per service) would drop them
# under a bulk reveal, so it is off for the services that audit.
LogRateLimitIntervalSec=0
ExecStart=$BIN/tok-vaultsvc -addr 127.0.0.1:$VAULTSVC_PORT -admin-addr $THIS_BIND_IP:9465 \\
  -principals $CONF/vault-principals.json$vault_args \\
  -tls-cert $CONF/tls.crt -tls-key $CONF/tls.key -client-ca $CONF/ca.pem \\
  -require-secret-files \$VAULT_CUSTODY_ARGS
# Follow the database its DSN file names, with the DEK it holds: a failover must
# not need a restart (estate.sh promote).
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5s
# systemd takes an end by SIGHUP for a clean one and would leave it down.
RestartForceExitStatus=SIGHUP
AmbientCapabilities=CAP_IPC_LOCK
CapabilityBoundingSet=CAP_IPC_LOCK
LimitMEMLOCK=infinity
LimitCORE=0
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
EOF

unit_new xogta-tok-tokenize.service <<EOF
[Unit]
Description=xogtatech custody tokenize service
After=xogta-tok-vaultsvc.service xogta-tok-hmacsvc.service
Requires=xogta-tok-vaultsvc.service xogta-tok-hmacsvc.service
# It starts and stops with what it requires, which may be waiting for its key.
StartLimitIntervalSec=0

[Service]
Type=simple
User=tok
Group=tok
EnvironmentFile=/etc/xogta/custody-runtime.env
Environment=GOGC=$XOGTA_GOGC
ExecStart=$BIN/tok-tokenize -addr 127.0.0.1:$TOKENIZE_PORT -admin-addr $THIS_BIND_IP:9466 \\
  -hmac-socket $RUN/hmac.sock -shard-dir $STATE/shards -partitions $PARTITIONS$tokenize_args \\
  -tls-cert $CONF/tls.crt -tls-key $CONF/tls.key -client-ca $CONF/ca.pem \\
  -vault-endpoint https://127.0.0.1:$VAULTSVC_PORT \\
  -vault-ca $CONF/ca.pem -vault-client-cert $CONF/tls.crt -vault-client-key $CONF/tls.key \\
  -vault-credential-file $CONF/tokenize-vault-credential -require-secret-files
Restart=on-failure
RestartSec=5s
LimitCORE=0
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$STATE/shards $RUN
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
EOF

# The gateway takes no -require-secret-files: it has no such flag, and passing
# one would stop it at startup. It needs none, because it reads no credential
# from a variable or its command line at all: its principals and upstream
# credentials come only from the two files above, mode 0600 and owned by tok.
unit_new xogta-tok-gateway.service <<EOF
[Unit]
Description=xogtatech custody gateway (the only door off this host)
After=xogta-tok-tokenize.service
Requires=xogta-tok-tokenize.service
# It starts and stops with what it requires, which may be waiting for its key.
StartLimitIntervalSec=0

[Service]
Type=simple
User=tok
Group=tok
EnvironmentFile=/etc/xogta/custody-runtime.env
EnvironmentFile=-/etc/xogta/custody-reveal.env
# One reveal audit line per request, allowed or refused: none may be dropped.
LogRateLimitIntervalSec=0
ExecStart=$BIN/tok-gateway -addr $THIS_BIND_IP:$GATEWAY_PORT -admin-addr $THIS_BIND_IP:9464 \\
  -tls-cert $CONF/tls.crt -tls-key $CONF/tls.key -client-ca $CONF/ca.pem \\
  -principals $CONF/gw-principals.json -upstream-credentials $CONF/gw-upstream.json \\
  -tokenize-upstream https://127.0.0.1:$TOKENIZE_PORT \\
  -vault-upstream https://127.0.0.1:$VAULTSVC_PORT \\
  -upstream-ca $CONF/ca.pem -upstream-client-cert $CONF/tls.crt -upstream-client-key $CONF/tls.key ${reveal_args:+\\
  $reveal_args}
Restart=on-failure
RestartSec=5s
LimitCORE=0
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
RestrictAddressFamilies=AF_INET AF_INET6

[Install]
WantedBy=multi-user.target
EOF

# Before the vault opens: nothing after that installs a package or moves what it needs.
step "metrics"
metrics_node
metrics_postgres "postgresql://tok_app:$PG_APP_PASS@localhost:$PG_PORT/tokenization?sslmode=verify-full&sslrootcert=$TLS/ca.pem"

step "firewall"
fw_apply "$TRANSPORT" "$PRIVATE_CIDR" "${SSH_PORT:-22}" "$MESH_PORT"

# Cards from before this release, or from a dump, have no record of the k_index they were
# indexed under, and tokenize refuses them until there is one. It is made here, by comparing
# the key that hmacsvc is going to serve with cards: with the right key this goes through by
# itself, and with another the install ends here. It opens the DEK, as vaultsvc does, and has
# no k_index. All of that is before the units are switched, with a hmacsvc of this release on a
# socket of its own: what runs here goes on meanwhile, and a power cut finds either the old
# services, or new ones that start.
unproved=$(vault_db "$CONF/vaultsvc-dsn" "SELECT EXISTS (SELECT 1 FROM pan_index) AND NOT EXISTS (SELECT 1 FROM index_key_check WHERE generation = 'pan_index'::regclass::oid)") || unproved=""
case $unproved in t | f ) ;; * ) fail "the database did not say whether k_index is proved for the cards that are here. What runs here was left as it is; run this again" ;; esac
if [ "$unproved" = t ]; then
	step "k_index"
	mkdir -p /run/systemd/system
	sed -e "s#-socket $RUN/hmac.sock#-socket $prove_run/hmac.sock#" -e 's/^RuntimeDirectory=tokenization$/&-prove/' -e "s#^ReadWritePaths=.*#ReadWritePaths=$prove_run#" -e 's/^Restart=.*/RuntimeMaxSec=1h/' -e '/^\[Install\]/,$d' \
		/etc/systemd/system/xogta-tok-hmacsvc.service.new | put_file "$prove_unit" 0644
	systemctl daemon-reload; systemctl restart xogta-tok-prove.service || true
	n=0; until [ -S "$prove_run/hmac.sock" ]; do n=$((n + 1)); [ "$n" -lt 60 ] || { journalctl -u xogta-tok-prove -n 20 --no-pager || true; fail "the hmacsvc of this release did not start. What runs here was left as it is"; }; sleep 1; done
	prove_as=/etc/xogta/custody-runtime.env; [ ! -e "$KMS_STATE" ] || prove_as=$KMS_STATE
	# shellcheck disable=SC2046,SC2086 # flags, one to a word
	k_index_proved() (unset VAULT_TOKEN; run_as tok "$BIN/tok-rotate" prove -hmac-socket "$prove_run/hmac.sock" -dsn-file "$CONF/vaultsvc-dsn" -partitions "$PARTITIONS" \
		$(printf '%s' "$vault_args $(sed -n "s/^VAULT_CUSTODY_ARGS='\(.*\)'\$/\1/p" "$prove_as")" | sed 's/ -current-dek [0-9]*//'))
	prove_log=$(mktemp) prove_n=0
	while :; do
		until_in_sync custody "$PG_PORT" "$CONF/vaultsvc-dsn" "the record that k_index was compared"
		say "comparing k_index with the cards that are here"
		prove_rc=0; k_index_proved >"$prove_log" 2>&1 || prove_rc=$?
		cat "$prove_log"
		# Cut again since it was asked.
		[ "$prove_rc" != 0 ] && [ "$prove_n" -lt 5 ] && grep -q "synchronous replication is not being enforced" "$prove_log" || break
		prove_n=$((prove_n + 1)); sleep 2
	done
	if [ "$prove_rc" != 0 ]; then
		grep -q "is not the k_index the index was built with" "$prove_log" ||
			fail "k_index could not be compared with the cards that are here (above). That says nothing about the key. No card was given a token, and what runs here was left as it is. Run this again"
		fail "k_index is not the one these cards are indexed under (above). No card was given a token, and what runs here was left as it is. If hmacsvc serves another version, set K_INDEX_VERSION=<number> on this host's line in the inventory and install again"
	fi
	rm -f "$prove_log"
	prove_ends
fi

step "open"
# tokenize does not start without it.
until_in_sync custody "$PG_PORT" "$CONF/vaultsvc-dsn" "custody's start"
units_in xogta-tok-hmacsvc.service xogta-tok-vaultsvc.service xogta-tok-tokenize.service xogta-tok-gateway.service
vault_opens custody
systemctl restart xogta-vault-unseal.service
systemctl restart xogta-tok-hmacsvc.service
# tokenize requires vaultsvc, and the gateway tokenize: so with the first of these systemd stops all three and starts them in their order, and no gateway
# of an earlier release asks a vaultsvc of this one.
for s in vaultsvc tokenize gateway; do
	systemctl restart "xogta-tok-$s.service"
	sleep 2
done

step "ready"
# tokenize asks once whether the standby is in sync, and ends when not. systemd tries again after five seconds, and in an install the standby is there and
# gone within less. So it is started again as soon as that is in sync.
tokenize_comes() {
	tc_n=0
	until [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://$THIS_BIND_IP:9466/ready" 2>/dev/null)" = 200 ] || [ "$tc_n" -ge 60 ]; do
		tc_n=$((tc_n + 1))
		if [ "$(systemctl is-active xogta-tok-tokenize.service)" = activating ] && (SYNC_WAIT=0 until_in_sync custody "$PG_PORT" "$CONF/vaultsvc-dsn" "tokenize") >/dev/null 2>&1; then
			systemctl restart xogta-tok-tokenize.service xogta-tok-gateway.service
		fi
		sleep 1
	done
}
tokenize_comes
for probe in 9464:gateway 9465:vaultsvc 9466:tokenize; do
	port=${probe%%:*} name=${probe#*:}
	wait_http "http://$THIS_BIND_IP:$port/ready" 60 ||
		{ journalctl -u "xogta-tok-$name.service" -n 20 --no-pager || true; fail "$name did not become ready"; }
	say "$name ready"
done
if [ -z "$primary_at" ]; then
	custody_rights "$PG_PORT" keys || fail "the rights of tok_app in custody's database could not be set (above). Run this again"
	pg_prewarm_all "$PG_PORT" tokenization
fi
if [ ! -e "$KMS_STATE" ]; then warn "k_index and the DEK are in this host's Vault, /var/lib/vault, and nowhere else. If they are lost, no token can be opened again. Copy that directory, and the unseal key estate.sh keeps, to where you keep such keys (docs/ESTATE.md, \"What each host generates for itself\")"; fi
[ ! -e "$KMS_STATE" ] || say_old_sets
say "done: custody. Gateway on https://$THIS_BIND_IP:$GATEWAY_PORT (client certificate required)"
