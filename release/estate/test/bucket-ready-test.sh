#!/bin/sh
# bucket_ready (lib.sh), which the target role stops on, against a stubbed
# seaweed shell that answers as the real one does: creating a bucket that is
# there is an error, so a second install used to warn about a bucket it had.
#
#   release/estate/test/bucket-ready-test.sh
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is found at run time from this script's directory; CI lints without -x
. "$HERE/../lib.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# shellcheck disable=SC2034 # bucket_ready, in lib.sh, reads it
BUCKET_READY_PAUSE=0
timeout() { [ "$1" != -k ] || shift 2; shift; "$@"; }
# STORE holds the buckets, one a line; REFUSE makes that many creates fail first.
weed() {
	read -r cmd _ name || true
	echo "$cmd $name" >>"$T/asked"
	case $cmd in
		s3.bucket.list ) while read -r b; do printf '  %s\tsize:1\tlogical:1\tchunk:1\n' "$b"; done <"$T/store" ;;
		s3.bucket.create )
			n=$(cat "$T/refuse")
			if [ "$n" -gt 0 ]; then echo $((n - 1)) >"$T/refuse"; echo "error: no volume server"; return 1; fi
			if grep -qx "$name" "$T/store"; then echo "error: bucket $name already exists"; return 1; fi
			echo "$name" >>"$T/store" ;;
	esac
}
fails=0
try() { # try <what> <buckets there> <creates refused> <want: yes|no> <want creates>
	printf '%s' "$2" >"$T/store"; echo "$3" >"$T/refuse"; : >"$T/asked"
	got=no; bucket_ready m:9333 landing 2>"$T/err" && got=yes
	creates=$(grep -c create "$T/asked" || true)
	if [ "$got $creates" = "$4 $5" ]; then echo "ok   $1"; else echo "FAIL $1: ready $got after $creates create(s), want $4 after $5"; fails=$((fails + 1)); fi
}
try "a bucket that is there is left alone" "landing
" 0 yes 0
[ ! -s "$T/err" ] || { echo "FAIL it warned: $(cat "$T/err")"; fails=$((fails + 1)); }
try "a new store gets one" "" 0 yes 1
try "another bucket is not it" "landing-old
" 0 yes 1
try "a store still starting is asked again" "" 2 yes 3
try "even if it is made at the last" "" 4 yes 5
try "a store that never makes it is not ready" "" 99 no 5
grep -q "no volume server" "$T/err" || { echo "FAIL it did not say why"; fails=$((fails + 1)); }
grep -q '^bucket_ready .*||$' "$HERE/../roles/target/setup.sh" || { echo "FAIL the target role does not stop on it"; fails=$((fails + 1)); }
[ "$fails" = 0 ] || exit 1
