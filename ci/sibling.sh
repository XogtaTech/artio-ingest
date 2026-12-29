#!/usr/bin/env bash
# A repository at one of its release tags, for a workflow.
#
#   ci/sibling.sh <repository's URL> <tag> <directory>    makes the directory, and says which commit it took
#   ci/sibling.sh --self-test
#
# It asks for refs/tags/<tag>. By the bare name, git clone --branch and actions/checkout take a branch of that name
# when there is one, and what is tested is then not the release. The commit it has is compared with the tag's, asked
# for once more; anything else than the same ends it with 1.
set -euo pipefail

# asked <what git is to do>: over the network. git can stand still for half an hour, whatever its own settings say (#170), so it is ended. macOS has no "timeout".
asked() { if command -v timeout >/dev/null; then timeout -k 5 90 git "$@"; else git "$@"; fi; }
sibling() ( # sibling <url> <tag> <directory>
	url=$1 ref=refs/tags/$2 dir=$3
	[ ! -e "$dir" ] || { echo "sibling.sh: $dir is there already" >&2; exit 1; }
	git init -q "$dir"
	n=1; until asked -C "$dir" fetch -q --depth 1 --no-tags "$url" "$ref:$ref"; do
		[ $n -lt 3 ] || { echo "sibling.sh: $url has no tag $2, or did not answer" >&2; exit 1; }
		n=$((n + 1)); sleep "${SIBLING_PAUSE:-10}"
	done
	git -C "$dir" -c advice.detachedHead=false checkout -q "$ref"
	is=$(git -C "$dir" rev-parse HEAD)
	# An annotated tag has two lines; the one with ^{} is the commit.
	said=$(asked ls-remote "$url" "$ref" "$ref^{}") || { echo "sibling.sh: $url did not say what $2 is" >&2; exit 1; }
	should=$(awk '{ last = $1 } END { print last }' <<<"$said")
	[ "$is" = "$should" ] || { echo "sibling.sh: $2 of $url is $should, and $is was taken" >&2; exit 1; }
	echo "$url $2 = $is"
)

self_test() {
	local fails=0 released later
	d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
	export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
	export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null SIBLING_PAUSE=0
	want() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: $3, not $2"; fails=1; fi; }
	took() { sibling "file://$d/r" "$1" "$d/$2" >"$d/said" 2>&1 && git -C "$d/$2" rev-parse HEAD || echo refused; }
	git init -q -b main "$d/r"
	git -C "$d/r" commit -q --allow-empty -m released; released=$(git -C "$d/r" rev-parse HEAD)
	git -C "$d/r" tag v1; git -C "$d/r" tag -a -m two v2
	git -C "$d/r" commit -q --allow-empty -m later; later=$(git -C "$d/r" rev-parse HEAD)
	git -C "$d/r" branch v1; git -C "$d/r" branch v2; git -C "$d/r" branch v3
	git clone -q --branch v1 "file://$d/r" "$d/clone" 2>/dev/null
	want "git clone --branch takes a branch with the tag's name" "$later" "$(git -C "$d/clone" rev-parse HEAD)"
	want "the tag is taken, not the branch" "$released" "$(took v1 a)"
	want "an annotated tag as well" "$released" "$(took v2 b)"
	want "git describe names it" v2 "$(git -C "$d/b" describe --tags --exact-match)"
	want "a branch alone is no release" refused "$(took v3 c)"
	want "a directory that is there is left alone" refused "$(took v1 a)"
	# The first two tries end, as when the network stands still.
	: >"$d/tries"; asked() { [ "$1" = ls-remote ] || echo x >>"$d/tries"; [ "$(wc -l <"$d/tries")" -ge 3 ] && command git "$@"; }
	want "a fetch that ends is tried again" "$released" "$(took v1 f)"
	# The tag is moved between the two questions.
	asked() { if [ "$1" = ls-remote ]; then echo "$later	refs/tags/v1"; else command git "$@"; fi; }
	want "another commit than the tag's is refused" refused "$(took v1 d)"
	asked() { if [ "$1" = ls-remote ]; then return 1; else command git "$@"; fi; }
	want "no answer about the tag is no answer" refused "$(took v1 e)"
	return $fails
}

case ${1:-} in
--self-test) self_test ;;
*) [ $# = 3 ] || { sed -n '2,5p' "$0" >&2; exit 2; }; sibling "$@" ;;
esac
