#!/bin/sh
# One version of every XogtaTech module across this repository.
#
#   ci/one-version.sh [ROOT]      check every go.mod under ROOT (default: the repository)
#   ci/one-version.sh --self-test prove it refuses a split and passes agreement
#
# Every go.mod here (the commands, the libraries, deploy/ and third_party/)
# is read, and each github.com/xogtatech/... module it requires, directly or
# // indirect, is collected with its version. Two modules requiring the same
# XogtaTech module at different versions fail the check, naming each
# version and who requires it: the decoder and the extractor once ran
# different mainframeconv releases (v1.5.1 and v1.5.0), and nothing noticed.
# The fix is to move every requirer to the newest released tag.
set -eu

check() {
	root=$1
	list=$(mktemp)
	# shellcheck disable=SC2064 # expand now: the file is this call's
	trap "rm -f '$list'" EXIT
	find "$root" -name go.mod -not -path '*/vendor/*' -not -path '*/node_modules/*' -not -path '*/.claude/*' |
		sort | while IFS= read -r mod; do
		awk -v mod="${mod#"$root"/}" '
			/^require[ \t]*\(/ { inblock = 1; next }
			inblock && /^\)/   { inblock = 0; next }
			inblock            { print $1, $2, mod; next }
			/^require[ \t]/    { print $2, $3, mod }
		' "$mod"
	done | awk '$1 ~ /^github\.com\/xogtatech\//' >"$list"

	split=$(awk '{ seen[$1 " " $2] = 1 } END { for (k in seen) { split(k, a, " "); n[a[1]]++ } for (p in n) if (n[p] > 1) print p }' "$list" | sort)
	if [ -z "$split" ]; then
		echo "one version of each of $(cut -d' ' -f1 "$list" | sort -u | wc -l | tr -d ' ') XogtaTech modules across $(cut -d' ' -f3 "$list" | sort -u | wc -l | tr -d ' ') go.mod files"
		return 0
	fi
	for p in $split; do
		echo "$p is required at more than one version:" >&2
		awk -v p="$p" '$1 == p { print "   " $2 "  " $3 }' "$list" | sort >&2
	done
	echo "move every requirer to the newest released tag (go get <module>@<tag> && go mod tidy in each)" >&2
	return 1
}

if [ "${1:-}" = --self-test ]; then
	t=$(mktemp -d)
	mkdir -p "$t/a" "$t/b"
	printf 'module example.com/a\n\ngo 1.25\n\nrequire github.com/xogtatech/mainframeconv v1.5.1\n' >"$t/a/go.mod"
	printf 'module example.com/b\n\ngo 1.25\n\nrequire (\n\tgithub.com/xogtatech/gomainframe v1.5.0\n\tgithub.com/xogtatech/mainframeconv v1.5.0 // indirect\n)\n' >"$t/b/go.mod"
	if (check "$t") >/dev/null 2>&1; then
		echo "self-test: a split mainframeconv (v1.5.0 and v1.5.1) passed" >&2
		rm -rf "$t"
		exit 1
	fi
	printf 'module example.com/b\n\ngo 1.25\n\nrequire (\n\tgithub.com/xogtatech/gomainframe v1.5.0\n\tgithub.com/xogtatech/mainframeconv v1.5.1 // indirect\n)\n' >"$t/b/go.mod"
	if ! (check "$t"); then
		echo "self-test: agreeing versions failed" >&2
		rm -rf "$t"
		exit 1
	fi
	rm -rf "$t"
	echo "self-test: a split is refused, agreement passes"
	exit 0
fi

root=${1:-$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)}
check "$root"
