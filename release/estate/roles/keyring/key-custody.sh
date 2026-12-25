#!/bin/sh
# Move this host's KEKs from hex files into the estate's KMS, or say how they
# are kept. Run by "estate.sh key-custody keyring ...", as root on the host.
#
#   key-custody.sh move     wrap every KEK here, restart on the wrapped ones, and
#                           go back to the files if the vault does not come up
#   key-custody.sh back     go back to the files
#   key-custody.sh check    what the running vault made of its KEKs
#   key-custody.sh match    open every wrapped KEK now and compare it with its hex
#   key-custody.sh forget <digest>   check and match, and then destroy the hex
#                           files; <digest> is that of the copy kept elsewhere
#   key-custody.sh digest   the digest of what a copy must hold
#   key-custody.sh copy     what a lost host needs back, as a tar on stdout:
#                           never a KEK in the clear
#   key-custody.sh id       which vault this is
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
# What the KEKs cannot be opened without, once the hex is gone.
WRAPPED="etc/xogta/keyring-kms.env etc/xogta/keyring/kms"

hex_here() { for k in $KEKS; do [ ! -s "$SECRETS/$k" ] || printf '%s ' "$k"; done; }
kek_version() { sed -n 's/.*-kek-version \([0-9][0-9]*\).*/\1/p' "/etc/systemd/system/$UNIT" | head -1; }
kek_var() { # kek_var <file>: the variable that names it
	case $1 in
		kek ) echo ARTIO_KEYRING_KEK ;; kek-restricted ) echo ARTIO_KEYRING_KEK_RESTRICTED ;;
		kek-prior ) echo ARTIO_KEYRING_KEK_PRIOR ;; * ) echo ARTIO_KEYRING_KEK_RESTRICTED_PRIOR ;;
	esac
}
# entries: a list of version:KEK as the daemon reads one, separated by commas or
# lines, one to a line. The last one may end without a newline.
entries() { { cat "$1"; echo; } | tr ',\r' '\n\n' | sed -e 's/^[ 	]*//' -e 's/[ 	]*$//' -e '/^$/d'; }
# versions <directory>: every KEK kept there, as <kind>:<version>.
versions() {
	for k in $KEKS; do
		[ -s "$1/$k" ] || continue
		case $k in *restricted* ) kind=restricted ;; * ) kind=operational ;; esac
		case $k in
			*prior ) entries "$1/$k" | sed "s/^\([0-9]*\)[ 	]*:.*/$kind:\1/" ;;
			* ) echo "$kind:$(kek_version)" ;;
		esac
	done | LC_ALL=C sort
}

check() {
	lines=$(unit_log "$UNIT" | grep '"msg":"kek check' || true)
	[ -n "$lines" ] || { warn "the running vault made no check of its KEKs"; return 1; }
	printf '%s\n' "$lines" | sed 's/.*"msg":"\([^";]*\)[^"]*".*"kind":"\([^"]*\)","version":\([0-9]*\).*"rows_opened":\([0-9]*\).*/  \2 v\3: \1 (\4 opened)/'
	! printf '%s\n' "$lines" | grep -q 'NOT CHECKED\|opens SOME'
}

# match [<directory> <state file>]: the daemon opens every wrapped KEK now, with the
# vault's own identity, and compares each with its hex file and with rows. The
# files say what is proved, not the vault that runs: it read them when it started.
match() {
	in=${1:-$SECRETS/kms} state=${2:-$KMS_STATE}
	[ -n "$(hex_here)" ] || { warn "there is no hex KEK here to compare with"; return 1; }
	[ "$(versions "$SECRETS")" = "$(versions "$in")" ] || {
		warn "the hex files hold $(versions "$SECRETS" | tr '\n' ' '), the wrapped ones $(versions "$in" | tr '\n' ' ')"
		return 1
	}
	mlog=$(mktemp)
	if proved=$(
		set -a
		# shellcheck disable=SC1091 # written by setup.sh
		. /etc/xogta/keyring.env
		# shellcheck disable=SC1090 # written by move
		. "$state"
		# shellcheck disable=SC1091 # written by kms_identity
		. /etc/xogta/kms/keyring.env
		for k in $(hex_here); do eval "$(kek_var "$k")_FILE=\$in/\$k $(kek_var "$k")_HEX_FILE=\$SECRETS/\$k"; done
		set +a
		# shellcheck disable=SC2086 # KEYRING_CUSTODY_ARGS is flags, one to a word
		exec "$BIN/artio-keyringd" -match-hex-keks -require-secret-files -kek-version "$(kek_version)" ${KEYRING_CUSTODY_ARGS:-} 2>"$mlog"
	); then
		printf '%s\n' "$proved" | sed 's/^/  /'
		rm -f "$mlog"
	else
		grep -v '"msg":"key custody"' "$mlog" | sed -n 's/.*"level":"ERROR","msg":"\([^"]*\)".*/  \1/p' >&2
		rm -f "$mlog"
		return 1
	fi
}

back() {
	for f in "$KMS_STATE" /etc/xogta/kms/keyring.env; do [ ! -e "$f" ] || mv -f "$f" "$f.undone"; done
	sync /etc/xogta
	systemctl restart "$UNIT" || true
	comes_up "$READY" 120 "$UNIT" || fail "the vault did not come back on its files either: journalctl -u $UNIT"
	say "the vault is back on its hex files"
}

# drop_wrapped: the wrapped KEKs and the vault's KMS identity, off this host. Only
# for a vault that runs on hex files which hold every one of them.
drop_wrapped() {
	for v in $(for d in "$SECRETS/kms" "$SECRETS/kms.move"; do [ ! -d "$d" ] || versions "$d"; done | sort -u); do
		versions "$SECRETS" | grep -qx "$v" || fail "the KEK $v is wrapped in $SECRETS/kms and no hex file holds it: this may be its only form. Nothing has been changed"
	done
	rm -rf /etc/xogta/keyring/kms /etc/xogta/keyring/kms.move "$KMS_STATE.new" "$KMS_STATE.undone" \
		/etc/xogta/kms/keyring /etc/xogta/kms/keyring.env /etc/xogta/kms/keyring.env.undone
}

case ${1:-} in
move )
	# Whatever happens to the operator's side of this. Until the last step what is
	# made here is beside what the vault uses, and goes when this ends.
	finished=no
	trap 'rm -rf /run/xogta/kms-custodian; [ "$finished" = yes ] || [ -e "$KMS_STATE" ] || drop_wrapped' EXIT
	trap 'exit 130' INT TERM HUP
	: "${KEY_CUSTODY:?estate.conf names no KEY_CUSTODY}"
	: "${KMS_KEY_KEYRING:?estate.conf names no KMS_KEY_KEYRING}" "${KMS_KEY_KEYRING_RESTRICTED:?estate.conf names no KMS_KEY_KEYRING_RESTRICTED}"
	[ ! -e "$KMS_STATE" ] || fail "this vault's KEKs are in a KMS already"
	grep -q KEYRING_CUSTODY_ARGS "/etc/systemd/system/$UNIT" || fail "this host's keyring was installed by an earlier release; install this one first"
	args="-kek-custody $KEY_CUSTODY -kms-key $KMS_KEY_KEYRING -kms-key-restricted $KMS_KEY_KEYRING_RESTRICTED"
	version=$(kek_version)
	id=$(vault_db "$SECRETS/dsn" "SELECT vault_id FROM vault_state")
	[ -n "$id" ] && [ -n "$version" ] || fail "could not read this vault's id or its KEK version"
	wrap() { # wrap <kind> <version>: hex on stdin, wrapped on stdout
		# shellcheck disable=SC2046,SC2086 # one VAR=value, and one flag, to a word
		env $(kms_env "$CUSTODIAN") "$BIN/artio-keyringd" $args -wrap-kek "$1" -kek-version "$2" -vault-id "$id" ||
			fail "wrapping the $1 KEK version $2"
	}
	# What an earlier try left when its host went down under it.
	drop_wrapped
	step "wrap the KEKs of vault $id"
	made_in=$SECRETS/kms.move
	install -d -o keyvault -g keyvault -m 0700 "$made_in"
	set --
	for k in $KEKS; do
		[ -s "$SECRETS/$k" ] || continue
		kind=operational
		case $k in *restricted* ) kind=restricted ;; esac
		(
			umask 077
			case $k in
			*prior )
				entries "$SECRETS/$k" | while IFS=: read -r v hex; do
					w=$(printf '%s' "$hex" | wrap "$kind" "$(printf '%s' "$v" | tr -d ' ')") || exit 1
					printf '%s:%s\n' "$(printf '%s' "$v" | tr -d ' ')" "$w"
				done ;;
			* ) wrap "$kind" "$version" <"$SECRETS/$k" ;;
			esac >"$made_in/$k"
		) || fail "nothing has been changed"
		had=1 made=$(grep -c 'artio-wrapped-key-v1\.' "$made_in/$k" || true)
		case $k in *prior ) had=$(entries "$SECRETS/$k" | grep -c .) ;; esac
		[ "$made" = "$had" ] || fail "$k holds $had KEK(s) and $made were wrapped; nothing has been changed"
		chown keyvault:keyvault "$made_in/$k"; chmod 0400 "$made_in/$k"
		set -- "$@" "$(kek_var "$k")_FILE=$SECRETS/kms/$k"
		say "wrapped $k ($made)"
	done
	kms_identity keyring keyvault
	write_secret_env "$KMS_STATE.new" "KEYRING_CUSTODY_ARGS=$args" "$@"
	match "$made_in" "$KMS_STATE.new" || fail "the vault cannot open every wrapped KEK, or one is not its hex twin; it was not touched and stays on its files"
	sync
	mv -T "$made_in" "$SECRETS/kms"
	sync "$SECRETS"
	mv -f "$KMS_STATE.new" "$KMS_STATE"
	sync /etc/xogta
	step "restart on the wrapped KEKs"
	if ! systemctl restart "$UNIT" || ! comes_up "$READY" 120 "$UNIT"; then
		unit_log "$UNIT" | tail -n 15 >&2
		step "it did not come up: go back to the files"
		back
		exit 1
	fi
	finished=yes
	check || warn "keep the hex files: a KEK could not be checked against rows"
	say "the KEKs are opened by $KEY_CUSTODY; the hex files are still in $SECRETS" ;;
back )
	[ -e "$KMS_STATE" ] || fail "this vault's KEKs are hex files already"
	hex=$(versions "$SECRETS")
	for v in $(versions "$SECRETS/kms"); do
		printf '%s\n' "$hex" | grep -qx "$v" || fail "there is no hex file for the KEK $v, which is wrapped here: going back would leave its rows unreadable"
	done
	[ -n "$hex" ] || fail "there are no hex files to go back to"
	back
	# Its rows opened with the hex KEKs, so what opens the wrapped ones goes.
	check || { warn "a KEK was not proved by its rows: the wrapped KEKs and the KMS identity stay here"; exit 0; }
	drop_wrapped
	rm -rf /etc/xogta/kms.pushed/keyring
	say "removed from this host: the wrapped KEKs and the KMS identity. Revoke that identity in the KMS, and take KEY_CUSTODY out of the inventory or the next push brings it back" ;;
check )
	[ -e "$KMS_STATE" ] || fail "this vault's KEKs are hex files"
	wait_http "$READY" 5 || fail "the vault is not ready"
	check ;;
match )
	[ -e "$KMS_STATE" ] || fail "this vault's KEKs are hex files"
	match || fail "the wrapped KEKs are not proved to be the hex ones" ;;
digest ) files_digest / "$WRAPPED" ;;
id ) vault_db "$SECRETS/dsn" "SELECT vault_id FROM vault_state" ;;
copy )
	# By name, so that nothing else that is ever left there goes along, and each only
	# as what it should be.
	set -- etc/xogta/keyring/dsn etc/xogta/keyring/api-token etc/xogta/keyring/restricted-capability \
		etc/xogta/keyring.env etc/xogta/keyring-db.env etc/xogta/keyring-pg.env etc/xogta/keyring-kms.env
	for k in $KEKS; do
		[ -e "$SECRETS/kms/$k" ] || continue
		! grep -Evq '^([0-9]+:)?artio-wrapped-key-v1\.|^$' "$SECRETS/kms/$k" || fail "$SECRETS/kms/$k is not a wrapped KEK; nothing was copied"
		set -- "$@" "etc/xogta/keyring/kms/$k"
	done
	! grep -Eq '^ARTIO_KEYRING_KEK(_RESTRICTED)?(_PRIOR)?=' /etc/xogta/keyring.env || fail "/etc/xogta/keyring.env holds a KEK itself; nothing was copied"
	cd /
	for f in "$@"; do shift; [ ! -e "$f" ] || set -- "$@" "$f"; done
	tar -cf - "$@" ;;
forget )
	[ -e "$KMS_STATE" ] || fail "this vault's KEKs are hex files: destroying them would destroy the vault"
	hex=$(hex_here)
	[ -n "$hex" ] || { say "no hex KEK is left on this host"; exit 0; }
	[ "${2:-}" = "$(files_digest / "$WRAPPED")" ] || fail "the copy kept elsewhere is not of the wrapped KEKs as they are here; the hex files stay"
	wait_http "$READY" 5 || fail "the vault is not ready"
	check || fail "a KEK was not checked against rows; the hex files stay"
	match || fail "the wrapped KEKs are not proved to be the hex ones; the hex files stay"
	sync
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
* ) sed -n '2,21p' "$0"; exit 2 ;;
esac
