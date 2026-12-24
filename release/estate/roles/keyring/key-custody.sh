#!/bin/sh
# Move this host's KEKs from hex files into the estate's KMS, or say how they
# are kept. Run by "estate.sh key-custody keyring ...", as root on the host.
#
#   key-custody.sh move     wrap every KEK here, restart on the wrapped ones, and
#                           go back to the files if the vault does not come up
#   key-custody.sh back     go back to the files
#   key-custody.sh check    what the running vault made of its KEKs
#   key-custody.sh forget   destroy the hex files, once check is clean
#   key-custody.sh state    one line for estate.sh status
#
# Wrapping needs an identity the vault does not have: the custodian's, which
# estate.sh puts in /run/xogta/kms-custodian (memory) for "move" and removes.
# No hex KEK is printed, put on a command line or sent anywhere.
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is copied beside this script in the role archive
. "$here/lib.sh"
need_root
# shellcheck disable=SC1091 # written on the host by estate.sh push
. /etc/xogta/estate.conf
SECRETS=/etc/xogta/keyring
UNIT=xogta-artio-keyringd.service
KMS_STATE=/etc/xogta/keyring-kms.env
CUSTODIAN=/run/xogta/kms-custodian
BIN=/opt/xogta/keyring/current/bin
READY="http://$THIS_BIND_IP:${KEYRING_ADMIN_PORT:-18091}/ready"
KEKS="kek kek-restricted kek-prior kek-restricted-prior"

hex_here() { for k in $KEKS; do [ ! -s "$SECRETS/$k" ] || printf '%s ' "$k"; done; }

check() {
	lines=$(unit_log "$UNIT" | grep '"msg":"kek check' || true)
	[ -n "$lines" ] || { warn "the running vault made no check of its KEKs"; return 1; }
	printf '%s\n' "$lines" | sed 's/.*"msg":"\([^"]*\)".*"kind":"\([^"]*\)","version":\([0-9]*\).*"rows_opened":\([0-9]*\).*/  \2 v\3: \1 (\4 opened)/'
	! printf '%s\n' "$lines" | grep -q 'NOT CHECKED'
}

back() {
	for f in "$KMS_STATE" /etc/xogta/kms/keyring.env; do [ ! -e "$f" ] || mv -f "$f" "$f.undone"; done
	systemctl restart "$UNIT" || true
	wait_http "$READY" 120 || fail "the vault did not come back on its files either: journalctl -u $UNIT"
	say "the vault is back on its hex files"
}

case ${1:-} in
move )
	: "${KEY_CUSTODY:?estate.conf names no KEY_CUSTODY}"
	: "${KMS_KEY_KEYRING:?estate.conf names no KMS_KEY_KEYRING}" "${KMS_KEY_KEYRING_RESTRICTED:?estate.conf names no KMS_KEY_KEYRING_RESTRICTED}"
	[ ! -e "$KMS_STATE" ] || fail "this vault's KEKs are in a KMS already"
	grep -q KEYRING_CUSTODY_ARGS "/etc/systemd/system/$UNIT" || fail "this host's keyring was installed by an earlier release; install this one first"
	args="-kek-custody $KEY_CUSTODY -kms-key $KMS_KEY_KEYRING -kms-key-restricted $KMS_KEY_KEYRING_RESTRICTED"
	version=$(sed -n 's/.*-kek-version \([0-9][0-9]*\).*/\1/p' "/etc/systemd/system/$UNIT" | head -1)
	id=$(vault_db "$SECRETS/dsn" "SELECT vault_id FROM vault_state")
	[ -n "$id" ] && [ -n "$version" ] || fail "could not read this vault's id or its KEK version"
	wrap() { # wrap <kind> <version>: hex on stdin, wrapped on stdout
		# shellcheck disable=SC2046,SC2086 # one VAR=value, and one flag, to a word
		env $(kms_env "$CUSTODIAN") "$BIN/artio-keyringd" $args -wrap-kek "$1" -kek-version "$2" -vault-id "$id" ||
			fail "wrapping the $1 KEK version $2"
	}
	step "wrap the KEKs of vault $id"
	install -d -o keyvault -g keyvault -m 0700 "$SECRETS/kms"
	set --
	for k in $KEKS; do
		[ -s "$SECRETS/$k" ] || continue
		kind=operational var=ARTIO_KEYRING_KEK
		case $k in *restricted* ) kind=restricted var=${var}_RESTRICTED ;; esac
		(
			umask 077
			case $k in
			*prior )
				tr ',' '\n' <"$SECRETS/$k" | while IFS=: read -r v hex; do
					v=$(printf '%s' "$v" | tr -d ' ')
					[ -n "$v" ] || continue
					w=$(printf '%s' "$hex" | wrap "$kind" "$v") || exit 1
					printf '%s:%s\n' "$v" "$w"
				done ;;
			* ) wrap "$kind" "$version" <"$SECRETS/$k" ;;
			esac >"$SECRETS/kms/$k.new"
		) || fail "nothing has been changed"
		[ -s "$SECRETS/kms/$k.new" ] || fail "the wrapped $k is empty; nothing has been changed"
		chown keyvault:keyvault "$SECRETS/kms/$k.new"; chmod 0400 "$SECRETS/kms/$k.new"
		mv -f "$SECRETS/kms/$k.new" "$SECRETS/kms/$k"
		case $k in *prior ) var=${var}_PRIOR ;; esac
		set -- "$@" "${var}_FILE=$SECRETS/kms/$k"
		say "wrapped $k"
	done
	kms_identity keyring keyvault
	step "restart on the wrapped KEKs"
	write_secret_env "$KMS_STATE" "KEYRING_CUSTODY_ARGS=$args" "$@"
	if ! systemctl restart "$UNIT" || ! wait_http "$READY" 120; then
		unit_log "$UNIT" | tail -n 15 >&2
		step "it did not come up: go back to the files"
		back
		exit 1
	fi
	check || warn "keep the hex files: a KEK could not be checked against rows"
	say "the KEKs are opened by $KEY_CUSTODY; the hex files are still in $SECRETS" ;;
back )
	[ -s "$SECRETS/kek" ] && [ -s "$SECRETS/kek-restricted" ] || fail "there are no hex files to go back to"
	back ;;
check )
	[ -e "$KMS_STATE" ] || fail "this vault's KEKs are hex files"
	wait_http "$READY" 5 || fail "the vault is not ready"
	check ;;
forget )
	[ -e "$KMS_STATE" ] || fail "this vault's KEKs are hex files: destroying them would destroy the vault"
	wait_http "$READY" 5 || fail "the vault is not ready"
	check || fail "a KEK was not checked against rows; the hex files stay"
	hex=$(hex_here)
	[ -n "$hex" ] || { say "no hex KEK is left on this host"; exit 0; }
	for k in $hex; do shred -u "/etc/xogta/keyring/$k"; done
	sed -i '/^ARTIO_KEYRING_KEK/d' /etc/xogta/keyring.env # it named them
	say "destroyed on this host: $hex"
	warn "a disk or an image that held them may still hold them, and so does every backup of $SECRETS. Destroy those, or rotate the KEKs" ;;
state )
	if [ -e "$KMS_STATE" ]; then
		say "keys: $(sed -n "s/^KEYRING_CUSTODY_ARGS='-kek-custody \([^ ]*\).*/\1/p" "$KMS_STATE")$([ -z "$(hex_here)" ] || echo ", hex files still here (estate.sh key-custody keyring forget)")"
	else
		say "keys: hex files"
	fi ;;
* ) sed -n '2,15p' "$0"; exit 2 ;;
esac
