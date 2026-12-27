#!/bin/sh
# What estate.sh makes, on the operator's machine, of what two hosts say about a vault's
# log: with that machine's own sh, awk, sed and sort, which on a Mac are not GNU's. An awk
# expression that macOS refuses had made of an older image "two histories, decide".
#
#   release/estate/test/compare-test.sh
#
# Needs no container. CI runs it on Linux, on macOS, and on Linux with macOS's awk.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d); export T; trap 'rm -rf "$T"' EXIT
fails=0
sed '/^case ${1:-} in$/,$d' "$HERE/../estate.sh" >"$T/estate-part.sh"
cat >"$T/one.sh" <<'ONE'
# one.sh <case>: the two sides as that case has them, and what is made of it.
. "$T/estate-part.sh"
STATE=$T UNITS=xogta-artio-keyringd vault=keyring DB=keyring dsn=localhost:5432 USED=A
A_NAME=kr A_CL=keyring A_PORT=5432 A_PUB=a B_NAME=kr-sb B_CL=keyring_standby B_PORT=5433 B_PUB=b B_IP=b
facts_of() { printf 'kind=%s\nup=yes\nsys=1\nseg=16777216\ntl=1\nend=%s\ndid=%s\nhist=%s\nlast=2026-12-25 10:00:00 UTC\nlog=ok\nstartable=yes\nfollows=no\naddress=none\n' "$1" "$2" "$2" "${3:-}"; }
A_FACTS=$(facts_of primary 0/A123456) B_FACTS=$(facts_of standby 0/A200000) A_IS=primary B_IS=standby
a_sums='8 aa\n9 bb\n10 cc\nmark\n' b_sums=$a_sums a_page=same b_page=same a_tail='commits=0\n' b_tail='commits=1\nfirst=2026-12-25 09:00:00\nlast=2026-12-25 09:00:01\nwrote=16385/16400:1335\n'
CASE_IS=$1
case $1 in
	behind ) ;; # the older image, and nothing written since
	address ) B_FACTS=$(facts_of standby 0/A200000 | sed 's/address=none/address=set/') ;; # and the standby is not connected now, and tries again
	address-unread ) B_FACTS=$(facts_of standby 0/A200000 | sed 's/address=none/address=/') ;;
	far ) A_FACTS=$(facts_of primary 0/A123456) B_FACTS=$(facts_of standby 0/9A000000) ;; # by many segments
	differs ) b_sums='8 aa\n9 bb\n10 dd\nmark\n' b_page=other ;; # it wrote log since, and no commit
	both ) b_sums='8 aa\n9 bb\n10 dd\nmark\n' b_page=other a_tail='commits=2\nfirst=2026-12-25 09:30:00\nlast=2026-12-25 09:30:02\nwrote=16385/16400:20\n' ;;
	alone ) b_sums='10 cc\nmark\n' ;; # the one before it is not there, and this one has a commit in it
	unmarked ) a_sums='8 aa\n9 bb\n10 cc\n' b_sums='8 aa\n9 bb\n10 dd\n' b_page=other ;; # no commit in any, and one is another
	bare ) a_sums='8 aa\n9 bb\n10 cc\nmark\n' b_sums='10 cc\n' ;; # nor is there a commit in this one
	gone ) b_sums='8 aa\n9 bb\n' ;; # a segment is not there
	order ) B_FACTS=$(facts_of standby 0/A123456 | sed 's/follows=no/follows=streaming/') b_tail='commits=0\n' ;;
	quiet ) ask_fails=yes ;;
	names ) b_tail='commits=1\nfirst=2026-12-25 09:00:00\nlast=2026-12-25 09:00:01\nwrote=16385/16400 ##p;s/.*/made/p;s#x:7\n' ;; # a table is known by two numbers
	# One side fails to answer one of the questions, having said the first of it.
	*:* ) fails_at=${1#*:} b_sums='8 aa\n9 bb\n10 dd\nmark\n' b_page=other a_tail='commits=2\nfirst=2026-12-25 09:30:00\nlast=2026-12-25 09:30:02\nwrote=16385/16400:20\n' ;;
	twice ) # the standby's log is gone the first time, and there the second
		B_WAS=$(facts_of standby 0/A123456 | sed 's/follows=no/follows=streaming/') A_WAS="$A_FACTS
dsn=localhost:5432" b_tail='commits=0\n'; : >"$T/asked"
		facts() { eval "printf '%s\n' \"\$$1_WAS\""; }; promote_sides() { :; }; RELEASE_LIB=x DSN_FILES=x B_IP=127.0.0.1
		ask_side() { t_s=$1; shift; if [ $t_s = A ]; then answer a "$a_sums" "$a_page" "$a_tail" "$@"; else
			case $* in *ACT=sums* ) echo x >>"$T/asked"; [ "$(grep -c x "$T/asked")" -gt 3 ] || { echo '8 aa'; return 0; } ;; esac; answer b "$b_sums" "$b_page" "$b_tail" "$@"; fi; }
		TWICE=yes ;;
	rising-* | once ) # both run and take rows without a pause: each answer is further than the one before
		sb=${1#rising-}; [ $1 != once ] || sb=B
		: >"$T/asked"; promote_sides() { :; }; RELEASE_LIB=x DSN_FILES=x FOLLOW_PAUSE=0 B_IP=b
		facts() {
			echo "$1" >>"$T/asked"; r_n=$(grep -c . "$T/asked") r_k=primary r_f=no
			if [ $1 = $sb ]; then
				r_k=standby; [ $CASE_IS != once ] && [ "$(grep -c $1 "$T/asked")" = 1 ] || r_f=streaming # it is connected by the second time
				[ $CASE_IS$r_n != once1 ] || r_n=15 # as if it had been asked last
			fi
			facts_of $r_k "$(printf '0/A1234%02X' "$r_n")" | sed "s/follows=no/follows=$r_f/"; if [ $sb = A ]; then echo dsn=b:5433; else echo dsn=localhost:5432; fi
		}
		ask_side() {
			shift; case $* in *ACT=sums* ) printf '8 aa\n9 bb\n10 cc\nmark\n' ;; *ACT=tail* )
				for r_v in "$@"; do case $r_v in AT=* ) r_at=${r_v#*=} ;; UPTO=* ) r_to=${r_v#*=} ;; esac; done
				if [ "$(later "$r_at" "$r_to")" = "$r_at" ]; then echo commits=0; else printf 'commits=1\nfirst=2026-12-25 09:00:00\nlast=2026-12-25 09:00:01\nwrote=\n'; fi ;; esac
		}
		TWICE=yes ;;
	kind* )
		side() { case $CASE in kind255 ) echo "ssh: connect to host" >&2; return 255 ;; kindnone ) ;; * ) echo kind=primary; echo "no space left" >&2; return "${CASE#kind}" ;; esac; }
		promote_sides() { :; }; RELEASE_LIB=x CASE=$1 DSN_FILES=x
		facts() { if [ "$1" = A ]; then f_real A; else printf '%s\n' "$B_WAS"; fi; }
		eval "$(sed -n '/^facts() {/,/^}/p' "$T/estate-part.sh" | sed '1s/facts/f_real/')"
		B_WAS=$B_FACTS; pair_state keyring; echo "kind=$A_IS CAN=$CAN LOOK=$LOOK"; echo "$SAY"; echo "$WAY"; exit ;;
esac
answer() { # answer <sums> <page> <tail> ACT=... ...
	[ "${ask_fails:-}" != yes ] || return 255
	an_w=$1 an_s=$2 an_p=$3 an_t=$4; shift 4
	for an_v in "$@"; do case $an_v in ACT=* | OFFSET=* | SIZE=* | COUNT=* ) eval "$an_v" ;; esac; done
	case ${fails_at:-} in "$an_w-$ACT" ) [ $ACT != tail ] || echo commits=0; return 1 ;; esac
	case $ACT in
		sums ) if [ "$COUNT" != 1 ]; then printf "$an_s"; else printf "$an_s" | grep "^10 " || true; [ "$CASE_IS" = bare ] || [ "$CASE_IS" = unmarked ] || echo mark; fi ;;
		pieces ) for n in 0 1 2 3; do if [ $n = 2 ] && [ "$an_p" = other ]; then echo "x$n"; else echo "p$n"; fi; done ;; # the third page, and in it the third piece
		list ) printf '0/A000028\n0/A003F00\n0/A004010\n0/A004018\n0/A005000\n' ;;
		tail ) printf "$an_t"; echo "$*" | sed -n 's/.*\(AT=[^ ]*\).*/\1/p' >"$T/at" ;;
	esac
}
ask_a() { answer a "$a_sums" "$a_page" "$a_tail" "$@"; }
ask_b() { answer b "$b_sums" "$b_page" "$b_tail" "$@"; }
[ "${TWICE:-}" = yes ] || ask_side() { shift; case $* in *ACT=names* ) echo "16385/16400 subject" ;; esac; }
if [ "${TWICE:-}" = yes ]; then pair_state keyring; echo "kind=$A_IS CAN=$CAN LOOK=$LOOK"; echo "$SAY"; echo "$WAY"; exit; fi
A_ASK=ask_a B_ASK=ask_b
compare || exit 1; pair_decides; all_ran
echo "SAME=$SAME A_MORE=$A_MORE B_MORE=$B_MORE V=$V CAN=$CAN AT=$(sed 's/AT=//' "$T/at" 2>/dev/null)"
echo "$SAY"; echo "$WAY"
ONE
older="First, on kr as root: systemctl stop xogta-artio-keyringd. .* what was erased since can be read again"
# try <what> <case> <first line> <words>
try() {
	rm -f "$T/at"
	out=$(${TEST_SH:-sh} "$T/one.sh" "$2" 2>&1) || true
	if [ "$(printf '%s\n' "$out" | sed -n 1p)" = "$3" ] && printf '%s\n' "$out" | grep -q -- "$4"; then echo "ok   $1"; else
		echo "FAIL $1"; printf '%s\n' "$out" | sed 's/^/     /'; fails=$((fails + 1)); fi
}
echo "with $(command -v awk), $(awk --version 2>/dev/null | sed -n 1p)"
try "an older image, the standby ahead" behind "SAME=yes A_MORE=0 B_MORE=1 V=B CAN=switch AT=0/A123456" "Run estate.sh promote keyring"
for c in address address-unread; do try "  a standby that is not connected and can be again ($c): cut off first" $c "SAME=yes A_MORE=0 B_MORE=1 V=B CAN=switch AT=0/A123456" "^On kr-sb, run: su postgres .*primary_conninfo = ''.*Do that at once: .* Then run estate.sh promote keyring"; done
! ${TEST_SH:-sh} "$T/one.sh" behind 2>&1 | grep -q "Do that at once" || { echo "FAIL a standby that is cut off is to be cut off"; fails=$((fails + 1)); }
try "  by many segments" far "SAME=yes A_MORE=0 B_MORE=1 V=B CAN=switch AT=0/A123456" "brought back from an older image"
try "  that wrote log since and no commit: found to the record, and still promote" differs "SAME=no A_MORE=0 B_MORE=1 V=B CAN=switch AT=0/A004010" "Run estate.sh promote keyring"
try "two histories, each with rows" both "SAME=no A_MORE=2 B_MORE=1 V= CAN= AT=0/A004010" "20 rows in subject"
try "a table that is none by its numbers" names "SAME=yes A_MORE=0 B_MORE=1 V=B CAN=switch AT=0/A123456" "a table that .* does not name"
! ${TEST_SH:-sh} "$T/one.sh" names 2>&1 | grep -q "in made" || { echo "FAIL what a host says of a table is worked on as a program of sed"; fails=$((fails + 1)); }
for c in behind far differs both; do
	out=$(${TEST_SH:-sh} "$T/one.sh" $c 2>&1) || true; if printf '%s\n' "$out" | sed -n 2p | grep -q "^$older"; then echo "ok     $c: it says first to stop the services"; else echo "FAIL $c: nothing of the services"; fails=$((fails + 1)); fi
done
! ${TEST_SH:-sh} "$T/one.sh" order 2>&1 | grep -q "systemctl stop" || { echo "FAIL a pair in order is told to stop its services"; fails=$((fails + 1)); }
try "a log that is gone" gone "SAME=unknown A_MORE=unknown B_MORE=unknown V= CAN= AT=" "cannot be compared"
try "one segment alone, with a commit in it" alone "SAME=yes A_MORE=0 B_MORE=1 V=B CAN=switch AT=0/A123456" "Run estate.sh promote keyring"
try "a segment that differs, with no commit in any" unmarked "SAME=no A_MORE=0 B_MORE=1 V=B CAN=switch AT=0/A004010" "Run estate.sh promote keyring"
try "one alone without a commit in it" bare "SAME=unknown A_MORE=unknown B_MORE=unknown V= CAN= AT=" "cannot be compared"
try "a pair in order" order "SAME=yes A_MORE=0 B_MORE=0 V=A CAN=ok switch AT=0/A123456" "follows it"
# What could not be asked, or a tool of this machine that fails, is no finding.
said="error: keyring: the logs of the two sides could not be compared"
nothing() {
	out=$(PATH="${2:-$PATH}" ${TEST_SH:-sh} "$T/one.sh" "$3" 2>&1) && rc=0 || rc=$?
	if [ "$rc" != 0 ] && printf '%s\n' "$out" | grep -q "^$said: $4" && ! printf '%s\n' "$out" | grep -qi "separate ways\|decide which\|SAME="; then echo "ok   $1"; else
		echo "FAIL $1 (exit $rc)"; printf '%s\n' "$out" | sed 's/^/     /'; fails=$((fails + 1)); fi
}
nothing "a host that does not answer is no difference" "" quiet "a host did not answer"
for w in a-sums b-sums a-pieces b-pieces a-list a-tail b-tail; do nothing "nor one that fails at ${w#*-} (${w%-*})" "" "x:$w" "a host did not answer"; done
# Only ssh's own 255 is a host that does not answer.
try "ssh's 255 is a host that does not answer, and why is said" kind255 "kind=unreachable CAN=forced LOOK=no" "kr does not answer, says ssh: (ssh: connect to host)"
for n in 1 2 127 none; do
	try "  any other end ($n) is not" kind$n "kind=unread CAN= LOOK=yes" "That says nothing about it"
	! ${TEST_SH:-sh} "$T/one.sh" kind$n 2>&1 | grep -q "old-primary-is-down" || { echo "FAIL   and it says how to promote without that host"; fails=$((fails + 1)); }
done
try "a log that went between two questions is asked about again" twice "kind=primary CAN=ok switch LOOK=no" "follows it"
# Of a pair that takes rows the standby is asked first, each time, or it seems to have some that its primary lacks.
for c in rising-A rising-B; do try "rows are written while the standby comes back: it is in order ($c)" $c "kind=$([ $c = rising-A ] && echo standby || echo primary) CAN=ok switch LOOK=no" "follows it"; done
try "a standby that seems to be ahead is asked once more before that is said" once "kind=primary CAN=ok switch LOOK=no" "follows it"
mkdir "$T/bin"; real=$(command -v awk)
# Each call of awk in turn refuses its expression, up to the last there is. Some run at the
# same time, so each takes its number with a mkdir: with a counter in a file two could take
# the same one, and none failed.
n=0
while :; do
	n=$((n + 1)); rm -rf "$T/n"; mkdir "$T/n"
	printf '#!/bin/sh\nn=1; until mkdir "%s/n/$n" 2>/dev/null; do n=$((n + 1)); done; [ $n != %s ] || { echo "awk: syntax error at source line 1" >&2; exit 2; }\nexec %s "$@"\n' "$T" "$n" "$real" >"$T/bin/awk"; chmod +x "$T/bin/awk"
	PATH="$T/bin:$PATH" ${TEST_SH:-sh} "$T/one.sh" both >/dev/null 2>&1 || true
	[ -e "$T/n/$n" ] || break
	rm -rf "$T/n"; mkdir "$T/n"; rm -f "$T/.tool-failed"
	nothing "the $n. awk fails: it says so, and nothing about the hosts" "$T/bin:$PATH" both "awk failed on this machine"
	[ ! -e "$T/.tool-failed" ] || { echo "FAIL   and leaves its note"; fails=$((fails + 1)); }
done
[ "$n" -gt 8 ] || { echo "FAIL only $((n - 1)) calls of awk were made to fail"; fails=$((fails + 1)); }
[ "$fails" = 0 ]
