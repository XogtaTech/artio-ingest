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
#   key-custody.sh forget   delete both keys, all versions, from the KV, once
#                           check is clean; the installer's AppRole (role_id,
#                           then secret_id) comes on stdin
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
	for port in 9465 9466 9464; do wait_http "http://$THIS_BIND_IP:$port/ready" 120 || return 1; done
}

check() {
	dek=$(unit_log xogta-tok-vaultsvc.service | grep '"msg":"key check' || true)
	idx=$(unit_log xogta-tok-tokenize.service | grep '"msg":"key check' || true)
	[ -n "$dek" ] && [ -n "$idx" ] || { warn "the running services made no check of their keys"; return 1; }
	printf '%s\n' "$dek" | sed 's/.*"msg":"\([^"]*\)".*"version":\([0-9]*\).*"rows_opened":\([0-9]*\).*/  dek v\2: \1 (\3 opened)/'
	printf '%s\n' "$idx" | sed 's/.*"index":"\([^"]*\)".*"result":"\([^"]*\)".*/  k_index: \1 \2/'
	! printf '%s\n%s\n' "$dek" "$idx" | grep -q 'NOT CHECKED' || return 1
	# "recorded" says this start wrote the check, so nothing was compared.
	! printf '%s\n' "$idx" | grep -q '"result":"recorded"' || { warn "k_index was recorded by this start and compared with nothing"; return 1; }
}

back() {
	for f in "$KMS_HMAC" "$KMS_VAULT" /etc/xogta/kms/custody-hmac.env /etc/xogta/kms/custody-vault.env; do [ ! -e "$f" ] || mv -f "$f" "$f.undone"; done
	for u in hmacsvc vaultsvc; do
		grep -q '^Requires=xogta-vault-unseal.service$' "$UNITS/xogta-tok-$u.service" ||
			sed -i '/^After=.*xogta-vault-unseal.service/a Requires=xogta-vault-unseal.service' "$UNITS/xogta-tok-$u.service"
	done
	systemctl daemon-reload
	services_up || fail "custody did not come back on its Vault either: journalctl -u xogta-tok-hmacsvc -u xogta-tok-vaultsvc"
	say "custody is back on the keys in its Vault"
}

case ${1:-} in
move )
	: "${KEY_CUSTODY:?estate.conf names no KEY_CUSTODY}"
	: "${KMS_KEY_CUSTODY_INDEX:?estate.conf names no KMS_KEY_CUSTODY_INDEX}" "${KMS_KEY_CUSTODY_DEK:?estate.conf names no KMS_KEY_CUSTODY_DEK}"
	[ ! -e "$KMS_HMAC" ] || fail "custody's keys are in a KMS already"
	[ ! -e "$KEYS" ] || fail "$KEYS is there from an earlier move. If nothing uses it (state says the KV), delete it and run this again"
	grep -q HMAC_CUSTODY_ARGS "$UNITS/xogta-tok-hmacsvc.service" || fail "this host's custody was installed by an earlier release; install this one first"
	id=$(vault_db "$CONF/vaultsvc-dsn" "SELECT vault_id FROM custody_vault")
	[ -n "$id" ] || fail "could not read this vault's id"
	# k_index is checked against what the index was built with, which the
	# tokenize service writes down on its first start with the present keys.
	[ "$(vault_db "$CONF/vaultsvc-dsn" "SELECT count(*) FROM index_key_check WHERE generation = 'pan_index'::regclass::oid")" = 1 ] ||
		fail "the tokenize service has not recorded k_index's check; start it once on the present keys"
	step "wrap k_index and the DEK of vault $id"
	new=$(mktemp -d "$CONF/keys.XXXXXX")
	newest_index=0
	for key in k_index dek; do
		case $key in
		k_index ) as=hmac rid=HMAC_RID kmskey="-kms-key-index $KMS_KEY_CUSTODY_INDEX" ;;
		* ) as=vaultsvc rid=VAULT_RID kmskey="-kms-key-dek $KMS_KEY_CUSTODY_DEK" ;;
		esac
		versions=$(kv "$as" kv metadata get -format=json "secret/tokenization/$key" |
			jq -r '.data.versions | to_entries[] | select((.value.destroyed | not) and .value.deletion_time == "") | .key' | sort -n)
		[ -n "$versions" ] || fail "the KV holds no version of $key"
		for v in $versions; do
			# shellcheck disable=SC2046,SC2086 # one VAR=value, and one flag, to a word
			env $(kms_env "$CUSTODIAN") "$BIN/tok-keys" move -key "$key" -version "$v" -vault-id "$id" \
				-key-custody "$KEY_CUSTODY" -wrapped-keys "$new" $kmskey \
				-from-vault-addr "$(runtime VAULT_ADDR)" -from-vault-ca-cert "$(runtime VAULT_CACERT)" \
				-from-vault-role-id "$(runtime $rid)" -from-vault-secret-id-file "$CONF/$as-secret-id" >/dev/null ||
				fail "wrapping $key v$v; nothing has been changed ($new holds what was wrapped)"
			say "wrapped $key v$v"
			[ "$key" != k_index ] || newest_index=$v
		done
	done
	chown -R tok:tok "$new"
	mv -T "$new" "$KEYS"
	kms_identity custody-hmac tok
	kms_identity custody-vault tok
	step "restart on the wrapped keys"
	common="-key-custody $KEY_CUSTODY -wrapped-keys $KEYS"
	write_secret_env "$KMS_HMAC" "HMAC_CUSTODY_ARGS=$common -kms-key-index $KMS_KEY_CUSTODY_INDEX -vault-id $id"
	write_secret_env "$KMS_VAULT" "VAULT_CUSTODY_ARGS=$common -kms-key-dek $KMS_KEY_CUSTODY_DEK"
	# They no longer wait for this host's Vault to be unsealed.
	for u in hmacsvc vaultsvc; do sed -i '/^Requires=xogta-vault-unseal.service$/d' "$UNITS/xogta-tok-$u.service"; done
	systemctl daemon-reload
	if ! services_up; then
		for u in hmacsvc vaultsvc tokenize; do unit_log "xogta-tok-$u.service" | tail -n 8 >&2; done
		step "they did not come up: go back to the KV"
		back
		exit 1
	fi
	check || warn "keep the keys in the KV: one could not be checked against rows"
	if [ -s "$ROTATE/kms.env" ]; then
		# Both keys against stored cards, as after a rotation. rotate is the one
		# program that may open both, with an identity that is not kept here.
		# shellcheck disable=SC2046,SC2086
		env $(kms_env "$ROTATE") "$BIN/tok-rotate" smoke -k2-version "$newest_index" -dsn-file "$CONF/vaultsvc-dsn" \
			$common -kms-key-index "$KMS_KEY_CUSTODY_INDEX" -kms-key-dek "$KMS_KEY_CUSTODY_DEK" ||
			fail "stored cards do not come back under the wrapped keys: go back with \"estate.sh key-custody custody back\""
	else
		say "no custody-rotate identity was given, so stored cards were not read back under both keys (rotate smoke)"
	fi
	say "k_index and the DEK are opened by $KEY_CUSTODY; the KV still holds them" ;;
back )
	kv hmac kv metadata get secret/tokenization/k_index >/dev/null 2>&1 || fail "the KV no longer holds the keys; there is nothing to go back to"
	back ;;
check )
	[ -e "$KMS_HMAC" ] || fail "custody's keys are in its Vault's KV"
	wait_http "http://$THIS_BIND_IP:9464/ready" 5 || fail "custody is not ready"
	check ;;
forget )
	[ -e "$KMS_HMAC" ] || fail "custody's keys are in its Vault's KV: deleting them would destroy the vault"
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
	may_delete 'path "secret/metadata/tokenization/k_index" { capabilities = ["read", "delete"] }
path "secret/metadata/tokenization/dek" { capabilities = ["read", "delete"] }'
	VAULT_TOKEN=$installer vault write auth/approle/role/tok-forget token_policies=tok-forget token_ttl=5m token_max_ttl=5m \
		secret_id_ttl=5m secret_id_num_uses=1 >/dev/null
	rid=$(VAULT_TOKEN=$installer vault read -field=role_id auth/approle/role/tok-forget/role-id)
	VAULT_TOKEN=$(VAULT_TOKEN=$installer vault write -f -field=secret_id auth/approle/role/tok-forget/secret-id |
		vault write -field=token auth/approle/login role_id="$rid" secret_id=-)
	export VAULT_TOKEN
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
* ) sed -n '2,20p' "$0"; exit 2 ;;
esac
