# shellcheck shell=sh
# cut_out <file> <first line> [<last line>]: the lines of a script that a test runs as they stand, by two expressions of sed; without
# the second up to the } of a function. When they are not there it gives a command that says so and ends whoever runs it, and
# leaves a line in $CUT_NOTHING if that is set: a test that cuts nothing would test nothing, and could be green.
cut_out() {
	co_to=${3:-^\}}
	co_all=$(sed -n "/$2/,/$co_to/p" "$1")
	if [ "$(printf '%s\n' "$co_all" | sed 1d | sed -n "/$co_to/p" | wc -l)" -gt 0 ]; then printf '%s\n' "$co_all"; return; fi
	co_say="FAIL the test does not find what it runs of $(basename "$(dirname "$1")")/$(basename "$1"), from $(printf '%s' "$2" | tr -d "'")"
	[ -z "${CUT_NOTHING:-}" ] || echo "$co_say" >>"$CUT_NOTHING"
	printf "echo '%s' >&2; exit 97\n# the end of what is not there\n" "$co_say"
}
