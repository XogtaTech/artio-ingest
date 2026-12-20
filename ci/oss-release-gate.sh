#!/bin/sh
# Whether the estate is in the shape its licensing says it is.
#
#   ci/oss-release-gate.sh [--offline]
#
# The platform is split three ways and the split is a commercial decision, so
# it is written down here as data rather than left to whoever last edited a
# LICENSE file:
#
#   apache   published under Apache-2.0, consumable by anyone
#   busl     source-available under BUSL-1.1, commercial terms
#   private  not published at all
#
# Everything below exists because one of these is easy to get wrong in a way
# nobody notices until the repository is already public. An Apache module that
# requires a private one cannot be built by the people it was published for. A
# `replace` pointing at a sibling checkout builds perfectly here and for nobody
# else. A committed binary and an absolute home path are somebody's laptop,
# published.
#
# What this gate does not cover is printed at the end. That list is the point
# as much as the checks are.
#
# Deliberately not `set -e`. Every check here is a test whose failure is the
# result, not an error, and the first version aborted on the first missing
# LICENSE and reported four of sixty checks as if that were the whole story.
# The exit status at the end is what fails a build.
set -u

root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
offline=${OSS_GATE_OFFLINE:-0}
[ "${1:-}" = "--offline" ] && offline=1

apache="mainframego thriftsasl mainframeconv"
busl="artio-ingest artio-etl artio-dr xogtatech-site"
private="artio-keyring artio-custody artio-orchestra"

# Modules that live inside a busl repository but ship under Apache-2.0. Named
# by path because they are not repositories yet; the gate holds them to the
# open rules regardless, which is what makes extracting them later a move
# rather than a rewrite.
# artio-connect, artio-hana and artio-connector-mongodb were extracted to their
# own public repositories (each with its own CI) and are required here by tag.
apache_dirs="artio-ingest/artio-decode"

# Module path prefixes, so a require can be traced to the tier it belongs to.
# Case matters: these are Go module paths, not GitHub URLs.
# shellcheck disable=SC2034 # the open tier, listed beside closed_mods for the reader; the checks use closed_mods only
apache_mods="github.com/xogtatech/gomainframe github.com/xogtatech/thriftsasl github.com/xogtatech/mainframeconv github.com/xogtatech/artio-connect github.com/xogtatech/artio-ingest/artio-decode github.com/xogtatech/artio-hana"
closed_mods="github.com/xogtatech/artio-keyring github.com/xogtatech/artio-custody github.com/xogtatech/artio-etl github.com/xogtatech/artio-dr github.com/xogtatech/artio-ingest/artio-catalog github.com/xogtatech/artio-ingest/artio-dq github.com/xogtatech/artio-ingest/artio-extract github.com/xogtatech/artio-ingest/artio-load github.com/xogtatech/artio-ingest/artio-obs github.com/xogtatech/artio-ingest/artio-run github.com/xogtatech/artio-ingest/artio-secrets github.com/xogtatech/artio-ingest/artio-ship github.com/xogtatech/artio-ingest/artio-tokstage"

pass=0
fail=0
ok() {
	if [ "$2" = "0" ]; then
		printf '  ok    %s\n' "$1"
		pass=$((pass + 1))
	else
		printf '  FAIL  %s%s\n' "$1" "${3:+  -> $3}"
		fail=$((fail + 1))
	fi
}

# Modules of a tree, found rather than listed, so one added without being named
# here is still gated. Vendored trees and leftover worktrees are not ours.
modules_of() {
	find "$1" -name go.mod \
		-not -path '*/vendor/*' -not -path '*/third_party/*' \
		-not -path '*/node_modules/*' -not -path '*/.claude/*' \
		-not -path '*/.git/*' 2>/dev/null | sort
}

# Tracked files only. An untracked scratch file is not going to be published,
# and failing on one makes the gate something people learn to skip.
tracked() { git -C "$1" ls-files 2>/dev/null; }

# Every tracked file in $2 whose contents match the BRE in $3, named relative
# to the repository in $1. Binary files are skipped by grep -I, which is what
# keeps a compiled object out of the text findings.
scan_files() {
	hits=""
	while read -r f; do
		[ -f "$1/$f" ] || continue
		if grep -qI "$3" "$1/$f" 2>/dev/null; then
			hits="$hits $f"
		fi
	done < "$2"
	echo "$hits" | cut -c1-200
}

# Whether BUSL's Change Date still means what it is supposed to mean.
#
# The policy is that a release converts to Apache-2.0 four years after it
# ships. The licence expresses that as a fixed date, which is four years out
# on the day it is written and less every day after — a release two years from
# now inherits two years, and one made after the date has passed is Apache the
# moment it is tagged. Nothing warns about that; it is a calendar event in a
# file nobody opens.
#
# So the window is checked rather than the date: more than three years ahead,
# and no more than four years and a month. A repository that has not been
# released in a year starts failing here, which is the signal to re-stamp with
# ci/stamp-change-date.sh before the next release rather than after it.
check_change_date() {
	line=$(grep -m1 '^Change Date:' "$2" 2>/dev/null | sed 's/^Change Date: *//' | tr -d '[:space:]')
	if [ -z "$line" ]; then
		ok "$1: has a Change Date" 1 "none in LICENSE"
		return
	fi
	days=$(python3 -c "
import sys
from datetime import date
y, m, d = map(int, sys.argv[1].split('-'))
print((date(y, m, d) - date.today()).days)
" "$line" 2>/dev/null || echo "")
	if [ -z "$days" ]; then
		ok "$1: Change Date parses" 1 "$line"
		return
	fi
	[ "$days" -gt 1095 ] && [ "$days" -le 1492 ]
	ok "$1: Change Date is three to four years out" $? \
		"$line is $days days away; run ci/stamp-change-date.sh"

	grep -q '^Change License: *Apache License, Version 2.0' "$2" 2>/dev/null
	ok "$1: converts to Apache-2.0" $?
}

# Which licence a file actually is.
#
# Matching "Apache License" anywhere in the file is what made the first version
# of this wrong in both directions: BUSL-1.1 names Apache-2.0 as its Change
# License on line 12, so every commercial repository read as open and every
# open one read as still-BUSL. The first non-blank line is the licence's own
# name and is the only line that answers the question.
licence_of() {
	[ -f "$1" ] || { echo none; return; }
	first=$(grep -m1 -v '^[[:space:]]*$' "$1" | tr -d '[:space:]')
	case $first in
		BusinessSourceLicense*) echo busl ;;
		ApacheLicense*) echo apache ;;
		*) echo other ;;
	esac
}

# Compiled output, which belongs to a build rather than to a repository, and
# which nobody reviewing a pull request is going to read.
binaries_in() {
	hits=""
	while read -r f; do
		[ -f "$1/$f" ] || continue
		kind=$(file -b "$1/$f" 2>/dev/null)
		# "POSIX shell script text executable" is not compiled output. Only
		# the object formats count, which is also why the mode bit is not the
		# test: every gate in this estate is a committed executable script.
		if echo "$kind" | grep -q 'Mach-O\|ELF\|PE32\|COFF'; then
			hits="$hits $f"
		fi
	done < "$2"
	echo "$hits" | cut -c1-200
}

check_open_tree() {
	label=$1
	dir=$2
	repo=$3   # the git repository the tree belongs to
	rel=$4    # path within that repository, or "." for a whole repo

	# --- what a stranger needs before the first clone is useful ------------
	for doc in LICENSE NOTICE README.md CONTRIBUTING.md SECURITY.md; do
		[ -f "$dir/$doc" ]
		# shellcheck disable=SC2319 # $? is the status of the test on the line above, which is what ok reports
		ok "$label: $doc" $? "missing"
	done

	kind=$(licence_of "$dir/LICENSE")
	[ "$kind" = "apache" ]
	# shellcheck disable=SC2319 # $? is the status of the test on the line above, which is what ok reports
	ok "$label: LICENSE is Apache-2.0" $? "it is $kind"

	# --- the two that make a published module unbuildable ------------------
	for m in $(modules_of "$dir"); do
		md=$(dirname "$m")
		short=${md#"$root/"}

		# A replace pointing anywhere outside the module resolves on this
		# machine and nowhere else. `go get` does not honour it at all.
		reps=$(awk '/^replace/,0' "$m" | grep -c '=>' || true)
		[ "${reps:-0}" -eq 0 ]
		# shellcheck disable=SC2319 # $? is the status of the test on the line above, which is what ok reports
		ok "$label: $short has no replace directives" $? "${reps} found"

		# An open module that needs a closed one cannot be built by the
		# people it was opened for.
		# Both spellings of a require. Only the tab-indented block form was
		# matched at first, so `require example.com/x v1` on one line — which
		# is what a module with a single dependency actually looks like —
		# passed straight through.
		bad=""
		requires=$(grep -v '// indirect' "$m" \
			| grep -oE '^(require )?\t?[a-zA-Z0-9.\-]+\.[a-z]+/[^ ]+' \
			| sed 's/^require //' | tr -d '\t')
		for c in $closed_mods; do
			for r in $requires; do
				case $r in
					"$c"|"$c"/*) bad="$bad $c" ;;
				esac
			done
		done
		[ -z "$bad" ]
		# shellcheck disable=SC2319 # $? is the status of the test on the line above, which is what ok reports
		ok "$label: $short requires nothing closed" $? "$bad"
	done

	# --- somebody's laptop, published --------------------------------------
	#
	# The file list is materialised once. Scanning it inside nested command
	# substitution is where the first version of this broke: a `)` in a case
	# pattern closed the substitution instead of the pattern, and the gate would
	# not parse at all.
	list=$(mktemp)
	if [ "$rel" = "." ]; then
		tracked "$repo" > "$list"
	else
		tracked "$repo" | grep "^$rel/" > "$list" || true
	fi

	leaked=$(scan_files "$repo" "$list" '/Users/\|/home/[a-z]')
	[ -z "$leaked" ]
	# shellcheck disable=SC2319 # $? is the status of the test on the line above, which is what ok reports
	ok "$label: no absolute home paths in tracked files" $? "$leaked"

	# A personal address is a different problem from a corporate one: it is
	# somebody's own inbox, published with the repository and not retractable.
	mail=$(scan_files "$repo" "$list" '[A-Za-z0-9._%+-]\+@\(gmail\|hotmail\|outlook\|live\|yahoo\|icloud\)\.')
	[ -z "$mail" ]
	# shellcheck disable=SC2319 # $? is the status of the test on the line above, which is what ok reports
	ok "$label: no personal email addresses in tracked files" $? "$mail"

	bins=$(binaries_in "$repo" "$list")
	[ -z "$bins" ]
	# shellcheck disable=SC2319 # $? is the status of the test on the line above, which is what ok reports
	ok "$label: no compiled binaries committed" $? "$bins"
	rm -f "$list"

	# --- who the commits say wrote this ---------------------------------------
	#
	# Tracked files were the easy half. A repository can carry no personal name
	# in any file and still publish one on every commit, because the author
	# field is metadata nobody looks at until the repository is public and
	# somebody greps it.
	#
	# Only the configured identity and HEAD are checked, deliberately. History
	# that has already been published cannot be corrected without force-pushing
	# over commits other people may have fetched, and a gate that fails forever
	# on something nobody may fix is one people learn to ignore.
	if [ "$rel" = "." ]; then
		configured=$(git -C "$repo" config user.email 2>/dev/null || echo "")
		echo "${configured:-unset}" | grep -qvE '@(gmail|hotmail|outlook|live|yahoo|icloud)\.'
		ok "$label: commits are configured under a corporate identity" $? "${configured:-unset}"

		head_author=$(git -C "$repo" log -1 --format='%ae' 2>/dev/null || echo "")
		echo "$head_author" | grep -qvE '@(gmail|hotmail|outlook|live|yahoo|icloud)\.'
		ok "$label: the most recent commit is not personally attributed" $? "$head_author"

		stale=$(git -C "$repo" log --format='%ae' 2>/dev/null \
			| grep -cE '@(gmail|hotmail|outlook|live|yahoo|icloud)\.' || true)
		[ "${stale:-0}" -eq 0 ] \
			&& printf '  ok    %s: no personal identity anywhere in history\n' "$label" \
			&& pass=$((pass + 1)) \
			|| printf '  note  %s: %s earlier commits are personally attributed (published; not rewritable)\n' "$label" "$stale"
	fi

	# --- attribution --------------------------------------------------------
	# Direct requires only. An indirect one is in go.mod because the graph
	# put it there, not because this module asked for it, and demanding a
	# notice line for each would make the file a transcript of `go mod graph`
	# that nobody maintains and nobody reads. Dropping the `// indirect`
	# filter is how the first version demanded attribution for fifty modules
	# mainframeconv never named.
	deps=$(for m in $(modules_of "$dir"); do
		awk '/^require \(/,/^\)/' "$m" | grep -v '// indirect' \
			| grep -oE '^	[a-zA-Z0-9.\-]+\.[a-z]+/[^ ]+' | sed 's/^	//'
		grep '^require ' "$m" | grep -v '// indirect' \
			| grep -oE '^require [a-zA-Z0-9.\-]+\.[a-z]+/[^ ]+' | sed 's/^require //'
	done | sort -u | grep -v '^github.com/[xX]ogta' || true)
	if [ -n "$deps" ]; then
		[ -f "$dir/THIRD_PARTY_NOTICES.md" ]
		ok "$label: third-party notices exist" $? "has external dependencies"
		if [ -f "$dir/THIRD_PARTY_NOTICES.md" ]; then
			unlisted=""
			for d in $deps; do
				grep -q "$d" "$dir/THIRD_PARTY_NOTICES.md" || unlisted="$unlisted $d"
			done
			[ -z "$unlisted" ]
			ok "$label: every direct dependency is attributed" $? "$unlisted"
		fi
	fi

	# --- a version somebody can actually fetch ------------------------------
	if [ "$offline" = "0" ] && [ "$rel" = "." ]; then
		for m in $(modules_of "$dir"); do
			mod=$(awk '/^module /{print $2; exit}' "$m")
			case $mod in github.com/*) ;; *) continue ;; esac
			latest=$(curl -sS -m 20 "https://proxy.golang.org/$(echo "$mod" | tr 'A-Z' '!a-z')/@latest" 2>/dev/null || true)
			case $latest in
				*'"Version"'*)
					v=$(echo "$latest" | sed 's/.*"Version":"\([^"]*\)".*/\1/')
					local_tag=$(git -C "$repo" tag --sort=-v:refname 2>/dev/null | head -1)
					[ "$v" = "${local_tag:-$v}" ]
					ok "$label: the published version is the current one" $? "proxy $v, local $local_tag"
					;;
			esac
		done
	fi
}

echo "== open (Apache-2.0)"
for r in $apache; do
	[ -d "$root/$r" ] || { echo "  skip  $r (absent)"; continue; }
	check_open_tree "$r" "$root/$r" "$root/$r" "."
done
for d in $apache_dirs; do
	[ -d "$root/$d" ] || { echo "  skip  $d (absent)"; continue; }
	check_open_tree "$d" "$root/$d" "$root/$(echo "$d" | cut -d/ -f1)" "$(echo "$d" | cut -d/ -f2-)"
done

echo
echo "== source-available (BUSL-1.1)"
for r in $busl; do
	[ -d "$root/$r" ] || { echo "  skip  $r (absent)"; continue; }
	kind=$(licence_of "$root/$r/LICENSE")
	[ "$kind" = "busl" ]
	ok "$r: LICENSE is BUSL-1.1" $? "it is $kind"
	check_change_date "$r" "$root/$r/LICENSE"
done

echo
echo "== closed"
for r in $private; do
	[ -d "$root/$r" ] || { echo "  skip  $r (absent)"; continue; }
	kind=$(licence_of "$root/$r/LICENSE")
	[ "$kind" != "apache" ]
	# shellcheck disable=SC2319 # $? is the status of the test on the line above, which is what ok reports
	ok "$r: is not licensed open by accident" $? "it is $kind"
	remote=$(git -C "$root/$r" remote -v 2>/dev/null | head -1)
	[ -z "$remote" ]
	ok "$r: has no publish remote configured" $? "$remote"
	check_change_date "$r" "$root/$r/LICENSE"
done

echo
echo "== what this gate does not cover"
cat <<'NOTE'
  - Whether a dependency's licence is compatible with Apache-2.0. It checks
    that every direct dependency is attributed, not that the attribution is
    right, and transitive dependencies are not walked at all.
  - Whether the code is any good, or whether the README is true. A repository
    can pass every check here and still be unusable.
  - Git history. These checks read the working tree and the tracked file list;
    a secret removed in a later commit is still in the history of a repository
    that gets published.
  - Trademarks, patents and export classification.
NOTE

echo
printf '  %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
