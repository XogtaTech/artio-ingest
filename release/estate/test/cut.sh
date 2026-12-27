# shellcheck shell=sh
# cut_out <file> <first line> [<last line>]: the lines of a script that a test runs or reads as they stand, by two expressions of sed;
# without the second up to the } of a function. When they are not there it ends the test, wherever it was called: one that cuts
# nothing would test nothing, and could be green.
cut_out() {
	co_to=${3:-^\}}
	co_all=$(sed -n "/$2/,/$co_to/p" "$1")
	if [ "$(printf '%s\n' "$co_all" | sed 1d | sed -n "/$co_to/p" | wc -l)" -gt 0 ]; then printf '%s\n' "$co_all"; return; fi
	echo "FAIL the test does not find what it takes of $(basename "$(dirname "$1")")/$(basename "$1"), from: $2" >&2
	echo "exit 97"
	kill -TERM $$ # the shell of the test itself, also from a pipe or a $( )
	return 97
}
