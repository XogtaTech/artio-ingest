#!/bin/sh
# What an operator runs on a Mac (release/estate/estate.sh), tried on a Mac, with the sh, awk, sed and date that macOS
# has: every estate test that needs no container. By hand before each release, as GitHub's Mac runners can be out of
# reach for hours; no workflow runs it.
#
#   ci/mac.sh
#
# It changes nothing on the machine: a sudo of its own, first in the PATH, refuses, and a test that asked for it is red.
set -u
[ "$(uname -s)" = Darwin ] || { echo "ci/mac.sh: this is no Mac" >&2; exit 2; }
cd "$(dirname "$0")/.." || exit 2
own=$(mktemp -d) || exit 2
trap 'rm -rf "$own"' EXIT
# shellcheck disable=SC2016 # it is the stand-in that expands them
printf '#!/bin/sh\necho "$*" >>"%s"\necho "ci/mac.sh: no sudo here: $*" >&2\nexit 1\n' "$own/asked" >"$own/sudo"
chmod 755 "$own/sudo"
# macOS's own tools before Homebrew's, which can be GNU's.
PATH="$own:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"; export PATH
echo "macOS $(sw_vers -productVersion), $(uname -m), $(awk --version | head -n 1), $(/bin/sh --version | head -n 1)"
git log -1 --format='commit %H'; [ -z "$(git status --porcelain)" ] || echo "with changes that are not committed"
red=
for t in compare pair-check key-custody disks-inventory custody-key-versions safe-writes secrets-off-argv until-ready \
	bucket-ready agent-estate alerts custody-principals pinned-downloads units-ready outbound; do
	: >"$own/asked"
	if /bin/sh "release/estate/test/$t-test.sh" >"$own/out" 2>&1 </dev/null && [ ! -s "$own/asked" ]; then
		echo "ok   $t"
	else
		cat "$own/out"; [ ! -s "$own/asked" ] || echo "it asked for sudo: $(cat "$own/asked")"
		echo "FAIL $t"; red="$red $t"
	fi
done
[ -z "$red" ] || { echo "red:$red"; exit 1; }
echo "all green"
