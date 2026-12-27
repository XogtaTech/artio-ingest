#!/bin/sh
# What "status" and "verify" say of a vault's database: a primary with no
# standby, or one that does not listen on the estate address, is called out and
# fails verify. The hosts are stubbed: PostgreSQL's answers are lines here.
#
#   release/estate/test/pair-check-test.sh
#
# Needs sh, openssl and jq.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
cd "$T"
cat >estate.inventory <<'INV'
ESTATE_NAME=lab
VERSION=1.0.0
TRANSPORT=wireguard
HOSTS="
kr     keyring  203.0.113.11  10.0.0.11
kr-sb  standby  203.0.113.12  10.0.0.12  STANDBY_OF=keyring
src    source   203.0.113.13  10.0.0.13
"
INV
mkdir bin estate-state etc
echo THIS_BIND_IP=10.0.0.11 >etc/kr; echo THIS_BIND_IP=10.0.0.12 >etc/kr-sb
# ssh runs the databases' script here, as the host it was sent to; the check
# of the secrets passes.
cat >bin/ssh <<STUB
#!/bin/sh
case \$* in *203.0.113.11*) H=kr ;; *203.0.113.12*) H=kr-sb ;; *) H=src ;; esac
export H; s=\$(cat)
# What estate.sh asks to know whose vault it is: one history, and nobody has more.
case \$* in *ANSWER=xogta-answer* )
	[ \$H = kr ] || [ -e "$T/no-greeting" ] || echo "Welcome to \$H" # one host greets, one does not
	[ -e "$T/\$H.nomark" ] || echo xogta-answer ;; esac
case \$* in
	*ACT=facts* ) [ ! -e "$T/\$H.away" ] || exit 255; cat "$T/\$H.facts"; [ ! -e "$T/\$H.then" ] || mv "$T/\$H.then" "$T/\$H.facts"; exit ;;
	*ACT=sums* ) [ ! -e "$T/\$H.nosums" ] || exit 1; printf '2 aa\n3 bb\nmark\n'; exit ;;
	*ACT=tail* ) echo commits=0; exit ;;
	*ACT=reach* ) if [ -e "$T/\$H.cut" ]; then echo "Connection timed out"; else echo reached; fi; exit ;;
	*ACT=copies* ) [ ! -e "$T/\$H.nocopies" ] || exit 1; [ ! -e "$T/\$H.copies" ] || cat "$T/\$H.copies"; exit ;;
	*ACT=* ) exit ;;
	*readlink\ /opt/xogta* ) [ ! -e "$T/greets" ] || printf 'Welcome to this host.\n\nkeyring updates\n'; [ ! -e "$T/\$H.mute" ] || exit 255
		case \$H in kr ) echo "xogta-release keyring \$(cat "$T/kr.release" 2>/dev/null || echo 1.0.0)" ;; kr-sb ) echo xogta-release standby 1.0.0 ;; * ) echo xogta-release source 1.0.0 ;; esac; exit ;;
	*key-custody.sh*asked* ) cat "$T/\$H.keys" 2>/dev/null || echo rc=0; exit ;;
	*vault-unseal.cred* ) [ ! -e "$T/\$H.quiet" ] || exit 255; [ ! -e "$T/\$H.nokey" ]; exit ;;
esac
case \$*\$s in *SERVICES=* ) for a; do last=\$a; done; eval "export \${last% sh -s}"
	printf '%s' "\$s" | sed "s|/etc/xogta/estate.conf|$T/etc/\$H|; s|/etc/systemd/system|$T/units|; s|/etc/xogta/custody|$T/custody-etc|g" | sh ;;
*pg_stat_wal_receiver* ) [ ! -e "$T/\$H.away" ] || exit 255
	printf '%s' "\$s" | sed "s|/etc/xogta/estate.conf|$T/etc/\$H|; s|/etc/systemd/system/xogta-artio-keyringd|$T/\$H.unit|; s|/var/lib/keyring/resolve.idx|$T/\$H.idx|g; s|/proc/meminfo|$T/meminfo|" | sh ;;
*/opt/xogta/*/current* ) exit ;;
* ) echo ok ;; esac
STUB
mkdir units; READY_PAUSE=0 FOLLOW_PAUSE=0; export READY_PAUSE FOLLOW_PAUSE
printf '#!/bin/sh\nexit 1\n' >bin/psql; chmod +x bin/psql
printf '#!/bin/sh\ncat "%s/$2.is" 2>/dev/null || echo active; [ ! -e "%s/$2.is" ]\n' "$T" "$T" >bin/systemctl
printf '#!/bin/sh\nfor a; do u=$a; done; case $u in */v1/lookup ) cat >"%s/lookup.sent"; printf "{}\\n"; cat "%s/lookup.code" 2>/dev/null || printf 200 ;; *:18091/* ) cat "%s/18091.code" 2>/dev/null || printf 200 ;; * ) cat "%s/custody.code" 2>/dev/null || printf 200 ;; esac\n' "$T" "$T" "$T" "$T" >bin/curl
printf '#!/bin/sh\necho "Started x."; echo "level ERROR: this database has no key_version"; echo "$2.service: Scheduled restart job, restart counter is at 9."\n' >bin/journalctl
printf '#!/bin/sh\ncat "%s/$H.clusters"\n' "$T" >bin/pg_lsclusters
printf '#!/bin/sh\ncat >/dev/null; case "$*" in *"-d keyring"* ) cat "%s/$H.people" 2>/dev/null ;; * ) cat "%s/$H.answer" ;; esac\n' "$T" "$T" >bin/su
printf '#!/bin/sh\ncat "%s/$H.ss"\n' "$T" >bin/ss
printf '#!/bin/sh\ncat "%s/$H.df" 2>/dev/null\n' "$T" >bin/df
chmod +x bin/*; PATH=$T/bin:$PATH; export PATH
echo "17 keyring 5432 online postgres /d /l" >kr.clusters
echo "17 keyring_standby 5432 online,recovery postgres /d /l" >kr-sb.clusters
facts() { printf 'kind=%s\nup=%s\nsys=1\nseg=16777216\ntl=1\nend=0/3000100\ndid=0/3000100\nhist=\nlast=now\nlog=ok\nstartable=yes\nfollows=%s\ndsn=%s\n' "$@"; }
well() {
	facts primary yes "" localhost:5432 >kr.facts; facts standby yes streaming "" >kr-sb.facts
	echo "f|localhost,10.0.0.11|standby1 10.0.0.12 sync|1||9" >kr.answer
	echo "t|localhost,10.0.0.12||0|streaming|9" >kr-sb.answer
	for h in "kr 10.0.0.11" "kr-sb 10.0.0.12"; do
		printf 'LISTEN 0 200 127.0.0.1:5432 0.0.0.0:*\nLISTEN 0 200 %s:5432 0.0.0.0:*\n' "${h#* }" >"${h% *}.ss"
	done
}
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; cat out; fails=$((fails + 1)); fi; }
verify() { rc=0; VERIFY_WAIT=${VERIFY_WAIT:-0} sh "$HERE/../estate.sh" verify >out 2>&1 || rc=$?; echo "$rc"; }
says() { grep -c -- "$1" out || true; }
# disk <host> <KB left> <percent>
disk() { printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/x 100 90 %s %s%% /srv/pg\n' "$2" "$3" >"$1.df"; }

well
check "a pair as it should be passes" "$(verify) $(says 'database keyring: primary, standby1 10.0.0.12 sync$') $(says '<-')" "0 1 0"
# What its host says of the keys in the KMS, asked with every verify.
printf 'keyring: vault-a: opens operational.1\nvault-b, the previous one: WARNING, not retired and it does not open\nrc=0\n' >kr.keys
check "a previous KMS that does not open is said out loud, and is no failure" "$(verify) $(says 'THE PREVIOUS KMS DOES NOT OPEN')" "0 1"
printf 'keyring: vault-a: opens operational.1\nvault-b, the previous one: WARNING, the last CA certificate that its KMS is verified with ends on 2027-01-31\nvault-b, the previous one: opens the same keys\nrc=0\n' >kr.keys
check "  and one whose CA ends soon is not said to be one that does not" "$(verify) $(says 'PREVIOUS KMS DOES NOT OPEN') $(says 'CA certificate .* ends on')" "0 0 1"
printf 'the KMS in use, vault-a, does not open all\nrc=1\n' >kr.keys
check "one in use that does not is a failure" "$(verify) $(says 'does not open the keys of: keyring')" "1 1"
echo 'ssh: connect to host' >kr.keys
check "and so is no answer" "$(verify)" 1
rm kr.keys
# Which release each host is, of which an upgrade that stopped half-way leaves two.
check "each host's release" "$(verify) $(says '^  kr       keyring    1.0.0$') $(says '^  kr-sb    standby    1.0.0$') $(says 'source     1.0.0$')" "0 1 1 1"
echo 0.9.9 >kr.release; check "  one of another release is named, and no failure" "$(verify) $(says '^  kr       keyring    0.9.9  <- the inventory has 1.0.0$')" "0 1"; rm kr.release
touch greets; check "  what a host says at a login is none" "$(verify) $(says 'Welcome\|updates\|the inventory has') $(says '^  kr       keyring    1.0.0$')" "0 0 1"; rm greets
touch kr.mute; check "  of one that does not answer it is not known" "$(verify) $(says '^  kr       keyring    unknown  <- the inventory has 1.0.0$')" "0 1"; rm kr.mute
# The databases are in order, and the service is not.
touch units/xogta-artio-keyringd.service; check "a service that is up and ready" "$(verify) $(says 'every service answers that it is ready')" "0 1"
printf 503 >18091.code; check "  one that is not ready is a failure, with its name and its journal" "$(verify) $(says 'kr  service xogta-artio-keyringd: active, and not ready (503)  <- level ERROR: this database has no key_version$') $(says 'a vault does not serve on: kr ')" "1 1 1"
printf 'the KMS in use, vault-a, does not open all\nrc=1\n' >kr.keys; check "  but not beside a KMS that does not open its keys, which is said already" "$(verify) $(says 'service xogta') $(says 'does not open the keys of: keyring')" "1 0 1"; rm kr.keys 18091.code
echo activating >xogta-artio-keyringd.is; check "  one that ends again and again is a failure" "$(verify) $(says 'service xogta-artio-keyringd: activating  <- level ERROR')" "1 1"; rm xogta-artio-keyringd.is
disk kr 900000000 89; check "a disk that is 89 % full says nothing" "$(verify) $(says 'the disk')" "0 0"
disk kr 9000000 90; check "  at 90 % there is a warning, and no failure" "$(verify) $(says 'keyring: WARNING, the disk under /srv/pg is 90% full, 8789 MB are left')" "0 1"
disk kr-sb 9000 100; check "  one with no room for the log is a failure, on the standby as well" "$(verify) $(says 'database keyring_standby: .* <- THE DISK UNDER /srv/pg IS FULL')" "1 1"
rm kr.df kr-sb.df
touch no-greeting
check "  and with no greeting on either host" "$(verify) $(says 'kr/keyring is the vault.s primary, and kr-sb/keyring_standby follows it')" "0 1"
rm no-greeting; touch kr.nomark
check "an answer that does not begin as ours is no answer" "$(verify) $(says 'what kr/keyring holds could not be read')" "1 1"
rm kr.nomark
# What the keyring needs in memory at its next start: 100 bytes for who is in its index file, 640 for who came after it.
well; : >kr.unit.service; echo "MemTotal: 8388608 kB" >meminfo; head -c 100000 /dev/zero >kr.idx
echo 6000000 >kr.people; check "six million people after the index file, with 8 GB: nothing is said" "$(verify) $(says 'came after its index file')" "0 0"
echo 7000000 >kr.people; check "  seven million: a warning, and no failure" "$(verify) $(says 'keyring: WARNING, about 6999000 people came after its index file was built. .* about 4271 MB .* has 8192: it may not come up. Run estate.sh install')" "0 1"
rm kr.idx; check "  and the same without a file" "$(verify) $(says 'about 7000000 people came after')" "0 1"
dd if=/dev/zero of=kr.idx bs=1 count=0 seek=4500000000 2>/dev/null
echo 45000000 >kr.people; check "  45 million, all in the file: the host needs more memory, and nobody is sent to an install" "$(verify) $(says 'too little memory for its people, about 45000000 of them.*Give it more memory') $(says 'came after its index file')" "0 1 0"; rm kr.idx
echo -1 >kr.people; check "  a table that was never counted says nothing" "$(verify) $(says 'came after its index file')" "0 0"; rm kr.unit.service kr.people meminfo
# The standby's host is asked whether it follows. What does not stay, and what failed, is no "no".
follows='kr/keyring is the vault.s primary, and kr-sb/keyring_standby follows it'
well; cp kr-sb.facts kr-sb.then; facts standby yes no "" >kr-sb.facts
check "a standby that says once that it does not follow is asked again" "$(verify) $(says "$follows") $(says 'rejoin')" "0 1 0"
well; cp kr-sb.facts kr-sb.then; { facts standby yes unknown ""; echo "followswhy=failed: FATAL: sorry"; } >kr-sb.facts
check "  and so is one that could not be asked" "$(verify) $(says "$follows")" "0 1"
well; { facts standby yes unknown ""; echo "followswhy=failed: FATAL: sorry"; } >kr-sb.facts
check "  one that never can be is a failure, with the reason, and nobody is told to copy it" "$(verify) $(says 'could not be asked, .*: failed: FATAL: sorry') $(says 'rejoin')" "1 1 0"
well; facts standby yes no "" >kr-sb.facts; echo attached=sync >>kr.facts
check "  and when both sides differ, it says so" "$(verify) $(says 'has kr-sb/keyring_standby as attached (sync), which says that it is not connected') $(says 'Only if it stays so, run estate.sh rejoin keyring')" "1 1 1"
well; facts standby yes no "" >kr-sb.facts
check "  one that says so each time, and the primary as well, is to be rebuilt" "$(verify) $(says 'kr-sb/keyring_standby does not follow it') $(says 'Run estate.sh rejoin keyring')" "1 1 1"
well
# Postgres can be restarted by the host itself, and a pair in order again a moment later.
echo "f|localhost,10.0.0.11||0||9" >kr.answer
(sleep 4; echo "f|localhost,10.0.0.11|standby1 10.0.0.12 sync|1||9" >kr.answer) & check "a standby that is missing for a moment is asked for again" "$(VERIFY_WAIT=30 verify) $(says 'kr  asks again, for up to a minute: keyring: primary, no standby attached')" "0 1"; wait
well
# After a restart in which the tunnel came second.
echo "LISTEN 0 200 127.0.0.1:5432 0.0.0.0:*" >kr.ss
echo "f|localhost,10.0.0.11||0||9" >kr.answer
echo "t|localhost,10.0.0.12||0||9" >kr-sb.answer
check "a primary that missed the estate address fails verify" "$(verify) $(says 'error: .*: kr kr-sb')" "1 1"
check "  it says no standby is attached" "$(says 'kr .*no standby attached  <- NO SYNCHRONOUS STANDBY: the vault does not mint')" 1
check "  and where it does not listen, and what to restart" "$(says 'DOES NOT LISTEN on 10.0.0.11:5432.*systemctl restart postgresql@17-keyring$')" 1
check "  and that the standby follows nobody" "$(says 'kr-sb .*standby, not connected to its primary, WITHOUT A GATE.*  <-')" 1
sh "$HERE/../estate.sh" status >out 2>&1
check "status says the same" "$(says 'DOES NOT LISTEN on 10.0.0.11:5432')" 1
well; echo "f|localhost,10.0.0.11|standby1 10.0.0.12 async|0||9" >kr.answer
check "a standby that is not synchronous fails too" "$(verify) $(says 'NO SYNCHRONOUS STANDBY')" "1 1"
well; : >kr.answer; facts primary no "" localhost:5432 >kr.facts
check "and a database that is down, with what to run" "$(verify) $(says 'kr/keyring is the vault.s primary, and is stopped')$(says 'Run estate.sh rejoin keyring, which starts it, or estate.sh promote keyring')" "1 11"
well; echo "f|localhost,10.0.0.11|standby1 10.0.0.12 sync|1||0" >kr.answer
check "a database that runs without our settings fails, with what mends it" "$(verify) $(says 'kr .*NONE OF THE SETTINGS IN /etc/postgresql/17/keyring/conf.d IS IN FORCE.*run estate.sh install')" "1 1"
# After a failover the primary is the cluster called standby.
failed_over() { well; facts standby yes streaming 10.0.0.12:5432 >kr.facts; facts primary yes "" "" >kr-sb.facts; echo "f|localhost,10.0.0.12|$1|9" >kr-sb.answer; }
failed_over "standby1 10.0.0.11 sync|1|"; echo "t|localhost,10.0.0.11||0|streaming|9" >kr.answer
check "a pair that failed over and was rebuilt passes" "$(verify) $(says 'database keyring: standby, streaming, WITHOUT A GATE')" "0 1"
failed_over "|0|"; : >kr.answer; facts standby no "" 10.0.0.12:5432 >kr.facts
check "one that waits for its rebuild says rejoin" "$(verify) $(says 'kr/keyring, its standby, is stopped')$(says 'Run estate.sh rejoin keyring$')" "1 11"
well; touch kr-sb.away
check "and a host that does not answer" "$(verify) $(says 'kr-sb  databases: unreachable')" "1 1"
rm kr-sb.away
# Both answer the operator, and not each other.
well; facts standby yes no "" >kr-sb.facts; touch kr.cut
check "two hosts that do not reach each other are named, with the addresses" "$(verify) $(says 'First: kr and kr-sb do not reach each other .*from kr to 10.0.0.12:5432: Connection timed out)')" "1 1"
sh "$HERE/../estate.sh" rejoin keyring >out 2>&1 && says="went through" || says=$(says 'do not reach each other.*Nothing has been changed')
check "  and rejoin starts nothing" "$says" 1
rm kr.cut
# A pair on one host has no address to listen on.
well; echo "f|localhost|standby1 local sync|1||9" >kr.answer; echo "LISTEN 0 200 127.0.0.1:5432 0.0.0.0:*" >kr.ss
check "a pair on one host is not asked for the estate address" "$(verify)" 0
# Custody serves, and nobody has what opens its Vault.
cat >estate.inventory <<'INV'
ESTATE_NAME=lab
VERSION=1.0.0
TRANSPORT=wireguard
HOSTS="
cu     custody  203.0.113.11  10.0.0.11
cu-sb  standby  203.0.113.12  10.0.0.12  STANDBY_OF=custody
"
INV
well; echo "17 custody 5432 online postgres /d /l" >kr.clusters; echo "17 custody_standby 5432 online,recovery postgres /d /l" >kr-sb.clusters
sed 's/dsn=.*/dsn=localhost:5432/' kr.facts >f && mv f kr.facts
check "an operator without custody's unseal key is told so" "$(verify) $(says 'holds no unseal key and no installer credential of the Vault on cu')$(says 'Run ONLY=cu\|run ONLY=cu estate.sh install')" "1 11"
sh "$HERE/../estate.sh" status >out 2>&1
check "  by status too" "$(says 'holds no unseal key')" 1
touch kr.nokey
check "  and not to restart a host that does not keep it either" "$(verify) $(says 'do not restart it')" "1 1"
touch kr.quiet
check "  nor a host that did not say whether it does" "$(verify) $(says 'did not say whether it keeps the unseal key: do not restart it') $(says 'does not keep the unseal key')" "1 1 0"
rm kr.quiet
mkdir -p estate-state/cu; printf "VAULT_UNSEAL_KEY='k'\nVAULT_INSTALLER_ROLE_ID='r'\nVAULT_INSTALLER_SECRET_ID='s'\n" >estate-state/cu/vault-operator.env
check "one who has it is not" "$(verify) $(says 'holds no')" "0 0"
touch kr-sb.nocopies
check "a host that did not say what copies it has is named, and verify fails" "$(verify) $(says 'cu-sb did not say whether it has copies')" "1 1"
rm kr-sb.nocopies
# Two vaults, and the first cannot be told.
cat >estate.inventory <<'INV'
ESTATE_NAME=lab
VERSION=1.0.0
TRANSPORT=wireguard
HOSTS="
kr     keyring  203.0.113.21  10.0.0.21
kr-sb  standby  203.0.113.22  10.0.0.22  STANDBY_OF=keyring
cu     custody  203.0.113.11  10.0.0.11
cu-sb  standby  203.0.113.12  10.0.0.12  STANDBY_OF=custody
"
INV
cp kr.facts src.facts; touch src.nosums
check "verify goes on to custody when the keyring's logs could not be compared" "$(verify) $(says 'keyring: the logs of the two sides could not be compared') $(says 'custody: cu/custody is the vault.s primary, and cu-sb/custody_standby follows it')" "1 1 1"
# Each service of custody is ready, and a request goes through them.
cat >estate.inventory <<'INV'
ESTATE_NAME=lab
VERSION=1.0.0
TRANSPORT=wireguard
HOSTS="
cu     custody  203.0.113.11  10.0.0.11
cu-sb  standby  203.0.113.12  10.0.0.12  STANDBY_OF=custody
"
INV
rm -f units/*; for u in hmacsvc vaultsvc tokenize gateway; do touch "units/xogta-tok-$u.service"; done; mkdir custody-etc; echo '{"a-writer":{"name":"w","capabilities":["api:tokenize"]},"token-of-a-reader":{"name":"r","capabilities":["api:tokenize","api:lookup"]}}' >custody-etc/gw-principals.json
verify >rc; check "a look-up goes through custody's services, with its token not on the command line" "$(cat rc) $(cat lookup.sent 2>/dev/null) $(says 'every service answers that it is ready')" "$(cat rc) authorization: Bearer token-of-a-reader 1"
printf 502 >lookup.code; verify >rc; check "  and one that no service answers is a failure, with every service ready" "$(cat rc) $(says 'a request through all of them is not answered (502)')" "1 1"; rm lookup.code
# What goes into the one line that a vault's host runs as root: the name of a directory is from there.
bad='/srv/pg/postgresql/17/custody.stale-1$(touch\${IFS}ran)'
(
	# shellcheck disable=SC2034 # read by the piece of estate.sh
	RELEASE_LIB=: PROMOTE_SCRIPT='echo "=$DIR"' SSH_USER=root; warn() { echo "$*"; }
	eval "$(sed -n '/^promote_on() {/,/^}/p' "$HERE/../estate.sh")"; ssh() { shift 5; sh -c "$*"; }
	said() { promote_on h ACT=x DIR="$1" 2>&1; }
	[ "$(said /srv/a.b:1)/$(said "'two words'")/$(said "''")" = "=/srv/a.b:1/=two words/=" ] || exit 1
	for v in "$bad" "'a'\$(touch ran)'b'" 'x;touch ran' 'x`touch ran`' 'x>ran' 'a b' "'"; do said "$v" | grep -q "^nothing was run on h" || exit 1; done
	[ ! -e ran ]
) >out 2>&1 && check "a value with a command in it runs nothing on a vault's host" 1 1 || check "a value with a command in it runs nothing on a vault's host" 0 1
# The id of a vault, for the list of a copy of its keys: from a table that the vault's login owns.
eval "$(sed -n '/^vault_of() {/,/^}/p' "$HERE/../estate.sh"; sed -n '/^dsn_clean() {/,/^}/p' "$HERE/../lib.sh")"; echo 'postgres://u:p@h:1/d?x=y' >dsn
printf '#!/bin/sh\ncat "%s/id"\n' "$T" >bin/psql
echo 01234567-89ab-cdef-0123-456789abcdef >id; check "the id of a vault" "$(vault_of dsn)" 01234567-89ab-cdef-0123-456789abcdef
printf '01234567-89ab-cdef-0123-456789abcdef\ncount 0\n' >id; check "  and more than an id is none" "$(vault_of dsn || echo none)" none
# Root's client takes from a service's DSN what the installer writes there.
warn() { :; }
check "a DSN is made anew of what the installer writes" "$(dsn_clean dsn)" "postgres://u:p@h:1/d?sslmode=verify-full&sslrootcert=/etc/xogta/tls/ca.pem"
n=0; for v in 'postgres://u:p@h:1/d sslkey=/x?x' 'postgres://u:p@h:1/d?pool_max_conns=9&sslkey=/x' 'postgres://u:p@/tmp/s:1/d?x' 'postgres://u:p@h,other:1/d' "postgres://u:p'@h:1/d" 'host=h service=x' 'postgres://u:p@h:1/d?pool_max_conns=9;id'; do
	echo "$v" >dsn; case $(dsn_clean dsn || echo none) in none | "postgres://u:p@h:1/d?sslmode=verify-full&sslrootcert=/etc/xogta/tls/ca.pem" | "postgres://u:p@h:1/d?sslmode=verify-full&sslrootcert=/etc/xogta/tls/ca.pem&pool_max_conns=9" ) n=$((n + 1)) ;; * ) echo "$v: $(dsn_clean dsn)" ;; esac
done; check "  and nothing else of it goes in" "$n" 7
[ "$fails" = 0 ] || exit 1
