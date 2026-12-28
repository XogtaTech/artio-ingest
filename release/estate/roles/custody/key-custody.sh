#!/bin/sh
# This host's k_index and DEK: from its Vault's KV into a KMS, and how they are kept.
# Run by "estate.sh key-custody custody ...", as root on the host.
#
#   key-custody.sh move     make the vault's key set from every version of both keys,
#                           restart hmacsvc and vaultsvc on it, and go back to the KV
#                           if they do not come up
#   key-custody.sh request switch|retire   print the request for the approver
#   key-custody.sh switch   move to the KMS that was lent, with its approval, restart, and
#                           go back if the vault does not come up
#   key-custody.sh retire   give up the previous KMS, with its approval
#   key-custody.sh back     go back: to the previous KMS while there is one, or else to the
#                           KV, before forget
#   key-custody.sh add <kind>   make a new key, which "use" then puts in use
#   key-custody.sh use      restart on the newest keys
#   key-custody.sh rewrap   wrap every key again
#   key-custody.sh remove <kind>.<version>   take out a key that no row needs
#   key-custody.sh kms current|previous   the name of that KMS
#   key-custody.sh left     none, when forget has run to its end and has nothing to destroy, or some
#   key-custody.sh took     how many seconds the last restart took
#   key-custody.sh reseal <who>   seal every card under the DEK in use, while custody serves
#   key-custody.sh rotate <phase> <flag>...   artio-custody's rotate, on the key set
#   key-custody.sh check    open every key now, and what the running services made of them
#   key-custody.sh asked    the same, but no more than once in an hour
#   key-custody.sh forget <digest>   check, compare every key with the KV's, and then
#                           destroy every version of both in the KV; <digest> is that of
#                           the copy kept elsewhere
#   key-custody.sh identity [previous]   take renewed logins, once they open the keys
#   key-custody.sh tidy [<set>]   remove what earlier changes left, once the set in use is shown to have the
#                           same keys; <set> is one whose KMS is lost for good, by a person's word
#   key-custody.sh digest   the digest of what a copy must hold
#   key-custody.sh copy     what a lost host needs back, as a tar on stdout: never a
#                           key in the clear, nor what logs in to the KMS
#   key-custody.sh id       which vault this is
#   key-custody.sh state    how the keys are kept, for estate.sh status
#
# What logs in to the KMS, and the custodian's login, which may wrap, is lent by
# estate.sh in /run/xogta/key-custody-<vault> (memory) for one command. move and forget read the
# KV, which no identity on the estate may do for both keys: the installer's AppRole, which
# only the operator keeps, comes on stdin (role_id, then secret_id) and makes one for that
# moment. No key is printed or written in the clear.
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is copied beside this script in the role archive
. "$here/lib.sh"
need_root
# shellcheck disable=SC1091 # written on the host by estate.sh push
. /etc/xogta/estate.conf
# shellcheck disable=SC2034 # read by lib.sh
VAULT=custody ACCOUNT=tok KINDS="k_index dek" CHECK_APART=yes
CONF=/etc/xogta/custody
KEYS=$CONF/kms
KMS_STATE=/etc/xogta/custody-kms.env
BIN=/opt/xogta/custody/current/bin
UNITS=/etc/systemd/system
READER=/run/xogta/kv-reader

runtime() { sed -n "s/^$1='\(.*\)'\$/\1/p" /etc/xogta/custody-runtime.env; }
DSN=$CONF/vaultsvc-dsn # what the services log in to the database with
key_set() { ks_c=$1; shift; "$BIN/tok-keys" set "$ks_c" -base "$KEYS" -dsn-file "$(root_dsn)" "$@"; }
# root_dsn: of the login of database_login, or a copy of the services'.
root_dsn() { if [ "$DSN" = "$CONF/vaultsvc-dsn" ]; then dsn_for_root "$DSN"; else echo "$DSN"; fi; }
on_kms() { [ -e "$KMS_STATE" ] || fail "custody's keys are in its Vault's KV"; }

# database_login: a login of its own for what may retire a key's version or change the
# index, as $DSN. The services' has no right to. It owns what the tables' owner owns and is
# no superuser, and it exists for one command: the password goes when that ends, and is
# good for 12 hours if this host does not live to see it.
database_login() {
	dl_port=$(dsn_clean "$CONF/vaultsvc-dsn" | sed -n 's#.*@localhost:\([0-9]*\)/.*#\1#p')
	[ -n "$dl_port" ] || fail "custody's database is on another host. Bring it back to this one first (estate.sh promote custody): this needs a login that is made on the database's own host"
	# It has the rights of postgres, so nobody else's code may be where it writes.
	vault_roles "$dl_port"
	keys_login_ends "$dl_port" || fail "whether the login of an earlier command is still good in custody's database could not be told, or it could not be taken away"
	custody_rights "$dl_port" keys || fail "the rights of tok_app in custody's database could not be set (above)"
	dl_pass=$(rand_hex 24); dl_scram=$(pg_scram "$dl_pass") || exit 1
	trap 'database_logout; unlend' EXIT
	trap 'exit 130' INT TERM HUP
	local_db "$dl_port" postgres "DO \$\$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'tok_keys') THEN CREATE ROLE tok_keys NOLOGIN; END IF; END \$\$;
GRANT postgres TO tok_keys WITH INHERIT TRUE, SET FALSE;
GRANT pg_read_all_stats TO tok_keys;
ALTER ROLE tok_keys SET search_path = public, pg_temp;
SELECT format('ALTER ROLE tok_keys LOGIN PASSWORD %L VALID UNTIL %L', '$dl_scram', now() + interval '12 hours') \\gexec
" >/dev/null || fail "could not make the login that this needs in custody's database"
	DSN=/run/xogta/database-login
	(umask 077; mkdir -p /run/xogta; dsn_with "$(dsn_clean "$CONF/vaultsvc-dsn")" tok_keys "$dl_pass" >"$DSN")
	unset dl_pass
}
database_logout() {
	rm -f /run/xogta/database-login
	keys_login_off "$dl_port" ||
		warn "the login tok_keys may still be good for some hours in custody's database. As postgres: ALTER ROLE tok_keys NOLOGIN"
}

# pin_dek <version>: the DEK that new cards are sealed under, for vaultsvc's next start.
pin_dek() { write_secret_env "$KMS_STATE" "HMAC_CUSTODY_ARGS=-key-set $KEYS/active/current" "VAULT_CUSTODY_ARGS=-key-set $KEYS/active/current -current-dek $1"; }
pinned_dek() { sed -n 's/.* -current-dek \([0-9]*\).*/\1/p' "$KMS_STATE"; }

# kv <vault argument>...: the versions of a key, which each service may read of its own.
kv() {
	case $* in *k_index* ) kv_as=hmac rid=$(runtime HMAC_RID) ;; * ) kv_as=vaultsvc rid=$(runtime VAULT_RID) ;; esac
	(
		VAULT_ADDR=$(runtime VAULT_ADDR) VAULT_CACERT=$(runtime VAULT_CACERT)
		export VAULT_ADDR VAULT_CACERT
		VAULT_TOKEN=$(vault write -field=token auth/approle/login role_id="$rid" secret_id=- <"$CONF/$kv_as-secret-id") || exit 1
		export VAULT_TOKEN
		# stdin is for installer, which reads it later.
		rc=0; vault "$@" </dev/null || rc=$?
		vault token revoke -self </dev/null >/dev/null 2>&1 || true
		exit $rc
	)
}
# kv_versions <key> <live|soft-deleted>: a destroyed version is gone, and a
# soft-deleted one can be brought back, so it is still a key.
kv_versions() {
	meta=$(kv kv metadata get -format=json "secret/tokenization/$1") || return 1
	case $2 in live ) want='== ""' ;; * ) want='!= ""' ;; esac
	found=$(printf '%s' "$meta" | jq -r "(.data.versions // {}) | to_entries[] | select((.value.destroyed | not) and .value.deletion_time $want) | .key") || return 1
	[ -n "$found" ] || return 0
	# Numbers, each on its line: they go into a unit and into flags.
	! printf '%s\n' "$found" | grep -qvxE '[0-9]{1,9}' || return 1
	printf '%s\n' "$found" | sort -n
}
plain_has() {
	case $1 in k_index | dek ) kv_versions "$1" live 2>/dev/null | grep -qx "$2" ;; * ) return 1 ;; esac
}
# no_soft_deleted: nothing here decides for the operator what those are.
no_soft_deleted() {
	for key in k_index dek; do
		soft=$(kv_versions "$key" soft-deleted) || fail "could not read the versions of $key from the KV"
		[ -z "$soft" ] || fail "$key v$(printf '%s' "$soft" | tr '\n' ' ')is deleted in the KV and can be brought back, so it is still a key.
  Bring it back (vault kv undelete -versions=N secret/tokenization/$key), or destroy it if no row or backup needs it (vault kv destroy)"
	done
}

# installer: logs in with the AppRole on stdin, as $INSTALLER.
installer() {
	IFS= read -r role_id || true
	IFS= read -r secret_id || true
	[ -n "${role_id:-}" ] && [ -n "${secret_id:-}" ] || fail "no installer credential on stdin"
	VAULT_ADDR=$(runtime VAULT_ADDR) VAULT_CACERT=$(runtime VAULT_CACERT)
	export VAULT_ADDR VAULT_CACERT
	INSTALLER=$(printf '%s' "$secret_id" | vault write -field=token auth/approle/login role_id="$role_id" secret_id=-) ||
		fail "the installer's AppRole was refused by Vault"
	unset secret_id
}
# for_a_moment <name> <policy>: a role with that policy, whose logins live five minutes.
# Prints its role_id; its secret_id goes to stdout after it.
for_a_moment() {
	printf '%s\n' "$2" | VAULT_TOKEN=$INSTALLER vault policy write "$1" - >/dev/null &&
		VAULT_TOKEN=$INSTALLER vault write "auth/approle/role/$1" token_policies="$1" token_ttl=5m token_max_ttl=5m \
			secret_id_ttl=5m secret_id_num_uses=2 >/dev/null &&
		VAULT_TOKEN=$INSTALLER vault read -field=role_id "auth/approle/role/$1/role-id" && echo &&
		VAULT_TOKEN=$INSTALLER vault write -f -field=secret_id "auth/approle/role/$1/secret-id"
}
no_more() { VAULT_TOKEN=$INSTALLER vault policy write "$1" - >/dev/null 2>&1 <<EOP || true
# allows nothing
EOP
}
# reader: a login that may read both keys, for tok-keys, in $READER; and -from for each
# version there is, in $FROM.
reader() {
	no_soft_deleted
	FROM=""
	for key in k_index dek; do
		live=$(kv_versions "$key" live) && [ -n "$live" ] || fail "the KV holds no version of $key"
		for v in $live; do FROM="$FROM -from $key.$v"; done
	done
	got=$(for_a_moment tok-reader 'path "secret/data/tokenization/k_index" { capabilities = ["read"] }
path "secret/data/tokenization/dek" { capabilities = ["read"] }') || fail "could not make a login that reads both keys"
	rid=$(printf '%s\n' "$got" | head -n 1); is_word "$rid" || fail "Vault did not say which login reads both keys"
	(umask 077; printf '%s\n' "$got" | tail -n 1 >"$READER")
	FROM="$FROM -from-vault-addr $VAULT_ADDR -from-vault-ca-cert $VAULT_CACERT -from-vault-role-id $rid -from-vault-secret-id-file $READER"
}

unit_says() { sed -n "s/.* -$1 \([0-9,]*\).*/\1/p" "$UNITS/xogta-tok-vaultsvc.service" | head -n 1; }
services_up() { took restarted; }
restarted() {
	for u in hmacsvc vaultsvc tokenize gateway; do systemctl restart "xogta-tok-$u.service" || return 1; done
	for port in 9465 9466 9464; do comes_up "http://$THIS_BIND_IP:$port/ready" 120 xogta-tok-hmacsvc.service xogta-tok-vaultsvc.service || return 1; done
}

# started: what the running services made of their keys when they started.
started() {
	dek=$(unit_log xogta-tok-vaultsvc.service | grep '"msg":"key check' || true)
	idx=$(unit_log xogta-tok-tokenize.service | grep '"msg":"key check' || true)
	[ -n "$dek" ] && [ -n "$idx" ] || { warn "the running services made no check of their keys"; return 1; }
	printf '%s\n' "$dek" | sed 's/.*"msg":"\([^";]*\)[^"]*".*"version":\([0-9]*\).*"rows_opened":\([0-9]*\).*/  dek v\2: \1 (\3 opened)/'
	printf '%s\n' "$idx" | sed 's/.*"version":\([0-9]*\).*"index":"\([^"]*\)".*"result":"\([^"]*\)".*/  k_index v\1: \2 \3/'
	! printf '%s\n%s\n' "$dek" "$idx" | grep -q 'NOT CHECKED\|opens SOME' || return 1
	# shellcheck disable=SC2046 # one key to a word
	all_in_set $(printf '%s\n' "$dek" | sed 's/.*"version":\([0-9]*\).*/dek.\1/') $(printf '%s\n' "$idx" | sed 's/.*"version":\([0-9]*\).*/k_index.\1/')
}

# match: tok-keys opens every key in the set now, compares it with the KV's, and asks the
# database whether anything is under a key that neither has. It reads every row, which
# takes minutes on a large vault.
match() {
	mlog=$(mktemp)
	# shellcheck disable=SC2086 # one flag to a word
	if proved=$("$BIN/tok-keys" match -key-set "$KEYS/active/current" -dsn-file "$(dsn_for_root "$CONF/vaultsvc-dsn")" $FROM 2>"$mlog"); then
		printf '%s\n' "$proved" | sed 's/^/  /'; rm -f "$mlog"
	else why "$mlog"; rm -f "$mlog"; return 1; fi
}

back() {
	[ ! -e "$KMS_STATE" ] || mv -f "$KMS_STATE" "$KMS_STATE.undone"
	sync /etc/xogta
	for u in hmacsvc vaultsvc; do
		grep -q '^Requires=xogta-vault-unseal.service$' "$UNITS/xogta-tok-$u.service" ||
			edit_file "$UNITS/xogta-tok-$u.service" '/^After=.*xogta-vault-unseal.service/a Requires=xogta-vault-unseal.service'
	done
	# In the KV vaultsvc holds the newest alone unless its unit names the others.
	deks=$(kv_versions dek live | paste -sd, -)
	case $deks in *,* )
		grep -q -- ' -dek-versions ' "$UNITS/xogta-tok-vaultsvc.service" || {
			edit_file "$UNITS/xogta-tok-vaultsvc.service" "s/ \\\\\$VAULT_CUSTODY_ARGS/ -dek-versions $deks$(sed -n 's/.*\( -current-dek [0-9]*\).*/\1/p' "$KMS_STATE.undone" 2>/dev/null)&/"
		} ;;
	esac
	systemctl daemon-reload
	if ! services_up; then
		for u in hmacsvc vaultsvc tokenize gateway; do
			say "xogta-tok-$u: $(systemctl show "xogta-tok-$u.service" -p ActiveState,Result --value | xargs)"
			unit_log "xogta-tok-$u.service" | tail -n 5 >&2
		done
		fail "custody did not come back on its Vault either"
	fi
	say "custody is back on the keys in its Vault"
}

case ${1:-} in move | request | switch | retire | add | use | rewrap | remove | rotate | reseal | back | forget | identity | tidy ) has_lock ;; esac
case ${1:-} in state | kms | took | digest | id | copy | rights ) ;; * ) [ "${1:-}" = identity ] || kms_known; roots_own "$CONF" "$ACCOUNT"; [ "${1:-}" = identity ] || set_rights; dsn_readable "$CONF/vaultsvc-dsn" custody ;; esac
# These write to the database which keys there are, and what is under them.
case ${1:-} in move | add | remove | reseal | rotate )
	# shellcheck disable=SC2034 # read by until_in_sync in lib.sh
	primary_at=$(db_elsewhere "$CONF/vaultsvc-dsn"); until_in_sync custody "${CUSTODY_PG_PORT:-5432}" "$CONF/vaultsvc-dsn" "key-custody $1" ;;
esac
case ${1:-} in
move )
	# Whatever happens to the operator's side of this. Until the services run on the set,
	# what is made here is beside what they use, and goes when this ends.
	finished=no INSTALLER=""
	trap 'unlend; rm -f /run/xogta/kv-reader; [ -z "$INSTALLER" ] || { no_more tok-reader; VAULT_TOKEN=$INSTALLER vault token revoke -self >/dev/null 2>&1 || true; }
		[ "$finished" = yes ] || [ -e "$KMS_STATE" ] || (clear_sets) || true; rm -f "$KMS_STATE.undone"' EXIT
	trap 'exit 130' INT TERM HUP
	[ ! -e "$KMS_STATE" ] || fail "custody's keys are in a KMS already ($(kms_name_of current))"
	grep -q VAULT_CUSTODY_ARGS "$UNITS/xogta-tok-vaultsvc.service" && grep -q -- ' -key-version ' "$UNITS/xogta-tok-hmacsvc.service" ||
		fail "this host's custody was installed by an earlier release; install this one first"
	id=$(vault_db "$CONF/vaultsvc-dsn" "SELECT vault_id FROM custody_vault")
	[ -n "$id" ] || fail "could not read this vault's id"
	clear_sets # what an earlier try left when its host went down under it
	installer
	reader
	name=$(kms_conf NAME)
	step "make the key set of vault $id, in $name"
	install -d -o root -g tok -m 0750 "$KEYS"
	# shellcheck disable=SC2086 # one flag to a word
	with_target change_set init -vault-id "$id" $FROM -custodian "$(lent)/to/custodian" ||
		fail "no key set was made (above); custody was not touched and stays on the KV"
	match || fail "the services cannot open every key in the set, or one is not the KV's, or a card needs another (above); custody was not touched and stays on the KV"
	# The DEK that new cards are sealed under stays the one it is, also when a rotation has only
	# begun: the one that vaultsvc's unit names, or the newest that it loads.
	in_use=$(unit_says current-dek)
	[ -n "$in_use" ] || in_use=$(unit_says dek-versions | tr ',' '\n' | sort -n | tail -n 1)
	[ -n "$in_use" ] || in_use=$(printf '%s\n' $FROM | sed -n 's/^dek\.//p' | sort -n | tail -n 1)
	case $in_use in "" | *[!0-9]* ) fail "it cannot be told which DEK new cards are sealed under ('$in_use'); custody was not touched and stays on the KV" ;; esac
	[ -s "$KEYS/active/current/dek.$in_use" ] || fail "new cards are sealed under dek.$in_use, and the KV does not have it; custody was not touched and stays on the KV"
	sync
	pin_dek "$in_use"
	step "restart on it"
	# They no longer wait for this host's Vault to be unsealed, and a set has every DEK.
	for u in hmacsvc vaultsvc; do edit_file "$UNITS/xogta-tok-$u.service" '/^Requires=xogta-vault-unseal.service$/d; s/ -dek-versions [0-9,]*//; s/ -current-dek [0-9]*//'; done
	systemctl daemon-reload
	if ! services_up; then
		for u in hmacsvc vaultsvc tokenize; do unit_log "xogta-tok-$u.service" | tail -n 8 >&2; done
		step "they did not come up: go back to the KV"
		back
		exit 1
	fi
	finished=yes
	tidy_sets || true
	started && check_set || warn "keep the keys in the KV: one could not be checked"
	say "k_index and the DEK are opened by $name; the KV still holds them" ;;
request )
	on_kms
	trap unlend EXIT
	the_request "${2:-}" ;;
switch )
	on_kms
	trap unlend EXIT
	trap 'exit 130' INT TERM HUP
	set_switch ;;
retire )
	on_kms
	trap unlend EXIT
	gone=$(kms_name_of previous)
	change_set retire -approval "$(lent)/to/approval" || fail "nothing was retired (above)"
	tidy_sets || true
	say "${gone:-the previous KMS} is given up: the vault does not go back to it, and nothing here logs in to it. Revoke the vault's logins there" ;;
add | rewrap )
	on_kms
	trap unlend EXIT
	trap 'exit 130' INT TERM HUP
	what=$1 kind=${2:-}
	set -- "$what" -custodian "$(lent)/to/custodian"
	[ ! -d "$(lent)/previous/custodian" ] || set -- "$@" -previous-custodian "$(lent)/previous/custodian"
	[ "$what" != add ] || set -- "$@" -kind "$kind"
	change_set "$@" || fail "$VAULT is as it was (above)"
	[ "$what" != rewrap ] || tidy_sets || true
	[ "$what" != add ] || say "made: $kind.$(set_versions "$kind" | tail -n 1). It is not in use yet" ;;
use )
	# A new DEK is in use from here on. A new k_index is when hmacsvc's unit says so, a step
	# of the rotation.
	on_kms
	pin_dek "$(set_versions dek | tail -n 1)"
	services_up || fail "custody did not come up on its newest keys (above)"
	tidy_sets || true
	started || fail "a key was not proved by the rows" ;;
remove )
	on_kms
	[ -n "$(pinned_dek)" ] || fail "$KMS_STATE does not say which DEK new cards get. Nothing was removed"
	[ "${2:-}" != "dek.$(pinned_dek)" ] || fail "new cards are sealed under $2. Add another DEK first, which takes its place (estate.sh key-custody custody add dek)"
	database_login
	change_set remove -key "${2:-}" || fail "$VAULT is as it was (above)"
	# Until they are started again they have the key that goes.
	services_up || fail "custody did not come up without $2 (above). The key set it had is still in $KEYS"
	tidy_sets || true ;;
reseal )
	on_kms
	[ -n "$(pinned_dek)" ] || fail "$KMS_STATE does not say which DEK new cards get"
	step "seal every card under dek.$(pinned_dek)"
	run_as tok "$BIN/tok-vaultsvc" -key-set "$KEYS/active/current" -current-dek "$(pinned_dek)" -require-secret-files -dsn-file "$CONF/vaultsvc-dsn" \
		-rotate-dek -rotate-operator "${2:?who}" || fail "cards remain under an older DEK (above). Run this again: it goes on from there" ;;
rotate )
	on_kms
	[ -n "${2:-}" ] || fail "which phase of the rotation? They are in artio-custody's README"
	shift
	database_login
	"$BIN/tok-rotate" "$@" -key-set "$KEYS/active/current" -dsn-file "$DSN" -partitions "${PARTITIONS:-64}" ;;
back )
	on_kms
	if [ -d "$KEYS/active/previous" ]; then set_back; exit 0; fi
	[ ! -e "$KEYS/forgotten" ] || fail "both keys were destroyed in the KV (forget); there is nothing to go back to"
	all_in_set || fail "what the key set holds could not be read, so it cannot be told whether the KV has it all"
	for key in k_index dek; do
		live=$(kv_versions "$key" live 2>/dev/null) && [ -n "$live" ] || fail "the KV no longer holds $key; there is nothing to go back to"
		# A key made since the move is only here.
		for v in $(set_versions "$key"); do
			printf '%s\n' "$live" | grep -qx "$v" || fail "$key v$v is in the key set and not in the KV: going back would be to an older key"
		done
	done
	back
	# The services checked the KV's keys against rows, so what opens the others goes.
	started || { warn "a key was not proved by the rows: the key set stays here"; exit 0; }
	clear_sets
	rm -f "$KMS_STATE.undone"
	say "removed from this host: the key set, and what logs in to the KMS. Revoke those logins in the KMS" ;;
check | asked )
	[ "$1" = check ] || [ -e "$KMS_STATE" ] || exit 0
	on_kms
	wait_http "http://$THIS_BIND_IP:9464/ready" 5 || fail "custody is not ready"
	if [ "$1" = asked ]; then ck=0; check_set recently || ck=$?; say_old_sets; exit "$ck"; fi
	started || exit 1
	check_set ;;
forget )
	[ -e "$KMS_STATE" ] || fail "custody's keys are in its Vault's KV: deleting them would destroy the vault"
	[ ! -e "$KEYS/forgotten" ] || { say "both keys were destroyed in the KV before, on $(cat "$KEYS/forgotten")"; exit 0; }
	mine=$(set_digest) && [ "${#mine}" = 64 ] && [ "${2:-}" = "$mine" ] || fail "the copy kept elsewhere is not of the key set as it is here; the KV keeps both"
	wait_http "http://$THIS_BIND_IP:9464/ready" 5 || fail "custody is not ready"
	started && check_set || fail "a key was not checked; the KV keeps both"
	INSTALLER=""
	trap 'rm -f /run/xogta/kv-reader; [ -z "$INSTALLER" ] || { no_more tok-reader; no_more tok-forget; VAULT_TOKEN=$INSTALLER vault token revoke -self >/dev/null 2>&1 || true; }' EXIT
	trap 'exit 130' INT TERM HUP
	installer
	if [ ! -e "$KEYS/forgetting" ]; then
		# The last thing before the keys go: every version, opened and compared now.
		reader
		match || fail "the keys in the set are not proved to be the KV's; the KV keeps both"
		{ date -u +%Y-%m-%dT%H:%MZ; for v in $FROM; do case $v in k_index.* | dek.* ) echo "$v" ;; esac; done; } | put_file "$KEYS/forgetting" 0600
	fi
	may='path "secret/metadata/tokenization/k_index" { capabilities = ["read", "create", "update"] }
path "secret/metadata/tokenization/dek" { capabilities = ["read", "create", "update"] }
path "secret/destroy/tokenization/k_index" { capabilities = ["update"] }
path "secret/destroy/tokenization/dek" { capabilities = ["update"] }'
	got=$(for_a_moment tok-forget "$may") || fail "could not make a login that may destroy the two keys"
	VAULT_TOKEN=$(printf '%s' "$got" | tail -n 1 | vault write -field=token auth/approle/login role_id="$(printf '%s\n' "$got" | head -n 1)" secret_id=-)
	export VAULT_TOKEN
	# Every version goes, and the entry that says there were some stays: an install of 1.0.0.103
	# takes a KV without it for a new vault, and makes keys that would give known cards a second
	# token. It writes without naming a version, too, which cas-required makes Vault refuse.
	for key in k_index dek; do
		vault kv metadata put -cas-required=true "secret/tokenization/$key" >/dev/null || fail "$key could not be marked in the KV; nothing of it was destroyed. Run this again"
		# One that somebody deleted since it was compared can be brought back, so it goes as well.
		live=$(kv_versions "$key" live) && soft=$(kv_versions "$key" soft-deleted) || fail "could not read the versions of $key from the KV"
		live=$(printf '%s\n' "$live" "$soft" | grep . || true)
		for v in $live; do # one that came since is not proved to be in the set. A release up to v1.11 did not write down which it compared
			if [ "$(wc -l <"$KEYS/forgetting")" -gt 1 ]; then grep -qx "$key.$v" "$KEYS/forgetting"; else [ -s "$KEYS/active/current/$key.$v" ]; fi ||
				fail "$key v$v is in the KV and was not compared with the key set: it came since. Nothing more was destroyed. If no card needs it, destroy it yourself (vault kv destroy -versions=$v secret/tokenization/$key), and run this again"
		done
		if [ -n "$live" ]; then vault kv destroy -versions="$(printf '%s\n' "$live" | paste -sd, -)" "secret/tokenization/$key" >/dev/null || fail "$key was not destroyed in the KV. Run this again"; fi
		live=$(kv_versions "$key" live) && soft=$(kv_versions "$key" soft-deleted) || fail "Vault does not say whether $key is gone. Run this again"
		[ -z "$live$soft" ] || fail "$key v$(printf '%s ' $live $soft)is still in the KV. Run this again"
	done
	vault token revoke -self >/dev/null 2>&1 || true
	key_set forgotten 2>/dev/null || fail "both keys are destroyed, and it was not recorded. Run this again"
	rm -f "$KEYS/forgetting"
	say "k_index and the DEK, every version, are destroyed in this host's Vault. Their empty entries stay, so that no install takes it for a new one"
	warn "every snapshot of /var/lib/vault still holds them, for whoever has the unseal key. Destroy those, or rotate both keys" ;;
identity )
	on_kms
	trap unlend EXIT
	trap 'exit 130' INT TERM HUP
	if [ "${2:-}" = previous ]; then kms_take previous; set -- -previous; else kms_take current; set --; fi
	kms_conf NAME | put_file "$(lent)/to/identity/name" 0400
	change_set identity -identity "$(lent)/to/identity" "$@" || fail "the logins do not open both keys now (above); the ones there were stay"
	tidy_sets || true
	say "taken; the services use them at their next start" ;;
tidy )
	on_kms
	case ${2:-} in "" | set-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]* ) ;; * ) fail "$2 is no name of a key set" ;; esac
	tidy_sets "${2:-}" || fail "that is all of it (above). The vault is as it was"
	[ -n "$(say_old_sets mine 2>&1)" ] || say "no earlier key set is on this host" ;;
rights ) roots_own "$CONF" "$ACCOUNT"; set_rights ;;
kms ) kms_name_of "${2:-current}" ;;
left ) if [ -e "$KMS_STATE" ] && [ -e "$KEYS/forgotten" ] && [ ! -e "$KEYS/forgetting" ]; then echo none; else echo some; fi ;;
took ) cat "/etc/xogta/key-custody-$VAULT.took" 2>/dev/null || true ;;
digest ) set_digest ;;
id ) vault_db "$CONF/vaultsvc-dsn" "SELECT vault_id FROM custody_vault" ;;
copy )
	# By name, so that nothing else that is ever left there goes along, and each only
	# as what it should be.
	set -- etc/xogta/custody/tokenize-dsn etc/xogta/custody/vaultsvc-dsn etc/xogta/custody/tokenize-vault-credential etc/xogta/custody-pg.env
	if [ -e "$KMS_STATE" ]; then
		all_in_set && files=$(set_files) || fail "the key set in use is not whole; nothing was copied"
		# shellcheck disable=SC2086 # one name to a word
		set -- "$@" $files
	fi
	tar_of "$@" ;;
state )
	if [ -e "$KMS_STATE" ]; then
		set_state "${2:-}"
		[ -e "$KEYS/forgotten" ] || say "keys: in this host's Vault as well, which needs no KMS (estate.sh key-custody custody forget)"
	else
		say "keys: this host's Vault, KV"
	fi ;;
* ) sed -n '2,40p' "$0"; exit 2 ;;
esac
