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
STATE=$T vault=keyring DB=keyring dsn=localhost:5432 USED=A
A_NAME=kr A_CL=keyring A_PORT=5432 A_PUB=a B_NAME=kr-sb B_CL=keyring_standby B_PORT=5433 B_PUB=b B_IP=b
facts_of() { printf 'kind=%s\nup=yes\nsys=1\nseg=16777216\ntl=1\nend=%s\ndid=%s\nhist=%s\nlast=2026-12-25 10:00:00 UTC\nlog=ok\nstartable=yes\nfollows=no\n' "$1" "$2" "$2" "${3:-}"; }
A_FACTS=$(facts_of primary 0/A123456) B_FACTS=$(facts_of standby 0/A200000) A_IS=primary B_IS=standby
a_sums='8 aa\n9 bb\n10 cc\nmark\n' b_sums=$a_sums a_page=same b_page=same a_tail='commits=0\n' b_tail='commits=1\nfirst=2026-12-25 09:00:00\nlast=2026-12-25 09:00:01\nwrote=16385/16400:1335\n'
case $1 in
	behind ) ;; # the older image, and nothing written since
	far ) A_FACTS=$(facts_of primary 0/A123456) B_FACTS=$(facts_of standby 0/9A000000) ;; # by many segments
	differs ) b_sums='8 aa\n9 bb\n10 dd\nmark\n' b_page=other ;; # it wrote log since, and no commit
	both ) b_sums='8 aa\n9 bb\n10 dd\nmark\n' b_page=other a_tail='commits=2\nfirst=2026-12-25 09:30:00\nlast=2026-12-25 09:30:02\nwrote=16385/16400:20\n' ;;
	gone ) b_sums='8 aa\n9 bb\n' ;; # a segment is not there
	order ) B_FACTS=$(facts_of standby 0/A123456 | sed 's/follows=no/follows=streaming/') b_tail='commits=0\n' ;;
	quiet ) ask_fails=yes ;;
esac
answer() { # answer <sums> <page> <tail> ACT=... ...
	[ "${ask_fails:-}" != yes ] || return 255
	an_s=$1 an_p=$2 an_t=$3; shift 3
	for an_v in "$@"; do case $an_v in ACT=* | OFFSET=* | SIZE=* ) eval "$an_v" ;; esac; done
	case $ACT in
		sums ) printf "$an_s" ;;
		pieces ) for n in 0 1 2 3; do if [ $n = 2 ] && [ "$an_p" = other ]; then echo "x$n"; else echo "p$n"; fi; done ;; # the third page, and in it the third piece
		list ) printf '0/A000028\n0/A003F00\n0/A004010\n0/A004018\n0/A005000\n' ;;
		tail ) printf "$an_t"; echo "$*" | sed -n 's/.*\(AT=[^ ]*\).*/\1/p' >"$T/at" ;;
	esac
}
ask_a() { answer "$a_sums" "$a_page" "$a_tail" "$@"; }
ask_b() { answer "$b_sums" "$b_page" "$b_tail" "$@"; }
ask_side() { shift; case $* in *ACT=names* ) echo "16385/16400 subject" ;; esac; }
A_ASK=ask_a B_ASK=ask_b
compare; pair_decides; all_ran
echo "SAME=$SAME A_MORE=$A_MORE B_MORE=$B_MORE V=$V CAN=$CAN AT=$(sed 's/AT=//' "$T/at" 2>/dev/null)"
echo "$SAY"; echo "$WAY"
ONE
# try <what> <case> <first line> <words>
try() {
	rm -f "$T/at"
	out=$(${TEST_SH:-sh} "$T/one.sh" "$2" 2>&1) || true
	if [ "$(printf '%s\n' "$out" | sed -n 1p)" = "$3" ] && printf '%s\n' "$out" | grep -q -- "$4"; then echo "ok   $1"; else
		echo "FAIL $1"; printf '%s\n' "$out" | sed 's/^/     /'; fails=$((fails + 1)); fi
}
echo "with $(command -v awk), $(awk --version 2>/dev/null | sed -n 1p)"
try "an older image, the standby ahead" behind "SAME=yes A_MORE=0 B_MORE=1 V=B CAN=switch AT=0/A123456" "Run estate.sh promote keyring"
try "  by many segments" far "SAME=yes A_MORE=0 B_MORE=1 V=B CAN=switch AT=0/A123456" "brought back from an older image"
try "  that wrote log since and no commit: found to the record, and still promote" differs "SAME=no A_MORE=0 B_MORE=1 V=B CAN=switch AT=0/A004010" "Run estate.sh promote keyring"
try "two histories, each with rows" both "SAME=no A_MORE=2 B_MORE=1 V= CAN= AT=0/A004010" "20 rows in subject"
try "a log that is gone" gone "SAME=unknown A_MORE=unknown B_MORE=unknown V= CAN= AT=" "cannot be compared"
try "a pair in order" order "SAME=yes A_MORE=0 B_MORE=0 V=A CAN=ok switch AT=0/A123456" "follows it"
# What could not be asked, or a tool of this machine that fails, is no finding.
said="error: keyring: the logs of the two sides could not be compared"
nothing() {
	out=$(PATH="${2:-$PATH}" ${TEST_SH:-sh} "$T/one.sh" "$3" 2>&1) && rc=0 || rc=$?
	if [ "$rc" != 0 ] && printf '%s\n' "$out" | grep -q "^$said: $4" && ! printf '%s\n' "$out" | grep -qi "separate ways\|decide which\|SAME="; then echo "ok   $1"; else
		echo "FAIL $1 (exit $rc)"; printf '%s\n' "$out" | sed 's/^/     /'; fails=$((fails + 1)); fi
}
nothing "a host that does not answer is no difference" "" quiet "a host did not answer"
mkdir "$T/bin"; real=$(command -v awk)
# An awk that refuses one of the expressions, whichever it is.
for n in 1 2 3 4 5 6; do
	printf '#!/bin/sh\nn=$(($(cat "%s/n") + 1)); echo $n >"%s/n"; [ $n != %s ] || { echo "awk: syntax error at source line 1" >&2; exit 2; }\nexec %s "$@"\n' "$T" "$T" "$n" "$real" >"$T/bin/awk"; chmod +x "$T/bin/awk"; echo 0 >"$T/n"
	nothing "the $n. awk fails: it says so, and nothing about the hosts" "$T/bin:$PATH" both "awk failed on this machine"
done
[ "$fails" = 0 ]
