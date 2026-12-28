#!/bin/sh
# This host's KEKs: from hex files into a KMS, and how they are kept. Run by
# "estate.sh key-custody keyring ...", as root on the host.
#
#   key-custody.sh move     make the vault's key set from the hex files, restart on it,
#                           and go back to the files if the vault does not come up
#   key-custody.sh request switch|retire   print the request for the approver
#   key-custody.sh switch   move to the KMS that was lent, with its approval, restart, and
#                           go back if the vault does not come up
#   key-custody.sh retire   give up the previous KMS, with its approval
#   key-custody.sh back     go back: to the previous KMS while there is one, or else to the
#                           hex files, before forget
#   key-custody.sh add <kind>   make a new key, which "use" then puts in use
#   key-custody.sh use      restart on the newest keys
#   key-custody.sh rewrap   wrap every key again
#   key-custody.sh remove <kind>.<version>   take out a key that no row needs
#   key-custody.sh kms current|previous   the name of that KMS
#   key-custody.sh left     none, when forget has run to its end and has nothing to destroy, or some
#   key-custody.sh took     how many seconds the last restart took
#   key-custody.sh check    open every KEK now, and what the running vault made of them
#   key-custody.sh asked    the same, but no more than once in an hour
#   key-custody.sh forget <digest>   check, compare every KEK with its hex twin, and then
#                           destroy the hex files; <digest> is that of the copy kept
#                           elsewhere
#   key-custody.sh identity [previous]   take a renewed login, once it opens the KEKs
#   key-custody.sh tidy [<set>]   remove what earlier changes left, once the set in use is shown to have the
#                           same keys; <set> is one whose KMS is lost for good, by a person's word
#   key-custody.sh digest   the digest of what a copy must hold
#   key-custody.sh copy     what a lost host needs back, as a tar on stdout: never a
#                           KEK in the clear, nor what logs in to the KMS
#   key-custody.sh id       which vault this is
#   key-custody.sh state    how the keys are kept, for estate.sh status
#
# What logs in to the KMS, and the custodian's login, which may wrap, is lent by
# estate.sh in /run/xogta/key-custody-<vault> (memory) for one command. No hex KEK is printed,
# put on a command line or sent anywhere.
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is copied beside this script in the role archive
. "$here/lib.sh"
need_root
# shellcheck disable=SC1091 # written on the host by estate.sh push
. /etc/xogta/estate.conf
# shellcheck disable=SC2034 # read by lib.sh
VAULT=keyring ACCOUNT=keyvault KINDS="operational restricted"
SECRETS=/etc/xogta/keyring
KEYS=$SECRETS/kms
KMS_STATE=/etc/xogta/keyring-kms.env
UNIT=xogta-artio-keyringd.service
BIN=/opt/xogta/keyring/current/bin
READY="http://$THIS_BIND_IP:${KEYRING_ADMIN_PORT:-18091}/ready"
KEKS="kek kek-restricted kek-prior kek-restricted-prior"

keyringd() ( # keyringd <argument>...: the vault's program with its files and not its KMS
	set -a
	# shellcheck disable=SC1091 # written by setup.sh
	. /etc/xogta/keyring.env
	# shellcheck disable=SC2034 # exported by set -a, for the program below
	[ ! -s "$SECRETS/dsn" ] || ARTIO_KEYRING_DSN_FILE=$(dsn_for_root "$SECRETS/dsn") || exit 1
	set +a
	exec "$BIN/artio-keyringd" "$@"
)
key_set() { ks_c=$1; shift; keyringd key-set "$ks_c" -base "$KEYS" "$@"; }
on_kms() { [ -e "$KMS_STATE" ] || fail "this vault's KEKs are hex files"; }
restarted() { systemctl restart "$UNIT" && comes_up "$READY" 120 "$UNIT" || { unit_log "$UNIT" | tail -n 15 >&2; return 1; }; }
services_up() { took restarted; }

hex_here() { for k in $KEKS; do [ ! -s "$SECRETS/$k" ] || printf '%s ' "$k"; done; }
hex_marks() { for k in $(hex_here); do echo "$k $(sha256sum <"$SECRETS/$k" | sha256sum | cut -d' ' -f1)"; done; } # which file it is, and nothing of the key
kek_version() { sed -n 's/.*-kek-version \([0-9][0-9]*\).*/\1/p' "/etc/systemd/system/$UNIT" | head -1; }
plain_has() { # a prior list is version:KEK, separated by commas or lines
	case $1 in restricted ) ph=kek-restricted ;; * ) ph=kek ;; esac
	{ [ "$2" = "$(kek_version)" ] && [ -s "$SECRETS/$ph" ]; } ||
		{ [ -s "$SECRETS/$ph-prior" ] && { cat "$SECRETS/$ph-prior"; echo; } | tr ',\r' '\n\n' | grep -q "^[ 	]*$2[ 	]*:"; }
}

unchecked="a KEK, or whether one is missing, could not be checked in time when the vault started. It is checked at each start, so start it again when the database is less busy: systemctl restart $UNIT. Until then neither check nor forget goes through"
# none_missing: whether the running vault has said that rows need a KEK that it was not given. 2 when it did not say.
none_missing() {
	said=$(unit_log "$UNIT") || { warn "the vault's journal could not be read, so it is not known whether its rows need a KEK that it lacks"; return 1; }
	if ! lacks=$(printf '%s\n' "$said" | grep '"msg":"kek check: MISSING'); then
		# What it found when it started. Of what came since, the metric knows.
		nm_now=$(curl -fsS --max-time 5 "${READY%/ready}/metrics" 2>/dev/null) || { warn "the vault does not answer ${READY%/ready}/metrics, so it is not known whether rows need a KEK that it lacks"; return 2; }
		if printf '%s\n' "$nm_now" | grep -q '^artio_keyring_missing_kek_versions{.*} *[1-9]'; then
			warn "MISSING: rows are under a KEK that this vault was not given. Its journal says which after a restart: systemctl restart $UNIT"
			return 1
		fi
		case $said in *'"msg":"kek check'* ) ;; * ) warn "the journal has nothing of the vault's check of its KEKs any more; it is made at each start (systemctl restart $UNIT)" ;; esac
		! printf '%s\n' "$said" | grep -q '"msg":"kek check: NOT CHECKED' || warn "$unchecked"
		return 0
	fi
	printf '%s\n' "$lacks" | sed -e 's/"rows":0/"rows":some/' -e 's/.*"kind":"\([^"]*\)","version":\([0-9]*\),"rows":\([0-9a-z]*\).*/\1 \2 \3/' | while read -r nm_k nm_v nm_n; do
		warn "MISSING: $nm_n rows are under the $nm_k KEK version $nm_v, which this vault was not given, and cannot be opened. If that KEK still exists somewhere, keep it: its journal says how to add it (journalctl -u $UNIT)"
	done
	return 1
}

# started: what the running vault made of its KEKs when it started.
started() {
	# A KEK that is not here is none_missing's to say: nothing that is done here makes that worse.
	lines=$(unit_log "$UNIT" | grep '"msg":"kek check' | grep -v 'kek check: MISSING' || true)
	[ -n "$lines" ] || { warn "the running vault made no check of its KEKs"; return 1; }
	printf '%s\n' "$lines" | sed 's/.*"msg":"\([^";]*\)[^"]*".*"kind":"\([^"]*\)","version":\([0-9]*\).*"rows_opened":\([0-9]*\).*/  \2 v\3: \1 (\4 opened)/'
	! printf '%s\n' "$lines" | grep -q 'opens SOME' || return 1
	! printf '%s\n' "$lines" | grep -q 'NOT CHECKED' || { warn "$unchecked"; return 1; }
	# shellcheck disable=SC2046 # one key to a word
	all_in_set $(printf '%s\n' "$lines" | sed 's/.*"kind":"\([^"]*\)","version":\([0-9]*\).*/\1.\2/')
}

# match: the vault's program opens every KEK in the set now and compares it with its hex
# file and with rows. 3 is that those all match, and that rows need a KEK that is not here.
match() {
	mlog=$(mktemp)
	m_rc=0; proved=$(keyringd -match-hex-keks -kek-set "$KEYS/active/current" -require-secret-files -kek-version "$(kek_version)" 2>"$mlog") || m_rc=$?
	case $m_rc in 0 | 3 ) [ -z "$proved" ] || printf '%s\n' "$proved" | sed 's/^/  /' ;; esac
	[ "$m_rc" = 0 ] || why "$mlog"
	rm -f "$mlog"
	return "$m_rc"
}

# nothing_lost: before the hex files go, that no row needs a KEK that nobody gave the vault.
nothing_lost() {
	none_missing || fail "the hex files stay, as this vault lacks a KEK that rows need, or that is not known (above). If it is found, in a safe or an old backup, it can be added to the hex files now, as a prior one, and not once they are gone. Purging those rows is NOT the way: they would open again with that KEK. A later release takes a recorded acknowledgement that it is lost"
}

back() {
	[ ! -e "$KMS_STATE" ] || mv -f "$KMS_STATE" "$KMS_STATE.undone"
	sync /etc/xogta
	services_up || fail "the vault did not come back on its files either: journalctl -u $UNIT"
	say "the vault is back on its hex files"
}

case ${1:-} in move | request | switch | retire | add | use | rewrap | remove | rotate | reseal | back | forget | identity | tidy ) has_lock ;; esac
case ${1:-} in state | kms | took | digest | id | copy | rights ) ;; * ) [ "${1:-}" = identity ] || kms_known; roots_own "$SECRETS" "$ACCOUNT"; [ "${1:-}" = identity ] || set_rights; dsn_readable "$SECRETS/dsn" keyring ;; esac
case ${1:-} in
move )
	# Whatever happens to the operator's side of this. Until the vault runs on the set,
	# what is made here is beside what it uses, and goes when this ends.
	finished=no
	trap 'unlend; [ "$finished" = yes ] || [ -e "$KMS_STATE" ] || (clear_sets) || true; rm -f "$KMS_STATE.undone"' EXIT
	trap 'exit 130' INT TERM HUP
	[ ! -e "$KMS_STATE" ] || fail "this vault's KEKs are in a KMS already ($(kms_name_of current))"
	grep -q KEYRING_CUSTODY_ARGS "/etc/systemd/system/$UNIT" || fail "this host's keyring was installed by an earlier release; install this one first"
	[ -n "$(hex_here)" ] && [ -n "$(kek_version)" ] || fail "there are no hex KEKs here to begin with"
	clear_sets # what an earlier try left when its host went down under it
	name=$(kms_conf NAME)
	step "make the vault's key set, in $name"
	install -d -o root -g keyvault -m 0750 "$KEYS"
	with_target change_set init -kek-version "$(kek_version)" -custodian "$(lent)/to/custodian" ||
		fail "no key set was made (above); the vault was not touched and stays on its files"
	m=0; match || m=$?
	case $m in
		0 ) ;;
		3 ) warn "this vault LACKS A KEK that rows need, or it could not be read whether it does (above). That is as it was before. The move goes on, as it destroys nothing; key-custody forget will not. Keep the hex files, and look for that KEK" ;;
		* ) fail "the vault cannot open every KEK in the set, or one is not its hex twin (above); it was not touched and stays on its files" ;;
	esac
	sync
	# The hex files are named in keyring.env, and the vault takes its KEKs from one or the other.
	write_secret_env "$KMS_STATE" "KEYRING_CUSTODY_ARGS=-kek-set $KEYS/active/current" ARTIO_KEYRING_KEK_FILE= ARTIO_KEYRING_KEK_RESTRICTED_FILE= \
		ARTIO_KEYRING_KEK_PRIOR_FILE= ARTIO_KEYRING_KEK_RESTRICTED_PRIOR_FILE=
	step "restart on it"
	if ! services_up; then
		step "it did not come up: go back to the files"
		back
		exit 1
	fi
	finished=yes
	tidy_sets || true
	started && check_set || warn "keep the hex files: a KEK could not be checked"
	none_missing || true
	say "the KEKs are opened by $name; the hex files are still in $SECRETS" ;;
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
	# A key set that is older than the rows would give the new KEK a number that one of them has.
	[ "$what" != add ] || none_missing || fail "no KEK was made, as this vault lacks one that rows need, or that is not known (above): a new one could get the number of that one. If the key set here is an older one, put the newest back first"
	set -- "$what" -custodian "$(lent)/to/custodian"
	[ ! -d "$(lent)/previous/custodian" ] || set -- "$@" -previous-custodian "$(lent)/previous/custodian"
	[ "$what" != add ] || set -- "$@" -kind "$kind"
	change_set "$@" || fail "$VAULT is as it was (above)"
	[ "$what" != rewrap ] || tidy_sets || true
	[ "$what" != add ] || say "made: $kind.$(set_versions "$kind" | tail -n 1). It is not in use yet" ;;
use )
	on_kms
	services_up || fail "the vault did not come up on its newest KEKs (above)"
	tidy_sets || true
	started || fail "a KEK was not proved by its rows" ;;
remove )
	on_kms
	change_set remove -key "${2:-}" || fail "$VAULT is as it was (above)"
	# Until it is started again it can write rows under the one that goes.
	services_up || fail "the vault did not come up without $2 (above). The key set it had is still in $KEYS"
	tidy_sets || true ;;
back )
	on_kms
	if [ -d "$KEYS/active/previous" ]; then set_back; exit 0; fi
	[ ! -e "$KEYS/forgotten" ] && [ ! -e "$KEYS/forgetting" ] && [ -n "$(hex_here)" ] || fail "the hex files were destroyed (forget); there is nothing to go back to"
	all_in_set || fail "what the key set holds could not be read, so it cannot be told whether the hex files have it all"
	for kind in operational restricted; do
		for v in $(set_versions "$kind"); do
			plain_has "$kind" "$v" || fail "there is no hex file for the $kind KEK v$v, which is in the key set: going back would leave its rows unreadable"
		done
	done
	back
	# Its rows opened with the hex KEKs, so what opens the wrapped ones goes.
	started || { warn "a KEK was not proved by its rows: the key set stays here"; exit 0; }
	clear_sets
	rm -f "$KMS_STATE.undone"
	say "removed from this host: the key set, and what logs in to the KMS. Revoke that login in the KMS" ;;
check | asked )
	if [ "$1" = asked ]; then
		none_missing || [ $? = 2 ] || exit 1 # that it does not answer is said of its service
		[ -e "$KMS_STATE" ] || exit 0
	fi
	on_kms
	wait_http "$READY" 5 || fail "the vault is not ready"
	if [ "$1" = asked ]; then ck=0; check_set recently || ck=$?; say_old_sets; exit "$ck"; fi
	if [ "${2:-}" = forget ]; then nothing_lost; else none_missing || exit 1; fi
	started || exit 1
	check_set ;;
forget )
	[ -e "$KMS_STATE" ] || fail "this vault's KEKs are hex files: destroying them would destroy the vault"
	hex=$(hex_here)
	if [ -n "$hex" ]; then
		mine=$(set_digest) && [ "${#mine}" = 64 ] && [ "${2:-}" = "$mine" ] || fail "the copy kept elsewhere is not of the key set as it is here; the hex files stay"
		wait_http "$READY" 5 || fail "the vault is not ready"
		started && check_set || fail "a KEK was not checked; the hex files stay"
		# Once they are proved it can be cut between two files, and is then finished as it is:
		# what is left to compare would never be all of them again.
		if [ ! -e "$KEYS/forgetting" ]; then
			nothing_lost
			marks=$(hex_marks)
			match || fail "the KEKs in the set are not proved to be the hex ones, or a KEK that rows need is not here (above); the hex files stay"
			[ "$(hex_marks)" = "$marks" ] || fail "a hex file was changed while it was compared; the hex files stay. Run this again"
			{ date -u +%Y-%m-%dT%H:%MZ; printf '%s\n' "$marks"; } | put_file "$KEYS/forgetting" 0600
		elif [ "$(wc -l <"$KEYS/forgetting")" -gt 1 ]; then # of a release that wrote down what it compared
			hex_marks | while read -r fk; do grep -qxF "$fk" "$KEYS/forgetting" || { warn "${fk%% *} is not the file that was compared with the key set, or came since"; exit 1; }; done ||
				fail "it stays, and so do the others. If that key is needed, bring it back with a prior list; if not, remove the file yourself. Then run this again"
		fi
		sync
		for k in $hex; do shred -u "/etc/xogta/keyring/$k"; done
		say "destroyed on this host: $hex"
	fi
	edit_file /etc/xogta/keyring.env '/^ARTIO_KEYRING_KEK/d' # it named them
	key_set forgotten 2>/dev/null || fail "the hex files are gone, and it was not recorded. Run this again"
	rm -f "$KEYS/forgetting"
	warn "a disk or an image that held them may still hold them, and so does every backup of $SECRETS. Destroy those, or rotate the KEKs" ;;
identity )
	on_kms
	trap unlend EXIT
	trap 'exit 130' INT TERM HUP
	if [ "${2:-}" = previous ]; then kms_take previous; set -- -previous; else kms_take current; set --; fi
	kms_conf NAME | put_file "$(lent)/to/identity/name" 0400
	change_set identity -identity "$(lent)/to/identity" "$@" || fail "the login does not open the KEKs now (above); the one there was stays"
	tidy_sets || true
	say "taken; the vault uses it at its next start" ;;
tidy )
	on_kms
	case ${2:-} in "" | set-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]* ) ;; * ) fail "$2 is no name of a key set" ;; esac
	tidy_sets "${2:-}" || fail "that is all of it (above). The vault is as it was"
	[ -n "$(say_old_sets mine 2>&1)" ] || say "no earlier key set is on this host" ;;
rights ) roots_own "$SECRETS" "$ACCOUNT"; set_rights ;;
kms ) kms_name_of "${2:-current}" ;;
left ) if [ -e "$KMS_STATE" ] && [ -e "$KEYS/forgotten" ] && [ ! -e "$KEYS/forgetting" ] && [ -z "$(hex_here)" ]; then echo none; else echo some; fi ;;
took ) cat "/etc/xogta/key-custody-$VAULT.took" 2>/dev/null || true ;;
digest ) set_digest ;;
id ) vault_db "$SECRETS/dsn" "SELECT vault_id FROM vault_state" ;;
copy )
	# By name, so that nothing else that is ever left there goes along, and each only
	# as what it should be.
	set -- etc/xogta/keyring/dsn etc/xogta/keyring/api-token etc/xogta/keyring/restricted-capability \
		etc/xogta/keyring.env etc/xogta/keyring-db.env etc/xogta/keyring-pg.env
	if [ -e "$KMS_STATE" ]; then
		all_in_set && files=$(set_files) || fail "the key set in use is not whole; nothing was copied"
		# shellcheck disable=SC2086 # one name to a word
		set -- "$@" $files
	fi
	! grep -Eq '^ARTIO_KEYRING_KEK(_RESTRICTED)?(_PRIOR)?=' /etc/xogta/keyring.env || fail "/etc/xogta/keyring.env holds a KEK itself; nothing was copied"
	tar_of "$@" ;;
state )
	if [ -e "$KMS_STATE" ]; then
		set_state "${2:-}"
		[ -z "$(hex_here)" ] || say "keys: in hex files as well, which need no KMS (estate.sh key-custody keyring forget)"
	else
		say "keys: hex files"
	fi ;;
* ) sed -n '2,35p' "$0"; exit 2 ;;
esac
