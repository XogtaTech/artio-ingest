#!/bin/sh
# install.sh checks each tool against the version its archive records for it
# (TOOL_VERSIONS), against stub tools that print a version:
#
#   release/test/install-versions-test.sh
#
# A 1.10.3 archive carries artio-etl 1.7.4: mixed versions as recorded are
# installed; a tool reporting anything other than its recorded version, a tool
# the list leaves out, a listed tool the archive lacks and a malformed line are
# each refused with nothing installed. An archive with no TOOL_VERSIONS (1.4.0)
# still needs every tool to report the archive's version.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
INSTALL=$HERE/../install.sh

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if command -v sha256sum >/dev/null 2>&1; then
	sha256() { sha256sum "$@"; }
else
	sha256() { shasum -a 256 "$@"; }
fi

# archive <case> <archive version> <tool=reported version>... [-- <TOOL_VERSIONS line>...]
# With no "--", the archive has no TOOL_VERSIONS.
archive() {
	case_dir="$tmp/$1"
	v=$2
	name="artio-$v-linux-amd64"
	shift 2
	mkdir -p "$case_dir/$name/bin"
	while [ $# -gt 0 ] && [ "$1" != -- ]; do
		tool=${1%%=*}
		reported=${1#*=}
		printf '#!/bin/sh\necho "%s %s (0123456789ab)"\n' "$tool" "$reported" >"$case_dir/$name/bin/$tool"
		shift
	done
	if [ "${1:-}" = -- ]; then
		shift
		: >"$case_dir/$name/TOOL_VERSIONS"
		for line in "$@"; do
			printf '%s\n' "$line" >>"$case_dir/$name/TOOL_VERSIONS"
		done
	fi
	printf '%s\n' "$v" >"$case_dir/$name/VERSION"
	(cd "$case_dir" && tar -cf - "$name" | gzip -9 >"$name.tar.gz" && sha256 "$name.tar.gz" >SHA256SUMS)
	printf '%s' "$case_dir/$name.tar.gz"
}

install_case() {
	a=$1
	d=$(dirname "$a")
	ARTIO_INSTALL_DIR="$d/install" ARTIO_BIN_DIR="$d/bin" \
		sh "$INSTALL" --archive "$a" --checksums "$d/SHA256SUMS" >"$d/out" 2>&1
}

fails=0
pass() { printf 'ok   %s\n' "$1"; }
bad() {
	printf 'FAIL %s\n' "$1"
	sed 's/^/     /' "$2"
	fails=$((fails + 1))
}

# expect_installed <case> <archive>
expect_installed() {
	d=$(dirname "$2")
	if install_case "$2" && [ -L "$d/install/current" ] && [ -L "$d/bin/artio-etl" ]; then
		pass "$1"
	else
		bad "$1: not installed" "$d/out"
	fi
}

# expect_refused <case> <archive> <message the refusal must contain>
expect_refused() {
	d=$(dirname "$2")
	if install_case "$2"; then
		bad "$1: installed, should have been refused" "$d/out"
	elif ! grep -F -e "$3" "$d/out" >/dev/null; then
		bad "$1: refused without saying '$3'" "$d/out"
	elif [ -e "$d/install/current" ] || [ -e "$d/bin/artio-etl" ]; then
		bad "$1: refused but left an installation behind" "$d/out"
	else
		pass "$1"
	fi
}

a=$(archive mixed 1.10.3 artio-run=1.10.3 artio-etl=1.7.4 -- "artio-run 1.10.3" "artio-etl 1.7.4")
expect_installed "mixed versions as TOOL_VERSIONS records them are installed" "$a"
if [ "$(cat "$tmp/mixed/install/current/VERSION")" = 1.10.3 ]; then
	pass "the installed VERSION is the archive's"
else
	bad "the installed VERSION is not the archive's" "$tmp/mixed/out"
fi

a=$(archive wrong 1.10.3 artio-run=1.10.3 artio-etl=1.10.3 -- "artio-run 1.10.3" "artio-etl 1.7.4")
expect_refused "a tool reporting other than its recorded version is refused" "$a" "artio-etl reports 'artio-etl 1.10.3 (0123456789ab)', expected version 1.7.4"

a=$(archive prefix 1.10.3 artio-run=1.10.3 artio-etl=1.7.40 -- "artio-run 1.10.3" "artio-etl 1.7.4")
expect_refused "a version that only starts with the recorded one is refused" "$a" "expected version 1.7.4"

a=$(archive unlisted 1.10.3 artio-run=1.10.3 artio-etl=1.7.4 -- "artio-run 1.10.3")
expect_refused "a tool TOOL_VERSIONS leaves out is refused" "$a" "artio-etl is not listed exactly once in TOOL_VERSIONS"

a=$(archive twice 1.10.3 artio-run=1.10.3 artio-etl=1.7.4 -- "artio-run 1.10.3" "artio-etl 1.7.4" "artio-etl 1.10.3")
expect_refused "a tool listed twice is refused" "$a" "artio-etl is not listed exactly once in TOOL_VERSIONS"

a=$(archive absent 1.10.3 artio-run=1.10.3 artio-etl=1.7.4 -- "artio-run 1.10.3" "artio-etl 1.7.4" "artio-load 1.10.3")
expect_refused "a listed tool the archive lacks is refused" "$a" "lists artio-load, which the archive does not contain"

a=$(archive malformed 1.10.3 artio-run=1.10.3 artio-etl=1.7.4 -- "artio-run 1.10.3" "artio-etl 1.7.4 extra")
expect_refused "a malformed TOOL_VERSIONS line is refused" "$a" "malformed line"

a=$(archive legacy 1.4.0 artio-run=1.4.0 artio-etl=1.4.0)
expect_installed "an archive without TOOL_VERSIONS installs when every tool reports its version" "$a"

a=$(archive legacy-mixed 1.4.0 artio-run=1.4.0 artio-etl=1.7.4)
expect_refused "an archive without TOOL_VERSIONS refuses a tool reporting another version" "$a" "expected version 1.4.0"

[ "$fails" -eq 0 ] || { echo "$fails case(s) failed" >&2; exit 1; }
echo "all install.sh version cases pass"
