#!/bin/sh
# Move this host's k_index and DEK from its Vault's KV into the estate's KMS, or
# say how they are kept. Run by "estate.sh key-custody custody ...", as root on
# the host.
#
#   key-custody.sh move     wrap every version of both keys, restart hmacsvc and
#                           vaultsvc on them, and go back to the KV if they do not
#                           come up
#   key-custody.sh back     go back to the KV
#   key-custody.sh check    what the running services made of their keys
#   key-custody.sh match    open every wrapped key now and compare it with the KV's
#   key-custody.sh forget <digest>   check and match, and then delete both keys, all
#                           versions, from the KV; <digest> is that of the copy
#                           kept elsewhere, and the installer's AppRole (role_id,
#                           then secret_id) comes on stdin
#   key-custody.sh digest   the digest of what a copy must hold
#   key-custody.sh copy     what a lost host needs back, as a tar on stdout:
#                           never a key in the clear
#   key-custody.sh id       which vault this is
#   key-custody.sh state    one line for estate.sh status
#
# Wrapping needs an identity the services do not have: the custodian's, which
# estate.sh puts in /run/xogta/kms-custodian (memory) for "move" and removes. No
# key is printed or written in the clear.
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is copied beside this script in the role archive
. "$here/lib.sh"
need_root
# shellcheck disable=SC1091 # written on the host by estate.sh push
. /etc/xogta/estate.conf
CONF=/etc/xogta/custody
KEYS=$CONF/keys
CUSTODIAN=/run/xogta/kms-custodian
ROTATE=/run/xogta/kms-rotate
BIN=/opt/xogta/custody/current/bin
UNITS=/etc/systemd/system
KMS_HMAC=/etc/xogta/custody-kms-hmac.env KMS_VAULT=/etc/xogta/custody-kms-vault.env
# What the keys cannot be opened without, once the KV holds none.
WRAPPED="etc/xogta/custody-kms-hmac.env etc/xogta/custody-kms-vault.env etc/xogta/custody/keys"

runtime() { sed -n "s/^$1='\(.*\)'\$/\1/p" /etc/xogta/custody-runtime.env; }
kv() { # kv <hmac|vaultsvc> <vault argument>...: with that service's own AppRole
	kv_as=$1; shift
	case $kv_as in hmac ) rid=$(runtime HMAC_RID) ;; * ) rid=$(runtime VAULT_RID) ;; esac
	(
		VAULT_ADDR=$(runtime VAULT_ADDR) VAULT_CACERT=$(runtime VAULT_CACERT)
		export VAULT_ADDR VAULT_CACERT
		VAULT_TOKEN=$(vault write -field=token auth/approle/login role_id="$rid" secret_id=- <"$CONF/$kv_as-secret-id") || exit 1
		export VAULT_TOKEN
		rc=0; vault "$@" || rc=$?
		vault token revoke -self >/dev/null 2>&1 || true
		exit $rc
	)
}

services_up() {
	for u in hmacsvc vaultsvc tokenize gateway; do systemctl restart "xogta-tok-$u.service" || return 1; done
	for port in 9465 9466 9464; do comes_up "http://$THIS_BIND_IP:$port/ready" 120 xogta-tok-hmacsvc.service xogta-tok-vaultsvc.service || return 1; done
}

check() {
	dek=$(unit_log xogta-tok-vaultsvc.service | grep '"msg":"key check' || true)
	idx=$(unit_log xogta-tok-tokenize.service | grep '"msg":"key check' || true)
	[ -n "$dek" ] && [ -n "$idx" ] || { warn "the running services made no check of their keys"; return 1; }
	printf '%s\n' "$dek" | sed 's/.*"msg":"\([^";]*\)[^"]*".*"version":\([0-9]*\).*"rows_opened":\([0-9]*\).*/  dek v\2: \1 (\3 opened)/'
	printf '%s\n' "$idx" | sed 's/.*"index":"\([^"]*\)".*"result":"\([^"]*\)".*/  k_index: \1 \2/'
	! printf '%s\n%s\n' "$dek" "$idx" | grep -q 'NOT CHECKED\|opens SOME' || return 1
	# "recorded" says this start wrote the check, so nothing was compared.
	! printf '%s\n' "$idx" | grep -q '"result":"recorded"' || { warn "k_index was recorded by this start and compared with nothing"; return 1; }
}

service_of() { case $1 in k_index ) echo hmac ;; * ) echo vaultsvc ;; esac; }
# kv_versions <key> <live|soft-deleted>: a destroyed version is gone, and a
# soft-deleted one can be brought back, so it is still a key.
kv_versions() {
	meta=$(kv "$(service_of "$1")" kv metadata get -format=json "secret/tokenization/$1") || return 1
	case $2 in live ) want='== ""' ;; * ) want='!= ""' ;; esac
	printf '%s' "$meta" | jq -r ".data.versions | to_entries[] | select((.value.destroyed | not) and .value.deletion_time $want) | .key" | sort -n
}
wrapped_versions() { (cd "${2:-$KEYS}" 2>/dev/null && ls "$1".[0-9]* 2>/dev/null) | sed 's/.*\.//' | sort -n; }
# no_soft_deleted: nothing here decides for the operator what those are.
no_soft_deleted() {
	for key in k_index dek; do
		soft=$(kv_versions "$key" soft-deleted) || fail "could not read the versions of $key from the KV"
		[ -z "$soft" ] || fail "$key v$(printf '%s' "$soft" | tr '\n' ' ')is deleted in the KV and can be brought back, so it is still a key.
  Bring it back (vault kv undelete -versions=N secret/tokenization/$key), or destroy it if no row or backup needs it (vault kv destroy)"
	done
}
# rows_covered <versions>: whether every row of the vault is under one of them. It
# reads them all, which takes minutes on a large vault.
rows_covered() {
	list=$(printf '%s' "$1" | tr '\n' ',' | sed 's/,$//')
	[ -n "$list" ] || return 1
	other=$(vault_db "$CONF/vaultsvc-dsn" "SELECT coalesce((SELECT dek_version FROM vault WHERE dek_version NOT IN ($list) LIMIT 1), 0)") || return 1
	[ "$other" = 0 ] || { warn "a card is sealed under DEK v$other, and there are only v$list"; return 1; }
}

# match [<directory> <suffix of the state files>]: tok-keys opens every wrapped key now, with the service's own identity, and
# compares it with the KV's. The files say what is proved, not the services that
# run: they read them when they started.
match() {
	in=${1:-$KEYS} suffix=${2:-}
	no_soft_deleted
	id=$(vault_db "$CONF/vaultsvc-dsn" "SELECT vault_id FROM custody_vault") || return 1
	for key in k_index dek; do
		as=$(service_of "$key") kmsas=custody-hmac state=$KMS_HMAC$suffix rid=HMAC_RID
		[ "$key" = k_index ] || { kmsas=custody-vault state=$KMS_VAULT$suffix rid=VAULT_RID; }
		live=$(kv_versions "$key" live) || return 1
		[ -n "$live" ] || { warn "the KV holds no $key to compare with"; return 1; }
		[ "$live" = "$(wrapped_versions "$key" "$in")" ] || {
			warn "the KV holds $key v$(printf '%s' "$live" | tr '\n' ' ')and the wrapped ones are v$(wrapped_versions "$key" "$in" | tr '\n' ' ')"
			return 1
		}
		flags=$(sed -n "s/^[A-Z]*_CUSTODY_ARGS='\(.*\)'\$/\1/p" "$state" | sed -e 's/ -vault-id .*//' -e "s#-wrapped-keys [^ ]*#-wrapped-keys $in#")
		for v in $live; do
			# shellcheck disable=SC2046,SC2086 # one VAR=value, and one flag, to a word
			said=$(env $(kms_env "/etc/xogta/kms/$kmsas") "$BIN/tok-keys" match -key "$key" -version "$v" -vault-id "$id" $flags \
				-from-vault-addr "$(runtime VAULT_ADDR)" -from-vault-ca-cert "$(runtime VAULT_CACERT)" \
				-from-vault-role-id "$(runtime $rid)" -from-vault-secret-id-file "$CONF/$as-secret-id" 2>&1) || {
				printf '%s\n' "$said" | sed -n 's/.*"msg":"tok-keys failed","error":"\(.*\)"}$/  \1/p' >&2
				return 1
			}
			printf '%s\n' "$said" | grep -v '^{' | sed 's/^/  /'
		done
	done
	rows_covered "$live" # of the DEK, the last of the two
}

back() {
	for f in "$KMS_HMAC" "$KMS_VAULT" /etc/xogta/kms/custody-hmac.env /etc/xogta/kms/custody-vault.env; do [ ! -e "$f" ] || mv -f "$f" "$f.undone"; done
	sync /etc/xogta
	for u in hmacsvc vaultsvc; do
		grep -q '^Requires=xogta-vault-unseal.service$' "$UNITS/xogta-tok-$u.service" ||
			sed -i '/^After=.*xogta-vault-unseal.service/a Requires=xogta-vault-unseal.service' "$UNITS/xogta-tok-$u.service"
	done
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

# drop_wrapped: the wrapped keys and the KMS identities, off this host. Only for a
# custody that runs on its KV, and only when the KV holds every version of them.
drop_wrapped() {
	for key in k_index dek; do
		live=$(kv_versions "$key" live) || fail "could not read which versions of $key the KV holds; nothing has been removed"
		for d in "$KEYS" "$CONF"/keys.*; do
			for v in $(wrapped_versions "$key" "$d"); do
				printf '%s\n' "$live" | grep -qx "$v" || fail "$key v$v is wrapped in $d and is not in the KV: this may be its only form. Nothing has been changed"
			done
		done
	done
	rm -rf /etc/xogta/custody/keys /etc/xogta/custody/keys.* "$KMS_HMAC.new" "$KMS_VAULT.new" "$KMS_HMAC.undone" "$KMS_VAULT" "$KMS_VAULT.undone" \
		/etc/xogta/kms/custody-hmac /etc/xogta/kms/custody-vault /etc/xogta/kms/custody-*.env /etc/xogta/kms/custody-*.env.undone
}

case ${1:-} in
move )
	# Whatever happens to the operator's side of this. Until the last step what is
	# made here is beside what the services use, and goes when this ends.
	finished=no
	trap 'rm -rf /run/xogta/kms-custodian /run/xogta/kms-rotate; [ "$finished" = yes ] || [ -e "$KMS_HMAC" ] || drop_wrapped' EXIT
	trap 'exit 130' INT TERM HUP
	: "${KEY_CUSTODY:?estate.conf names no KEY_CUSTODY}"
	: "${KMS_KEY_CUSTODY_INDEX:?estate.conf names no KMS_KEY_CUSTODY_INDEX}" "${KMS_KEY_CUSTODY_DEK:?estate.conf names no KMS_KEY_CUSTODY_DEK}"
	[ ! -e "$KMS_HMAC" ] || fail "custody's keys are in a KMS already"
	grep -q HMAC_CUSTODY_ARGS "$UNITS/xogta-tok-hmacsvc.service" || fail "this host's custody was installed by an earlier release; install this one first"
	id=$(vault_db "$CONF/vaultsvc-dsn" "SELECT vault_id FROM custody_vault")
	[ -n "$id" ] || fail "could not read this vault's id"
	# k_index is checked against what the index was built with, which the
	# tokenize service writes down on its first start with the present keys.
	[ "$(vault_db "$CONF/vaultsvc-dsn" "SELECT count(*) FROM index_key_check WHERE generation = 'pan_index'::regclass::oid")" = 1 ] ||
		fail "the tokenize service has not recorded k_index's check; start it once on the present keys"
	no_soft_deleted
	# What an earlier try left when its host went down under it.
	drop_wrapped
	step "wrap k_index and the DEK of vault $id"
	new=$CONF/keys.move
	install -d -m 0700 "$new"
	newest_index=0
	for key in k_index dek; do
		case $key in
		k_index ) as=hmac rid=HMAC_RID kmskey="-kms-key-index $KMS_KEY_CUSTODY_INDEX" ;;
		* ) as=vaultsvc rid=VAULT_RID kmskey="-kms-key-dek $KMS_KEY_CUSTODY_DEK" ;;
		esac
		versions=$(kv_versions "$key" live) && [ -n "$versions" ] || fail "the KV holds no version of $key"
		for v in $versions; do
			# shellcheck disable=SC2046,SC2086 # one VAR=value, and one flag, to a word
			env $(kms_env "$CUSTODIAN") "$BIN/tok-keys" move -key "$key" -version "$v" -vault-id "$id" \
				-key-custody "$KEY_CUSTODY" -wrapped-keys "$new" $kmskey \
				-from-vault-addr "$(runtime VAULT_ADDR)" -from-vault-ca-cert "$(runtime VAULT_CACERT)" \
				-from-vault-role-id "$(runtime $rid)" -from-vault-secret-id-file "$CONF/$as-secret-id" >/dev/null ||
				fail "wrapping $key v$v; nothing has been changed"
			say "wrapped $key v$v"
			[ "$key" != k_index ] || newest_index=$v
		done
	done
	chown -R tok:tok "$new"
	kms_identity custody-hmac tok
	kms_identity custody-vault tok
	common="-key-custody $KEY_CUSTODY -wrapped-keys $KEYS"
	write_secret_env "$KMS_HMAC.new" "HMAC_CUSTODY_ARGS=$common -kms-key-index $KMS_KEY_CUSTODY_INDEX -vault-id $id"
	write_secret_env "$KMS_VAULT.new" "VAULT_CUSTODY_ARGS=$common -kms-key-dek $KMS_KEY_CUSTODY_DEK"
	match "$new" .new || fail "the services cannot open every wrapped key, or one is not the KV's, or a card needs another; custody was not touched and stays on the KV"
	sync
	mv -T "$new" "$KEYS"
	sync "$CONF"
	# The one that says where custody's keys are is last.
	mv -f "$KMS_VAULT.new" "$KMS_VAULT"
	mv -f "$KMS_HMAC.new" "$KMS_HMAC"
	sync /etc/xogta
	step "restart on the wrapped keys"
	# They no longer wait for this host's Vault to be unsealed.
	for u in hmacsvc vaultsvc; do sed -i '/^Requires=xogta-vault-unseal.service$/d' "$UNITS/xogta-tok-$u.service"; done
	systemctl daemon-reload
	if ! services_up; then
		for u in hmacsvc vaultsvc tokenize; do unit_log "xogta-tok-$u.service" | tail -n 8 >&2; done
		step "they did not come up: go back to the KV"
		back
		exit 1
	fi
	finished=yes
	check || warn "keep the keys in the KV: one could not be checked against rows"
	if [ -s "$ROTATE/kms.env" ]; then
		# Both keys against stored cards, as after a rotation. rotate is the one
		# program that may open both, with an identity that is not kept here.
		# shellcheck disable=SC2046,SC2086
		env $(kms_env "$ROTATE") "$BIN/tok-rotate" smoke -k2-version "$newest_index" -dsn-file "$CONF/vaultsvc-dsn" \
			$common -kms-key-index "$KMS_KEY_CUSTODY_INDEX" -kms-key-dek "$KMS_KEY_CUSTODY_DEK" ||
			{ warn "custody runs on the wrapped keys, and rotate smoke did not read stored cards back under both"; exit 3; }
	else
		say "no custody-rotate identity was given, so stored cards were not read back under both keys (rotate smoke)"
	fi
	say "k_index and the DEK are opened by $KEY_CUSTODY; the KV still holds them" ;;
back )
	[ -e "$KMS_HMAC" ] || fail "custody's keys are in its Vault's KV already"
	for key in k_index dek; do
		live=$(kv_versions "$key" live 2>/dev/null) && [ -n "$live" ] || fail "the KV no longer holds $key; there is nothing to go back to"
		# A key made since the move is only here.
		for v in $(wrapped_versions "$key"); do
			printf '%s\n' "$live" | grep -qx "$v" || fail "$key v$v is wrapped here and not in the KV: going back would be to an older key"
		done
	done
	rows_covered "$live" || fail "the KV does not hold every DEK a card is sealed under; nothing has been changed"
	back
	# The services checked the KV's keys against rows, so what opens the wrapped
	# ones goes.
	check || { warn "a key was not proved by the rows: the wrapped keys and the KMS identities stay here"; exit 0; }
	drop_wrapped
	rm -rf /etc/xogta/kms.pushed/custody-hmac /etc/xogta/kms.pushed/custody-vault
	say "removed from this host: the wrapped keys and the KMS identities. Revoke those identities in the KMS, and take KEY_CUSTODY out of the inventory or the next push brings them back" ;;
check )
	[ -e "$KMS_HMAC" ] || fail "custody's keys are in its Vault's KV"
	wait_http "http://$THIS_BIND_IP:9464/ready" 5 || fail "custody is not ready"
	check ;;
match )
	[ -e "$KMS_HMAC" ] || fail "custody's keys are in its Vault's KV"
	match || fail "the wrapped keys are not proved to be the KV's" ;;
digest ) files_digest / "$WRAPPED" ;;
id ) vault_db "$CONF/vaultsvc-dsn" "SELECT vault_id FROM custody_vault" ;;
copy )
	# By name, so that nothing else that is ever left there goes along, and each only
	# as what it should be.
	set -- etc/xogta/custody/tokenize-dsn etc/xogta/custody/vaultsvc-dsn etc/xogta/custody/tokenize-vault-credential \
		etc/xogta/custody-pg.env etc/xogta/custody-kms-hmac.env etc/xogta/custody-kms-vault.env
	for key in k_index dek; do
		for v in $(wrapped_versions "$key"); do
			! grep -Evq '^artio-wrapped-key-v1\.|^$' "$KEYS/$key.$v" || fail "$KEYS/$key.$v is not a wrapped key; nothing was copied"
			set -- "$@" "etc/xogta/custody/keys/$key.$v"
		done
	done
	cd /
	for f in "$@"; do shift; [ ! -e "$f" ] || set -- "$@" "$f"; done
	tar -cf - "$@" ;;
forget )
	[ -e "$KMS_HMAC" ] || fail "custody's keys are in its Vault's KV: deleting them would destroy the vault"
	[ "${2:-}" = "$(files_digest / "$WRAPPED")" ] || fail "the copy kept elsewhere is not of the wrapped keys as they are here; the KV keeps both"
	wait_http "http://$THIS_BIND_IP:9464/ready" 5 || fail "custody is not ready"
	check || fail "a key was not checked against rows; the KV keeps both"
	# No identity on the estate may delete a key. The installer's, which only the
	# operator keeps, may write the tok-* policies and roles: it makes one that
	# may delete these two, and takes the right away again.
	IFS= read -r role_id || true
	IFS= read -r secret_id || true
	[ -n "${role_id:-}" ] && [ -n "${secret_id:-}" ] || fail "no installer credential on stdin"
	VAULT_ADDR=$(runtime VAULT_ADDR) VAULT_CACERT=$(runtime VAULT_CACERT)
	export VAULT_ADDR VAULT_CACERT
	installer=$(printf '%s' "$secret_id" | vault write -field=token auth/approle/login role_id="$role_id" secret_id=-) ||
		fail "the installer's AppRole was refused by Vault"
	unset secret_id
	may_delete() { printf '%s\n' "$1" | VAULT_TOKEN=$installer vault policy write tok-forget - >/dev/null; }
	trap 'may_delete "# deletes nothing" || true; VAULT_TOKEN=$installer vault token revoke -self >/dev/null 2>&1 || true' EXIT
	trap 'exit 130' INT TERM HUP
	may_delete 'path "secret/metadata/tokenization/k_index" { capabilities = ["read", "delete"] }
path "secret/metadata/tokenization/dek" { capabilities = ["read", "delete"] }'
	VAULT_TOKEN=$installer vault write auth/approle/role/tok-forget token_policies=tok-forget token_ttl=5m token_max_ttl=5m \
		secret_id_ttl=5m secret_id_num_uses=1 >/dev/null
	rid=$(VAULT_TOKEN=$installer vault read -field=role_id auth/approle/role/tok-forget/role-id)
	VAULT_TOKEN=$(VAULT_TOKEN=$installer vault write -f -field=secret_id auth/approle/role/tok-forget/secret-id |
		vault write -field=token auth/approle/login role_id="$rid" secret_id=-)
	export VAULT_TOKEN
	# The last thing before the keys go: every version, opened and compared now.
	# With the services' own identities, and not the token that may delete.
	(unset VAULT_TOKEN; match) || fail "the wrapped keys are not proved to be the KV's; the KV keeps both"
	sync
	for key in k_index dek; do
		vault kv metadata delete "secret/tokenization/$key" >/dev/null
		! vault kv metadata get "secret/tokenization/$key" >/dev/null 2>&1 || fail "$key is still in the KV"
	done
	vault token revoke -self >/dev/null 2>&1 || true
	say "k_index and the DEK, every version, are deleted from this host's Vault"
	warn "every snapshot of /var/lib/vault still holds them, for whoever has the unseal key. Destroy those, or rotate both keys" ;;
state )
	if [ -e "$KMS_HMAC" ]; then
		say "keys: $(sed -n "s/^HMAC_CUSTODY_ARGS='-key-custody \([^ ]*\).*/\1/p" "$KMS_HMAC")"
	else
		say "keys: this host's Vault, KV"
	fi ;;
* ) sed -n '2,27p' "$0"; exit 2 ;;
esac
