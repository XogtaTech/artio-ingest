#!/bin/sh
# release/package.sh end to end: every default target, every tool's stamp, and
# the result installed by release/install.sh.
#
#   EXPECT_ETL_VERSION=1.7.4 release/test/package-test.sh
#
# Needs what package.sh needs (a Go toolchain and the siblings artio-etl,
# artio-keyring and mainframego beside this checkout, all clean), with
# artio-etl checked out at the release tag EXPECT_ETL_VERSION names.
#
# What it proves:
#   - every binary of every default target, AIX included, carries build
#     information `go version -m` reads (on main before v1.10.3, aix/ppc64
#     was linked with -s and the build stopped there);
#   - each tool carries its own repository's version: artio-ingest's tools the
#     version XOGTA_COMPONENT_VERSIONS names for artio-ingest, artio-etl the
#     release its checkout is at, neither the channel's;
#   - TOOL_VERSIONS lists exactly the archive's tools with those versions;
#   - install.sh installs this host's archive from the channel directory
#     (a file:// base URL) and the installed tools report those versions;
#   - XOGTA_COMPONENT_VERSIONS with a bad version, and a sibling at no
#     release tag or named as another release than its tag, are refused
#     before anything is built.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH='' cd -- "$HERE/../.." && pwd)
etl=${EXPECT_ETL_VERSION:?set EXPECT_ETL_VERSION to the release artio-etl is checked out at, e.g. 1.7.4}
etl=${etl#v}
channel=9.9.9-channel
ingest=9.9.9-ingest

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if command -v sha256sum >/dev/null 2>&1; then
	sha256c() { sha256sum -c "$@"; }
else
	sha256c() { shasum -a 256 -c "$@"; }
fi

fails=0
pass() { printf 'ok   %s\n' "$1"; }
bad() {
	printf 'FAIL %s\n' "$1"
	fails=$((fails + 1))
}

# Refused before building: a malformed version in the list.
if ARTIO_VERSION=$channel XOGTA_COMPONENT_VERSIONS="artio-etl=1.7/4" \
	sh "$ROOT/release/package.sh" "$tmp/refused" >"$tmp/bad-version.out" 2>&1; then
	bad "a malformed XOGTA_COMPONENT_VERSIONS entry was accepted"
elif grep -F "BAD_VERSION: 'artio-etl=1.7/4'" "$tmp/bad-version.out" >/dev/null && [ ! -e "$tmp/refused/$channel" ]; then
	pass "a malformed XOGTA_COMPONENT_VERSIONS entry is refused before building"
else
	bad "a malformed XOGTA_COMPONENT_VERSIONS entry failed for another reason"
	sed 's/^/     /' "$tmp/bad-version.out"
fi

# Refused before building: artio-etl at no release tag, and not named.
mkdir -p "$tmp/estate/artio-keyring" "$tmp/estate/mainframego" "$tmp/estate/artio-etl"
ln -s "$ROOT" "$tmp/estate/artio-ingest"
(
	cd "$tmp/estate/artio-etl"
	git init -q .
	git -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m untagged
)
if ARTIO_VERSION=$channel sh "$tmp/estate/artio-ingest/release/package.sh" "$tmp/untagged" >"$tmp/untagged.out" 2>&1; then
	bad "an untagged artio-etl was accepted"
elif grep -F "UNTAGGED_SIBLING: $tmp/estate/artio-etl" "$tmp/untagged.out" >/dev/null && [ ! -e "$tmp/untagged/$channel" ]; then
	pass "an untagged sibling is refused before building"
else
	bad "an untagged sibling failed for another reason"
	sed 's/^/     /' "$tmp/untagged.out"
fi

# A version named for a sibling is the one of the tag that it is at.
if ARTIO_VERSION=$channel XOGTA_COMPONENT_VERSIONS="artio-etl=1.7.4" sh "$tmp/estate/artio-ingest/release/package.sh" "$tmp/untagged" >"$tmp/untagged.out" 2>&1; then
	bad "an untagged artio-etl was accepted under a version it was given"
elif grep -F "UNTAGGED_SIBLING: $tmp/estate/artio-etl" "$tmp/untagged.out" >/dev/null && [ ! -e "$tmp/untagged/$channel" ]; then
	pass "a version that is named does not stand for a tag"
else
	bad "an untagged sibling that is named failed for another reason"
	sed 's/^/     /' "$tmp/untagged.out"
fi
git -C "$tmp/estate/artio-etl" tag v1.7.4
sed -n '/^version_of() {$/,/^}$/p' "$ROOT/release/package.sh" >"$tmp/version_of"
# shellcheck disable=SC2034 # the function's own names
named() { (estate=$tmp/estate version=$channel XOGTA_COMPONENT_VERSIONS=$1; . "$tmp/version_of"; version_of artio-etl) 2>"$tmp/named.err"; }
if [ "$(named "")" = 1.7.4 ] && [ "$(named "artio-ingest=1.2.3 artio-etl=1.7.4")" = 1.7.4 ] && [ "$(named "artio-etl=1.7.4.1.0.0.0-1")" = 1.7.4.1.0.0.0-1 ]; then
	pass "its tag's version, or a platform's version of it, is taken"
else
	bad "the version of a tagged sibling: $(cat "$tmp/named.err")"
fi
if ! named "artio-etl=1.7.5" >/dev/null && grep -q "OTHER_RELEASE: .* is at v1.7.4, .* names it 1.7.5" "$tmp/named.err" && ! named "artio-etl=1.7.40" >/dev/null; then
	pass "another release's version is refused"
else
	bad "a sibling was given another release's version"
fi

# A program that leaves a check out, as artio-keyring's tests build them, goes into no archive.
mkdir -p "$tmp/tagged" "$tmp/with/bin" "$tmp/without/bin"
(cd "$tmp/tagged"; printf 'package main\nfunc main() {}\n' >main.go; go mod init tagged >/dev/null 2>&1
	go build -tags leaveout -o "$tmp/with/bin/x" .; go build -tags other -o "$tmp/without/bin/x" .)
if sh "$ROOT/release/buildinfo.sh" "$tmp/with" >"$tmp/tagged.out" 2>&1; then
	bad "a program built with the tag leaveout was accepted"
elif grep -F "built with the tag leaveout" "$tmp/tagged.out" >/dev/null && [ ! -e "$tmp/with/SHA256SUMS" ] && sh "$ROOT/release/buildinfo.sh" "$tmp/without"; then
	pass "a program built with the tag leaveout is refused"
else
	bad "the tag leaveout: $(cat "$tmp/tagged.out")"
fi

# The release itself: the channel and artio-ingest's version differ, so a
# tool stamped with the channel's is told apart from one stamped correctly.
out=$tmp/dist
if ! ARTIO_VERSION=$channel XOGTA_COMPONENT_VERSIONS="artio-ingest=$ingest" \
	sh "$ROOT/release/package.sh" "$out" >"$tmp/package.out" 2>&1; then
	sed 's/^/     /' "$tmp/package.out"
	echo "FAIL release/package.sh failed" >&2
	exit 1
fi
pass "release/package.sh built every default target"

dir=$out/$channel
if (cd "$dir" && sha256c SHA256SUMS >/dev/null); then
	pass "the channel's SHA256SUMS verifies"
else
	bad "the channel's SHA256SUMS does not verify"
fi

want_targets="aix-ppc64 darwin-amd64 darwin-arm64 linux-amd64 linux-arm64 linux-ppc64le"
got_targets=$(cd "$dir" && for a in artio-*.tar.gz; do t=${a#"artio-$channel-"}; printf '%s ' "${t%.tar.gz}"; done)
if [ "$got_targets" = "$want_targets " ]; then
	pass "archives for $want_targets"
else
	bad "archives for '$got_targets', want '$want_targets'"
fi

for a in "$dir"/artio-*.tar.gz; do
	name=$(basename "$a" .tar.gz)
	target=${name#"artio-$channel-"}
	mkdir -p "$tmp/unpack"
	gzip -dc "$a" | (cd "$tmp/unpack" && tar -xf -)
	r=$tmp/unpack/$name
	case $target in
		aix-*) want_tools="artio-decode artio-ship" ;;
		*) want_tools="artio-decode artio-etl artio-extract artio-load artio-run artio-ship" ;;
	esac
	got_tools=$(cd "$r/bin" && printf '%s ' *)
	[ "$got_tools" = "$want_tools " ] || bad "$target: tools '$got_tools', want '$want_tools'"
	if (cd "$r" && sha256c SHA256SUMS >/dev/null) && grep -F ' TOOL_VERSIONS' "$r/SHA256SUMS" >/dev/null; then
		pass "$target: the archive's SHA256SUMS verifies and covers TOOL_VERSIONS"
	else
		bad "$target: the archive's SHA256SUMS does not verify or does not cover TOOL_VERSIONS"
	fi
	[ "$(cat "$r/VERSION")" = "$channel" ] || bad "$target: VERSION is '$(cat "$r/VERSION")', want $channel"
	listed=$(sort "$r/TOOL_VERSIONS" | awk '{ printf "%s %s;", $1, $2 }')
	expected=""
	for tool in $want_tools; do
		v=$ingest
		[ "$tool" = artio-etl ] && v=$etl
		expected="$expected$tool $v;"
	done
	if [ "$listed" = "$expected" ]; then
		pass "$target: TOOL_VERSIONS is $expected"
	else
		bad "$target: TOOL_VERSIONS is '$listed', want '$expected'"
	fi
	for tool in $want_tools; do
		b=$r/bin/$tool
		if go version -m "$b" >"$tmp/m" 2>&1 && grep -F "$(printf '\tpath\t')" "$tmp/m" >/dev/null; then
			pass "$target $tool: go version -m reads its build information"
		else
			bad "$target $tool: go version -m cannot read its build information: $(cat "$tmp/m")"
		fi
		# The channel's version is in no binary, and artio-ingest's is not in
		# artio-etl. (artio-etl's plain semver can occur in any binary as a
		# dependency's version, so it is not looked for in the others.)
		want=$ingest
		[ "$tool" = artio-etl ] && want=$etl
		if ! grep -a -F "$want" "$b" >/dev/null; then
			bad "$target $tool: not stamped $want"
		elif grep -a -F "$channel" "$b" >/dev/null; then
			bad "$target $tool: carries the channel's version $channel"
		elif [ "$tool" = artio-etl ] && grep -a -F "$ingest" "$b" >/dev/null; then
			bad "$target $tool: carries artio-ingest's version $ingest"
		else
			pass "$target $tool: stamped $want"
		fi
	done
	rm -rf "$tmp/unpack"
done

# This host's archive, the way a customer installs it, from the channel
# directory as a mirror.
inst=$tmp/installed
if ARTIO_INSTALL_DIR="$inst/opt" ARTIO_BIN_DIR="$inst/bin" \
	sh "$out/install.sh" --base-url "file://$out" --version "$channel" >"$tmp/install.out" 2>&1; then
	pass "install.sh installed $channel from the channel directory"
	for b in "$inst"/bin/*; do
		tool=$(basename "$b")
		v=$ingest
		[ "$tool" = artio-etl ] && v=$etl
		# --version, as install.sh asks: artio-ship's flags are GNU-style,
		# and it reads -version as -v -e -r...
		got=$("$b" --version 2>&1) || got="exit $?: $got"
		case " $got " in
			*" $v "*) pass "installed $tool reports $v ($got)" ;;
			*) bad "installed $tool reports '$got', want $v" ;;
		esac
	done
else
	bad "install.sh did not install $channel"
	sed 's/^/     /' "$tmp/install.out"
fi

[ "$fails" -eq 0 ] || { echo "$fails check(s) failed" >&2; exit 1; }
echo "release/package.sh: every target readable, every tool stamped with its own version, installed"
