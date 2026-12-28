#!/bin/sh
# Write what each packaged binary was actually built from, and checksum it.
#
#   sh release/buildinfo.sh <archive root>
#
# A go.mod pin is a request, not evidence: Go's module selection can raise a
# requested version, so "which Connect is inside the shipped extractor" is
# answered by the binary, not by a tag. `go version -m` reads the build
# information the linker embedded — the Go version, the main module, every
# dependency and its resolved version and sum, and the build settings — and
# that is written per binary to <root>/BUILDINFO.txt.
#
# <root>/SHA256SUMS then covers every file under bin/, BUILDINFO.txt and
# TOOL_VERSIONS when there is one, so an inventory that has been edited, or a
# binary swapped after it was described, no longer matches. Paths are relative
# to <root>: nothing names the build machine.
set -eu

root=${1:?usage: buildinfo.sh <archive root>}
[ -d "$root" ] || { echo "BUILDINFO: $root is not a directory" >&2; exit 1; }

if command -v sha256sum >/dev/null 2>&1; then
	sha256() { sha256sum "$@"; }
elif command -v shasum >/dev/null 2>&1; then
	sha256() { shasum -a 256 "$@"; }
else
	echo "NO_SHA256: need sha256sum or shasum." >&2
	exit 1
fi

cd "$root"
binaries=""
if [ -d bin ]; then
	for f in bin/*; do
		[ -f "$f" ] && binaries="$binaries $f"
	done
fi

{
	echo "# Resolved module inventory: go version -m, per binary."
	echo "# Each binary's own embedded build information; checksummed in SHA256SUMS."
	if [ -z "$binaries" ]; then
		echo "# This archive carries no binaries."
	fi
	for f in $binaries; do
		echo
		# A binary Go cannot read build information from is not one this
		# release built, and is not shipped undescribed.
		if ! go version -m "$f"; then
			echo "BUILDINFO: $f carries no Go build information" >&2
			exit 1
		fi
	done
} >BUILDINFO.txt
# artio-keyring's tests build programs with this tag, which leave a check out.
if grep -E '^[[:space:]]+build[[:space:]]+-tags=(.*,)?leaveout(,|$)' BUILDINFO.txt >/dev/null; then
	echo "BUILDINFO: a program here was built with the tag leaveout, which is for tests alone" >&2
	exit 1
fi

# The version each tool reports (release/package.sh writes it), covered too
# when the archive has one.
listed=""
[ -f TOOL_VERSIONS ] && listed=TOOL_VERSIONS

# shellcheck disable=SC2086 # the lists are word-split on purpose
sha256 $binaries BUILDINFO.txt $listed >SHA256SUMS
