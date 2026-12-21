#!/bin/sh
# Build the binary release that customers install with release/install.sh.
#
# Customers get binaries, never source. docs/install.sh builds from a checkout
# of four sibling repositories and stays the internal and qualification path;
# this is the one whose output leaves the building. Everything it publishes is
# under <outdir>, in the layout install.sh expects to find at its base URL:
#
#   <outdir>/install.sh
#   <outdir>/latest.txt                                  the default version
#   <outdir>/<version>/artio-<version>-<os>-<arch>.tar.gz
#   <outdir>/<version>/artio-<version>-<os>-<arch>.BUILDINFO.txt
#   <outdir>/<version>/SHA256SUMS                         archives and inventories
#
# Each archive carries BUILDINFO.txt (`go version -m` per binary: the module
# versions actually linked) and its own SHA256SUMS over bin/* and that file;
# the inventory is also published beside the archive, so which Connect is in
# the shipped extractor can be read without unpacking anything.
#
# Upload <outdir> as it is. A published version directory is never rewritten:
# an admin who installed 1.4.0 last month and installs it again today must get
# the same bytes, and SHA256SUMS is only a promise if it cannot change.
#
# Usage:  ARTIO_VERSION=1.4.0 sh release/package.sh [outdir]   (default ./dist)
#
#   ARTIO_SET_LATEST=no   publish without moving latest.txt (a patch to an
#                         older line)
#   ARTIO_ALLOW_DIRTY=yes rehearse from uncommitted trees; never publish that
#
# Needs a Go toolchain and the estate checked out as siblings, the same as
# docs/install.sh.
set -eu

version=${ARTIO_VERSION:?set ARTIO_VERSION to the release being cut, e.g. 1.4.0}
version=${version#v}
case $version in
	*[!0-9A-Za-z.+-]* | "" | .* ) echo "BAD_VERSION: '$version'" >&2; exit 1 ;;
esac

here=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
estate=$(CDPATH='' cd -- "$here/.." && pwd)
out=${1:-$here/dist}
mkdir -p "$out"
out=$(CDPATH='' cd -- "$out" && pwd)

if [ -e "$out/$version" ]; then
	echo "ALREADY_RELEASED: $out/$version exists. A published version is immutable; cut a new one." >&2
	exit 1
fi

for sibling in artio-keyring artio-etl mainframego; do
	if [ ! -d "$estate/$sibling" ]; then
		echo "MISSING_SIBLING: $estate/$sibling is not there (see docs/INSTALL.md)." >&2
		exit 1
	fi
done

if command -v sha256sum >/dev/null 2>&1; then
	sha256() { sha256sum "$@"; }
elif command -v shasum >/dev/null 2>&1; then
	sha256() { shasum -a 256 "$@"; }
else
	echo "NO_SHA256: need sha256sum or shasum." >&2
	exit 1
fi

# A release is built from commits, in all four repositories: a binary carrying
# a sibling's uncommitted change cannot be rebuilt or traced to anything.
# ARTIO_ALLOW_DIRTY=yes is for rehearsing this script, never for publishing.
if [ "${ARTIO_ALLOW_DIRTY:-no}" != yes ] && command -v git >/dev/null 2>&1; then
	for repo in "$here" "$estate/artio-keyring" "$estate/artio-etl" "$estate/mainframego"; do
		[ -d "$repo/.git" ] || continue
		if [ -n "$(cd "$repo" && git status --porcelain)" ]; then
			echo "DIRTY_TREE: $repo has uncommitted changes; a release is built from commits." >&2
			exit 1
		fi
	done
fi

# Each binary carries the revision of the repository it was built from:
# artio-etl is artio-etl's, not artio's (docs/install.sh stamps artio's on both).
git_head() {
	if command -v git >/dev/null 2>&1 && [ -d "$1/.git" ]; then
		(cd "$1" && git rev-parse HEAD)
	fi
}
revision=${ARTIO_REVISION:-$(git_head "$here")}
etlrevision=${ARTIO_ETL_REVISION:-$(git_head "$estate/artio-etl")}

# -X on a symbol a binary does not have is ignored, so every tool gets every
# stamp: artio-obs's for extract, load and run, and main.version for decode and
# ship (which docs/install.sh never set, so both installed as "dev").
stamp="-s -w -X github.com/xogtatech/artio-ingest/artio-obs/version.Version=$version -X main.version=$version"
etlstamp="-s -w -X github.com/xogtatech/artio-etl/internal/version.Version=$version"
if [ -n "$revision" ]; then
	stamp="$stamp -X github.com/xogtatech/artio-ingest/artio-obs/version.Revision=$revision"
fi
if [ -n "$etlrevision" ]; then
	etlstamp="$etlstamp -X github.com/xogtatech/artio-etl/internal/version.Revision=$etlrevision"
fi

# Where each tool lives: <module dir> <tool>. The module dir is relative to the
# estate so artio-etl, a sibling, sits in the same list.
tools="artio-ingest/artio-decode:artio-decode
artio-ingest/artio-extract:artio-extract
artio-ingest/artio-ship:artio-ship
artio-ingest/artio-load:artio-load
artio-ingest/artio-run:artio-run
artio-etl:artio-etl"

# The platforms, and what each gets. Measured, not assumed: on 2026-09-18 every
# tool cross-compiled for the first five. AIX cannot build extract, load or etl
# (modernc.org/sqlite has no aix libc; atomicgo.dev/keyboard has no aix tty), so
# it ships the mainframe-side pair only: decode the unload, ship it off-host.
# linux/s390x fails to link iceberg-go and is not offered.
targets="linux/amd64:all
linux/arm64:all
linux/ppc64le:all
darwin/amd64:all
darwin/arm64:all
aix/ppc64:artio-decode artio-ship"

# macOS tar records extended attributes (com.apple.provenance on every freshly
# built binary), and GNU tar prints a warning per file when it unpacks them.
# GNU tar stores none unless asked, so only macOS needs telling.
tarflags=""
if [ "$(uname -s)" = Darwin ]; then
	tarflags="--no-xattrs --no-mac-metadata"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
stage="$work/$version"
mkdir -p "$stage"

echo "release $version${revision:+ ($revision)} -> $out/$version"
echo "$targets" | while IFS=: read -r target wanted; do
	os=${target%/*}
	arch=${target#*/}
	name="artio-$version-$os-$arch"
	root="$work/$name"
	mkdir -p "$root/bin"

	echo "$tools" | while IFS=: read -r dir tool; do
		if [ "$wanted" != all ]; then
			case " $wanted " in *" $tool "*) ;; *) continue ;; esac
		fi
		flags=$stamp
		[ "$tool" = artio-etl ] && flags=$etlstamp
		printf '  %-14s %s\n' "$target" "$tool"
		( cd "$estate/$dir" && CGO_ENABLED=0 GOOS=$os GOARCH=$arch \
			go build -trimpath -buildvcs=false -ldflags "$flags" -o "$root/bin/$tool" "./cmd/$tool" )
	done

	# -trimpath should leave no trace of the build machine. Checked rather than
	# trusted, because a leaked path is how a binary tells a customer where the
	# source lives and whose laptop it was built on.
	for f in "$root"/bin/*; do
		if grep -q -F "$estate" "$f"; then
			echo "PATH_LEAK: $f contains $estate" >&2
			exit 1
		fi
	done

	# The resolved module inventory, per binary, and the archive's own sums.
	sh "$here/release/buildinfo.sh" "$root"
	cp "$root/BUILDINFO.txt" "$stage/$name.BUILDINFO.txt"

	cp "$here/LICENSE" "$root/LICENSE"
	cp "$here/THIRD_PARTY_NOTICES.md" "$root/THIRD_PARTY_NOTICES.md"
	cp "$here/THIRD_PARTY_LICENSES.txt" "$root/THIRD_PARTY_LICENSES.txt"
	printf '%s\n' "$version" >"$root/VERSION"
	# The production settings (connector signatures required, sandbox strict):
	# what a production host loads as its environment file.
	mkdir -p "$root/etc"
	cp "$here/release/etc/artio-production.env" "$root/etc/artio-production.env"

	# gzip rather than tar -z: AIX tar has no -z, and install.sh unpacks with
	# gzip -dc | tar -xf - for the same reason.
	( cd "$work" && tar $tarflags -cf - "$name" | gzip -9 >"$stage/$name.tar.gz" )
	rm -rf "$root"
done

# Nothing from the Kerberos test cluster (tests/kerberos-cdp) is released.
sh "$here/ci/no-test-jars.sh" "$stage"/*.tar.gz

( cd "$stage" && sha256 *.tar.gz *.BUILDINFO.txt >SHA256SUMS )

mv "$stage" "$out/$version"
cp "$here/release/install.sh" "$out/install.sh"
# A patch to an older line (1.3.5 after 1.4.0) must not become what a plain
# `curl | sh` installs, so moving latest can be declined.
if [ "${ARTIO_SET_LATEST:-yes}" = yes ]; then
	printf '%s\n' "$version" >"$out/latest.txt"
fi

echo "published tree:"
( cd "$out" && find . -type f | sort | sed 's/^\./  /' )
cat "$out/$version/SHA256SUMS"
