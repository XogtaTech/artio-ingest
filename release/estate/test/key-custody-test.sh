#!/bin/sh
# estate.sh key-custody and restore: what they refuse, what they send to which host, that
# what is lent is taken back however a command ends, and that no copy is lost. The keys
# themselves are moved in key-custody-estate.sh, on real hosts.
#
#   release/estate/test/key-custody-test.sh
#
# Needs sh, awk and openssl. ssh is a stand-in that answers for the two hosts and
# records what each was asked to do; nothing else is contacted.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$HERE/cut.sh"
T=$(mktemp -d); trap 'rm -r "${T:?}"' EXIT
mkdir -p "$T/bin" "$T/state"
for k in one two; do
	mkdir -p "$T/kms/$k/custodian" "$T/kms/$k/keyring"
	echo "S=secret-of-$k" | tee "$T/kms/$k/custodian/kms.env" >"$T/kms/$k/keyring/kms.env"
	printf 'KMS=vault-transit\nKEY_OPERATIONAL=transit/a\nKEY_RESTRICTED=transit/b\n' >"$T/kms/$k/kms.conf"
	echo "artio-approver-v1.AbCdEfGhIjKlMnOp$k.sig" >"$T/kms/$k/approver.pub"
done
cat >"$T/bin/ssh" <<'SSH'
#!/bin/sh
in=$(mktemp); cat >"$in"
for a in "$@"; do last=$a; case $a in root@*) host=${a#root@} ;; esac; done
act=$(printf '%s\n' "$last" | sed -n 's/^env .*ACT=\([a-z]*\).*/\1/p')
did() { echo "$1" >>"$FAKE/log"; }
rc() { cat "$FAKE/rc-$1" 2>/dev/null || echo 0; }
# mine: whether the word that the step names is the lock's, as the host itself would tell.
mine() {
	w=$(printf '%s\n' "$last" | sed -n -e "s/.*grep -q '^\([0-9a-f]*\) '.*/\1/p" -e 's/.*KEY_CUSTODY_LOCK=\([0-9a-f]*\) .*/\1/p' | head -n 1)
	[ -n "$w" ] && [ "$(cut -d' ' -f1 "$FAKE/lock/owner" 2>/dev/null)" = "$w" ]
}
# as_sent: the command itself, on a directory of ours. pgrep and /proc are the test's.
as_sent() {
	printf '%s\n' "$last" | sed -e "s#/run/xogta/key-custody-keyring#$FAKE/lock#g" -e "s#/run/xogta#$FAKE/run#g" -e "s#/proc/#$FAKE/proc/#g" |
		PATH="$FAKE/host-bin:$PATH" sh
}
case $last in *xogta-answer* )
	[ ! -e "$FAKE/greets" ] || printf 'Welcome to this host.\n\n'
	case $last in *"key-custody.sh copy >"* ) ;; * ) echo xogta-answer ;; esac ;;
esac
case $act in
	facts ) # as pg_facts says it, of a pair in order
		is=$(cat "$FAKE/state-$host"); up=yes; [ "$is" != down ] || { is=standby up=no; }
		printf 'kind=%s\nup=%s\nsys=1\nseg=16777216\ntl=1\nend=0/3000100\ndid=0/3000100\nhist=\nlast=now\nlog=ok\nstartable=yes\nfollows=streaming\n' "$is" "$up"
		[ "$host" != vaulthost ] || [ "$is" = none ] || echo dsn=localhost:5432
		exit ;;
	sums ) printf '2 aa\n3 bb\nmark\n'; exit ;;
	tail ) echo commits=0; exit ;;
	fingerprint ) cat "$FAKE/rows-$host"; exit "$(rc fingerprint)" ;;
	day ) cat "$FAKE/day-$host" 2>/dev/null; exit 0 ;;
esac
case $last in
	*"rm -f /run/xogta/failed-keyring" ) [ ! -e "$FAKE/begins-late" ] || { rm "$FAKE/begins-late"; mkdir "$FAKE/lock"; echo "0a1b late@elsewhere now" >"$FAKE/lock/owner"; } ;;
	*"install.sh --role keyring"* ) as_sent; exit ;;
	*"key-custody.sh id" ) cat "$FAKE/vault-id" ;;
	*"key-custody.sh kms "* ) [ ! -e "$FAKE/silent" ] || exit 255; cat "$FAKE/kms-${last##* }" 2>/dev/null; exit 0 ;;
	*"key-custody.sh took" ) echo 7 ;;
	*"key-custody.sh left" ) cat "$FAKE/left" 2>/dev/null || exit 2 ;;
	*"key-custody.sh digest" ) cat "$FAKE/kms-digest" ;;
	*"key-custody.sh copy >"* ) did copy; [ -d "$FAKE/host" ] || exit 1; echo xogta-answer; if [ -e "$FAKE/odd.tar" ]; then cat "$FAKE/odd.tar"; else tar -C "$FAKE/host" -cf - etc; fi | openssl base64; exit ;;
	*"key-custody.sh request "* ) did "${last##*key-custody.sh }"; echo '{"a request"}'; exit "$(rc request)" ;;
	*key-custody.sh* )
		c=${last##*key-custody.sh }
		case $c in check* | asked | state* ) ;; * ) mine || { did "no lock: $c"; exit 1; } ;; esac
		did "$c"
		[ "$c" != move ] || [ ! -e "$FAKE/slow" ] || { : >"$FAKE/moving"; sleep 5; }
		[ ! -e "$FAKE/changes-$c" ] || cp "$FAKE/changes-$c" "$FAKE/kms-digest"
		[ ! -e "$FAKE/then-$c" ] || cp "$FAKE/then-$c" "$FAKE/kms-current" # where the command leaves the vault
		exit "$(rc "${c%% *}")" ;;
	*"mkdir -p '/run/xogta/key-custody"* )
		mine || exit 1
		p=$(printf '%s' "$last" | sed -n "s#.*mkdir -p '/run/xogta/key-custody-keyring/\([^']*\)'.*#\1#p")
		case $last in *"tar -C"* ) did "lend:$p:$(tar -xOf "$in" ./kms.env | sed 's/.*of-//')" ;; esac
		exit "$(rc lend)" ;;
	*"mkdir -m 0700 /run/xogta/key-custody-keyring "* ) # one at a time: the directory is the lock
		[ "$(rc lock)" = 0 ] || exit 255
		as_sent ;;
	"if ! "*"rm -rf /run/xogta/key-custody-keyring"* )
		[ ! -e "$FAKE/silent-end" ] || exit 255
		as_sent | tee "$FAKE/answer"; ! grep -q xogta-gone "$FAKE/answer" || did takeback ;;
	*"pgrep -af "* ) cat "$FAKE/running" 2>/dev/null; exit 0 ;;
	*"/run/xogta/key-custody-keyring/owner"* ) as_sent | grep -vx xogta-answer; exit 0 ;;
	# A restore: that the host has no vault, the copy, the logins, the check, and into place.
	*"&& { test -s "* ) cat "$FAKE/has-a-vault" ;;
	*"mkdir /etc/xogta/restore-keyring.new"* ) did "copy:$(tar -tf "$in" | grep -c 'identity/kms.env\|identity/secret')" ;;
	*"mkdir -p '/etc/xogta/restore-keyring.new"* )
		did "login:$(printf '%s' "$last" | sed -n "s#.*mkdir -p '.*/active/\([a-z]*\)/identity/\.'.*#\1#p"):$(tar -xOf "$in" ./kms.env | sed 's/.*of-//')" ;;
	"sh -s" ) did "check:$(sed -n 's/.*THROUGH=\([a-z]*\).*/\1/p' "$in" | head -n 1)"; exit "$(rc opens)" ;;
	*"mv /etc/xogta/restore-keyring.new/etc"* ) did place ;;
	*"rm -rf /etc/xogta/restore-keyring.new" ) did cleared ;;
esac
SSH
chmod +x "$T/bin/ssh"
mkdir -p "$T/host-bin" "$T/proc/7"
cat >"$T/host-bin/pgrep" <<'PG'
#!/bin/sh
case $* in
	*install* ) [ -d "$FAKE/lock" ] && : >"$FAKE/locked-first"; [ -e "$FAKE/installing" ] ;;
	* ) [ -e "$FAKE/running" ] && echo 77 ;;
esac
PG
chmod +x "$T/host-bin/pgrep"
a64=$(printf %064d 1) b64=$(printf %064d 2); echo $a64 >"$T/kms-digest"
S="$T/host/etc/xogta/keyring/kms/set-1/current"
mkdir -p "$S/identity"
echo state >"$T/host/etc/xogta/keyring-kms.env"; echo wrapped >"$S/operational.1"; echo one >"$S/identity/name"
ln -s set-1 "$T/host/etc/xogta/keyring/kms/active"
one=11111111-1111-1111-1111-111111111111 other=22222222-2222-2222-2222-222222222222
echo $one >"$T/vault-id"
# What the vault host's own key-custody.sh would answer to "digest".
# shellcheck disable=SC1091,SC2016 # lib.sh is beside the roles; the function is run there
digest=$(. "$HERE/../lib.sh" >/dev/null 2>&1; files_digest "$T/host" "$(cd "$T/host" && find etc/xogta \( -type f -o -type l \) | LC_ALL=C sort)")
cat >"$T/inventory" <<INV
ESTATE_NAME=t
VERSION=1
SSH_USER=root
KMS_DIR=$T/kms
HOSTS="
kr   keyring  vaulthost  10.0.0.11
krsb standby  sbhost     10.0.0.12  STANDBY_OF=keyring
"
INV
fails=0
good() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
estate() { FAKE=$T PATH="$T/bin:$PATH" INVENTORY=$T/inventory ESTATE_STATE=$T/state sh "$HERE/../estate.sh" "$@"; }
# try <what> <expected actions> <text or ""> <command>...: for the keyring. With SB= and
# ROWS=, the standby's state and rows, and the KMSs it is on in kms-current and kms-previous.
try() {
	t_what=$1 t_want=$2 t_text=$3; shift 3
	echo primary >"$T/state-vaulthost"; echo "${SB:-standby}" >"$T/state-sbhost"
	echo d41d8cd98f00b204e9800998ecf8427e >"$T/rows-vaulthost"; echo "${ROWS:-d41d8cd98f00b204e9800998ecf8427e}" >"$T/rows-sbhost"; : >"$T/log"
	case ${ROWS:-} in ERROR* ) echo "$ROWS" >"$T/rows-vaulthost" ;; esac
	SB="" ROWS="" # a shell keeps what stands before a function's name
	out=$(estate key-custody keyring "$@" 2>&1) || true
	got=$(tr '\n' ' ' <"$T/log" | sed 's/ $//')
	if [ "$got" = "$t_want" ] && printf '%s\n' "$out" | grep -qF -- "$t_text"; then good "$t_what"; return; fi
	bad "$t_what: did '$got', want '$t_want' and '$t_text'"; printf '%s\n' "$out" | sed 's/^/     /'
}
lent="lend:to/identity/.:one"
try "a KMS that KMS_DIR lacks" "" "no $T/kms/three/kms.conf" move three
try "a name that leaves KMS_DIR" "" "which KMS" move ../kms/one
mv "$T/kms/one/keyring" "$T/kms/one/k"
try "a KMS without the vault's login" "" "a login of keyring" move one
mv "$T/kms/one/k" "$T/kms/one/keyring"
echo one >"$T/then-move"
try "a move" "$lent lend:to/custodian:one move takeback copy" "keyring: moved" move one
rm "$T/then-move"; : >"$T/kms-current"
printf '%s' "$out" | grep -q 'new people wait until it is up. It took 7 s the last time' && good "says before it how long that takes" || bad "says how long that takes: $out"
grep -q 'key-custody keyring move: from files to one, approver AbCd-EfGh-IjKl-MnOp' "$T/state/fence-audit.log" && grep -q 'key-custody keyring move: done' "$T/state/fence-audit.log" && good "and the log has what, the approver, and how it ended" || bad "the log: $(cat "$T/state/fence-audit.log")"
echo 1 >"$T/rc-move"
try "a move that fails gives the logins back" "$lent lend:to/custodian:one move takeback" "the move did not go through" move one
tail -n 1 "$T/state/fence-audit.log" | grep -q 'did not go through' && good "and is in the log as that" || bad "the log says $(tail -n 1 "$T/state/fence-audit.log")"
rm "$T/rc-move"; echo 1 >"$T/rc-lend"
try "a send that breaks off gives them back too" takeback "could not send" move one
rm "$T/rc-lend"
SB=down try "no standby, no move" "" "Nothing has been changed" move one
ROWS=other try "a standby with other rows, no move" "" "nothing has been moved" move one
echo one >"$T/kms-current"
ROWS=other try "check asks both sides" "check" "keep the old copies" check
try "a clean check" "check copy" "clean, on the primary and the standby" check
echo 1 >"$T/rc-check"
try "nothing is destroyed unless the vault's check is clean" "check forget" "the old copies stay" forget
rm "$T/rc-check"
ROWS=other try "nothing is destroyed unless the standby's is" "check forget" "the old copies stay" forget
try "forget names the copy it was given first, and takes another after" "check forget copy forget $digest copy takeback" "" forget
echo "abc keys-keyring-2026.enc operational.1" >"$T/state/kr/keys-keyring.copies"
try "it names the copies that backup-keys made, before it destroys anything" "check forget copy forget $digest copy takeback" "  keys-keyring-2026.enc" forget
rm "$T/state/kr/keys-keyring.copies"
# A copy is of files with plain names, and of the one link that a key set has.
odd_copy() { # odd_copy <what> <python for the member m, with the data b"x">
	python3 -c 'import io, sys, tarfile
t = tarfile.open(sys.argv[1], "w"); m = tarfile.TarInfo("etc/xogta/keyring/x"); m.size = 1
exec(sys.argv[2]); t.addfile(m, io.BytesIO(b"x")); t.close()' "$T/odd.tar" "$2"
	was=$(find "$T/state" | sort | cksum); try "a copy from the host with $1" "check copy" "sent a copy with something in it that no vault has" check; [ "$(find "$T/state" | sort | cksum)" = "$was" ] || bad "a copy with $1 left something: $(find "$T/state" -name '*new*')"; rm "$T/odd.tar"
}
odd_copy "a way out of it" 'm.name = "etc/xogta/../../out"'
odd_copy "a whole path" 'm.name = "/etc/out"'
odd_copy "a file of another place" 'm.name = "home/out"'
odd_copy "a link" 'm.type = tarfile.SYMTYPE; m.linkname = "/etc/passwd"; m.size = 0'
odd_copy "a link whose line looks like the good one" 'm.type = tarfile.SYMTYPE; m.linkname = "/tmp/ etc/xogta/keyring/kms/active -> set-ab12"; m.size = 0'
odd_copy "a link to a set that leads out" 'm.type = tarfile.SYMTYPE; m.name = "etc/xogta/keyring/kms/active"; m.linkname = "set-1/../../../out"; m.size = 0'
# Two hosts that say the same and answer nothing: a greeting, and a query that fails.
touch "$T/greets"; echo 1 >"$T/rc-fingerprint"
try "two failed questions are no two equal answers" "check forget" "the old copies stay" forget
rm "$T/rc-fingerprint"
ROWS="ERROR: canceling statement" try "nor is one that is no answer" "check forget" "the old copies stay" forget
rm "$T/greets"

try "a request for a move" "lend:to/identity/.:two request switch takeback" "The approver of one signs it" request two
[ "$(cat "$T/state/kr/request-keyring-switch")" = '{"a request"}' ] && good "is kept beside the vault's copy" || bad "the request was not kept"
echo signed >"$T/approval"
try "no approval, no switch" "" "no approval in" switch two "$T/none"
two="lend:to/identity/.:two lend:to/custodian:two"
echo two >"$T/then-switch"
try "a switch" "$two switch takeback copy" "keyring: on two" switch two "$T/approval"
echo one >"$T/kms-current"; echo 1 >"$T/rc-switch"
try "a switch that went through, and a check after it that failed" "$two switch takeback copy" "the vault is on two now" switch two "$T/approval"
tail -n 1 "$T/state/fence-audit.log" | grep -q "failed after its key sets had changed; the vault is on two" && good "is in the log as that" || bad "the log says $(tail -n 1 "$T/state/fence-audit.log")"
echo one >"$T/kms-current"; rm "$T/then-switch"
try "one that did not is not taken for it" "$two switch takeback" "did not go through to its end" switch two "$T/approval"
rm "$T/rc-switch"
SB=down try "none while the pair is not in order" "" "Nothing has been changed" switch two "$T/approval"
SB=down try "and none back" "" "Nothing has been changed" back
echo two >"$T/kms-current"; echo one >"$T/kms-previous"
try "a new key is wrapped by both custodians, and in the copy before it is used" "lend:to/custodian:two lend:previous/custodian:one add operational copy use takeback" "" add operational
try "a third KMS is refused, with the way to retire the one before" "" "Retire it first: estate.sh key-custody keyring request-retire" request three
echo none >"$T/left"; was=$(cat "$T/state/fence-audit.log")
try "forget with nothing left to destroy says so, and how the KMS before is given up" "" "nothing left to destroy: forget has run here before, and the keys are in two. Nothing was changed. To give up one, the KMS before this one: estate.sh key-custody keyring request-retire" forget
[ "$(cat "$T/state/fence-audit.log")" = "$was" ] && good "  and the operator's log has no line of it" || bad "the log: $(tail -n 1 "$T/state/fence-audit.log")"; rm "$T/left"
try "the login of the previous KMS, renewed" "lend:to/identity/.:one identity previous takeback copy" "" identity one
try "and of the one in use" "lend:to/identity/.:two identity takeback copy" "" identity two
mkdir -p "$T/kms/three"; cp -R "$T/kms/one/." "$T/kms/three/"
try "a KMS the vault is not on is no renewal" "" "To move there" identity three
touch "$T/silent"; try "a host that does not say which KMS it is on" "" "Nothing has been changed" add operational; rm "$T/silent"
try "back" "back takeback copy" "" back
try "a request to retire" "request retire takeback" "The approver of one signs it" request-retire
try "retire" "retire takeback copy" "" retire "$T/approval"
try "remove takes one key's name" "" "usage" remove "x;y"
echo 1 >"$T/rc-add"; try "a key that was not made is not used" "lend:to/custodian:two lend:previous/custodian:one add dek takeback" "its keys are as they were" add dek; rm "$T/rc-add"

# A host that greets at a login: the greeting is no part of an answer.
touch "$T/greets"
try "on a host that greets, a new key" "lend:to/custodian:two lend:previous/custodian:one add operational copy use takeback" "" add operational
try "on a host that greets, a request" "request retire takeback" "The approver of one signs it" request-retire
[ "$(cat "$T/state/kr/request-keyring-retire")" = '{"a request"}' ] && good "which is the request alone" || bad "the request: $(cat "$T/state/kr/request-keyring-retire")"
rm "$T/greets"

# The copy may be the only one: it is of one vault, and no copy of it is lost.
kept() { find "$T/state/kr" -maxdepth 1 -name 'copy-keyring*' | wc -l | tr -d ' '; }
was=$(kept)
try "a check with nothing new" "check copy" "clean" check
! printf '%s\n' "$out" | grep -q "loop detected" && [ "$(kept)" = "$was" ] && good "makes no other copy" || bad "$(kept) copies, there were $was"
echo rotated >"$S/operational.1"
try "a check after a rotation" "check copy" "clean" check
[ "$(kept)" = $((was + 1)) ] && grep -qr '^wrapped$' "$T"/state/kr/copy-keyring.*/etc && good "keeps the copy from before it" || bad "the older copy is gone"
echo $other >"$T/vault-id"; echo another >"$S/operational.1"
try "a copy of another vault is not replaced" "check" "may be the only copy of that vault" check
grep -q rotated "$T/state/kr/copy-keyring/etc/xogta/keyring/kms/active/current/operational.1" && good "and is as it was" || bad "the copy was replaced"
echo $one >"$T/vault-id"; echo wrapped >"$S/operational.1"

mv "$T/host" "$T/gone"
try "nothing is destroyed when no copy could be made" "check forget copy takeback" "could not copy" forget
mv "$T/gone" "$T/host"

# A lost host. The copy has the key sets of both KMSs and no login; those come from KMS_DIR.
cp -R "$T/host/etc/xogta/keyring/kms/set-1/current" "$T/host/etc/xogta/keyring/kms/set-1/previous"
echo two >"$S/identity/name"
mkdir -p "$T/host/etc/xogta/keyring"; echo x >"$T/host/etc/xogta/keyring/dsn"
try "a copy with the previous KMS" "check copy" "clean" check
restores() { # restores <what> <expected actions> <text> [<argument>]
	r_what=$1 r_want=$2 r_text=$3; shift 3
	echo none >"$T/state-vaulthost"; echo primary >"$T/state-sbhost"; : >"$T/log"
	out=$(estate restore keyring "$@" 2>&1) || true
	got=$(tr '\n' ' ' <"$T/log" | sed 's/ $//')
	if [ "$got" = "$r_want" ] && printf '%s\n' "$out" | grep -qF -- "$r_text"; then good "$r_what"; return; fi
	bad "$r_what: did '$got', want '$r_want' and '$r_text'"; printf '%s\n' "$out" | sed 's/^/     /'
}
echo no >"$T/has-a-vault"
sent="copy:0 login:current:two login:previous:one"
restores "a restore opens the keys there before it puts anything in place" "$sent check:current place" "Next: ONLY=kr sh estate.sh install"
restores "and through the previous KMS" "$sent check:previous place" "Next: ONLY=kr" --through=previous
echo 1 >"$T/rc-opens"
restores "keys that do not open change nothing, and the other way is named" "$sent check:current cleared" "estate.sh restore keyring --through=previous"
rm "$T/rc-opens"; mv "$T/kms/two" "$T/kms/2"
restores "the logins of the KMS in use are missing: refused before anything is sent" "" "Nothing has been changed"
restores "the previous KMS does not need them" "copy:0 login:previous:one check:previous place" "Next: ONLY=kr" --through=previous
mv "$T/kms/2" "$T/kms/two"
echo yes >"$T/has-a-vault"; restores "a host that has a vault" "" "has a keyring already"
: >"$T/has-a-vault"; restores "one that does not say whether it has" "" "does not say whether it has a keyring"

an_install() { FAKE=$T PATH="$T/bin:$PATH" INVENTORY=$T/inventory ESTATE_STATE=$T/state sh "$HERE/../estate.sh" install >"$T/out" 2>&1; }
# Two at once, whoever starts them, and one that was cut short.
mkdir "$T/lock"; echo "0a1b somebody@elsewhere 2026-01-01T00:00:00Z" >"$T/lock/owner"; echo one >"$T/kms-current"; : >"$T/kms-previous"
try "a second command of a vault does not begin" "" "was cut short: somebody@elsewhere 2026-01-01T00:00:00Z" move one
try "nor one that lends nothing" "" "another key-custody command is at work on kr" back
[ -d "$T/lock" ] && good "and what the first one has stays" || bad "a refused command took the first one's directory"
echo "77 sh /opt/xogta/keyring/current/role/key-custody.sh move" >"$T/running"
try "it is not cleared while one runs" "" "a command is running on kr" clear
an_install && bad "an install beside a key-custody command" ||
	{ grep -q "somebody@elsewhere.*Nothing has been installed" "$T/out" && good "nor does an install begin beside it" || bad "an install: $(cat "$T/out")"; }
out=$(ONLY=krsb an_install; cat "$T/out")
case $out in *"key-custody command"* ) bad "an install that leaves the vault's host out is held up: $out" ;; * ) good "one that leaves the vault's host out is not held up by it" ;; esac
rm "$T/running"; try "and is when none does" "takeback" "what this left: somebody@elsewhere" clear
try "nothing to clear" "" "nothing to clear" clear

# A lock that says nothing of whose it is: /run was full, or a login came late.
for state in "no owner" "an empty one"; do
	mkdir -p "$T/lock/to"; [ "$state" = "no owner" ] || : >"$T/lock/owner"
	try "a lock with $state keeps a second command away" "" "it does not say whose" back
	an_install && bad "an install beside a lock with $state" || { grep -q "it does not say whose. Nothing has been installed" "$T/out" && good "and an install" || bad "an install: $(cat "$T/out")"; }
	try "and goes when it is cleared" "takeback" "gone from kr" clear
	[ ! -e "$T/lock" ] && good "with its directory" || bad "the lock is still there"
done
printf 'A=b\0KEY_CUSTODY_LOCK=0a1b\0' >"$T/proc/7/environ"; mkdir "$T/lock"; echo "0a1b somebody@elsewhere now" >"$T/lock/owner"
try "it is not cleared while something that the command started is there" "" "STILL RUNNING on kr (process 7)" clear
echo "0c2d another@elsewhere now" >"$T/lock/owner"
try "what another command started does not keep it" "takeback" "gone from kr" clear; rm "$T/proc/7/environ"
mkdir "$T/lock"; echo "0a1b somebody@elsewhere now" >"$T/lock/owner"
printf '#!/bin/sh\necho x >>"$FAKE/sums"; wc -l <"$FAKE/sums"\n' >"$T/host-bin/cksum"; chmod +x "$T/host-bin/cksum"
try "a lock that another command takes in the meantime stays" "" "nothing was cleared" clear; rm "$T/host-bin/cksum"
[ -e "$T/lock/owner" ] && good "with its owner" || bad "another command's lock was removed"; rm -r "$T/lock"
: >"$T/installing"; try "no command begins while an install works on the host" "" "an install is at work on kr" back; rm "$T/installing"
[ -e "$T/locked-first" ] && [ ! -e "$T/lock" ] && good "which it asks with the lock in its hands, and then gives it back" || bad "it looked for an install before it had the lock, or kept it"
# The other way round: it begins after the install has asked for the lock, and before the role.
: >"$T/begins-late"; an_install && bad "an install beside a command that began late" || { grep -q "a key-custody command of keyring has begun on this host" "$T/out" && grep -q "install failed on:.*kr.keyring" "$T/out" && good "the role is not installed beside a command that began after the install asked" || bad "a command that began late: $(tail -n 12 "$T/out")"; }
[ -d "$T/lock" ] && good "and that command keeps its lock" || bad "the install took the lock away"; rm -rf "${T:?}/lock"
printf '#!/bin/sh\nexit 1\n' >"$T/host-bin/grep"; chmod +x "$T/host-bin/grep" # nothing that is written can be read
try "a host that cannot write the owner" "" "is /run full" back; rm "$T/host-bin/grep"
[ ! -e "$T/lock" ] && good "keeps no lock" || bad "a lock with no owner is left"

# The connection breaks while the host works: ssh ends, and the command there does not.
echo two >"$T/then-switch"; : >"$T/running"; echo 255 >"$T/rc-switch"; echo one >"$T/kms-current"; : >"$T/kms-previous"
try "a connection that breaks in a switch: how it ended is not known" "$two switch" "STILL RUNNING on kr" switch two "$T/approval"
tail -n 1 "$T/state/fence-audit.log" | grep -q "switch: NOT KNOWN how it ended" && good "and is in the log as that" || bad "the log says $(tail -n 1 "$T/state/fence-audit.log")"
try "a second command does not begin beside it" "" "another key-custody command is at work" back
rm "$T/running" "$T/then-switch"; try "it is cleared when that has ended" "takeback" "estate.sh key-custody keyring check" clear
touch "$T/silent-end"; try "nor is it known when the host is silent" "$two switch" "and the command may still be running there" switch two "$T/approval"
rm "$T/silent-end" "$T/rc-switch"; try "which is cleared, too" "takeback" "gone from kr" clear
echo "one" >"$T/kms-current"; echo $a64 >"$T/kms-digest"; echo $b64 >"$T/changes-remove operational.1"; echo 1 >"$T/rc-remove"
try "a removal that is done, and a restart after it that failed" "remove operational.1 takeback copy" "the key sets HAVE changed" remove operational.1
rm "$T/changes-remove operational.1" "$T/rc-remove"
echo 1 >"$T/rc-lock"; try "a host that does not answer is no free one" "" "kr did not answer" back; rm "$T/rc-lock"
# What the KMS that is given up still opens.
echo two >"$T/kms-current"; echo one >"$T/kms-previous"
try "retire names the older copies that the KMS still opens" "retire takeback copy" "copy-keyring." retire "$T/approval"

# Ctrl-C while the vault host works.
: >"$T/slow"; rm -rf "${T:?}/lock"; : >"$T/kms-current"; cp "$T/rows-vaulthost" "$T/rows-sbhost"; echo primary >"$T/state-vaulthost"; echo standby >"$T/state-sbhost"; : >"$T/log"
FAKE=$T PATH="$T/bin:$PATH" INVENTORY=$T/inventory ESTATE_STATE=$T/state sh "$HERE/../estate.sh" key-custody keyring move one >/dev/null 2>&1 &
pid=$!
n=0; until [ -e "$T/moving" ] || [ $n -ge 50 ]; do n=$((n + 1)); sleep 0.1; done
kill -TERM "$pid"; wait "$pid" 2>/dev/null || true
if grep -q takeback "$T/log"; then good "an interrupted move gives the logins back"; else bad "an interrupted move left the logins"; fi

# Where a KMS is, and by which CA: what push says of the logins here, and what an upgrade compares on a host. For
# each provider, and nothing of a login. key-custody-estate.sh has the names from the providers themselves.
six="VAULT_CACERT RANGER_KMS_CACERT AWS_CA_BUNDLE AZURE_KMS_CACERT GOOGLE_KMS_CACERT KRB5_CONFIG"
mkdir -p "$T/six/k/keyring"; { for n in $six; do echo "$n=@$n.file"; done; echo 'VAULT_SECRET_ID_FILE=@secret-id'; echo 'GOOGLE_APPLICATION_CREDENTIALS=@account.json'; echo 'VAULT_ADDR=https://x'; } >"$T/six/k/keyring/kms.env"
for n in $six; do echo "ca of $n" >"$T/six/k/keyring/$n.file"; done; echo s >"$T/six/k/keyring/secret-id"; echo j >"$T/six/k/keyring/account.json"
said=$( (as_owner_of() { shift 3; "$@"; }; eval "$(cut_out "$HERE/../lib.sh" '^kms_plain() {')"; kms_plain "$T/six/k/keyring") | sort | xargs)
if [ "$said" = "$( (echo kms.env; echo name; for n in $six; do echo "$n.file"; done) | sort | xargs)" ]; then good "a host compares the CA and the Kerberos configuration of each provider, and no login"; else bad "what a host compares of a login: $said"; fi
# shellcheck disable=SC2034 # read by kms_digests
said=$(KMS_DIR=$T/six; eval "$(cut_out "$HERE/../estate.sh" '^kms_digests() {')"; kms_digests)
want=$(cd "$T/six/k/keyring" && for f in kms.env $six; do [ "$f" = kms.env ] || f=$f.file; openssl dgst -sha256 -r <"$f" | cut -d' ' -f1; done | sort -u)
if [ "$said" = "$want" ]; then good "and push brings the digests of the same"; else bad "push brings other digests than those: $(echo "$said" | wc -l)"; fi
# Google's file is one of them when it is for a federation: it names where the token is, and has no key in it.
plain() { (as_owner_of() { shift 3; "$@"; }; eval "$(cut_out "$HERE/../lib.sh" '^kms_plain() {')"; kms_plain "$T/six/k/keyring") | grep -c '^account.json$' || true; }
# shellcheck disable=SC2034 # the same
brings() { (KMS_DIR=$T/six; eval "$(cut_out "$HERE/../estate.sh" '^kms_digests() {')"; kms_digests) | grep -c "$(openssl dgst -sha256 -r <"$T/six/k/keyring/account.json" | cut -d' ' -f1)" || true; }
printf '{\n  "type": "service_account",\n  "private_key": "x"\n}\n' >"$T/six/k/keyring/account.json"; a_key="$(plain)/$(brings)"
printf '{\n  "type":\n    "external_account",\n  "credential_source": {"file": "/run/token", "format": {"type": "text"}}\n}\n' >"$T/six/k/keyring/account.json"
[ "$a_key/$(plain)/$(brings)" = 0/0/1/1 ] && good "and Google's file, when it is for a federation and holds no key, on however many lines its type is" || bad "Google's file: $a_key/$(plain)/$(brings)"
# The keyring's day at work, on either host: an install changes nothing on any.
rm -rf "$T/lock" "$T/running"
for h in vaulthost sbhost; do
	echo at-work >"$T/day-$h"; : >"$T/log"
	if an_install; then bad "an install while the keyring's day is at work on $h"; else grep -q "its day, the clean-up and the dump, is at work on kr.*Nothing has been installed" "$T/out" && ! grep -q "install.sh --role" "$T/log" && good "the keyring's day is at work on $h: an install says so, and begins nothing" || bad "the day at work on $h: $(tail -n 3 "$T/out")"; fi
	rm "$T/day-$h"
done
[ "$fails" = 0 ] || exit 1
