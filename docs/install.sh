#!/bin/sh
# Install the platform's binaries into a prefix.
#
# This is the published installation procedure, and it is a script rather than
# a list of commands in a document for one reason: a document drifts and a
# script fails. docs/INSTALL.md explains what this does and when to use it;
# qualification/Dockerfile runs this exact file in a container that has never
# seen the project, so a procedure that has stopped working stops the build.
#
# Usage:  sh docs/install.sh [prefix]     (default /usr/local)
#
# What it needs: a Go toolchain, and the estate checked out as sibling
# directories — artio-ingest, artio-keyring and artio-etl under one parent. The modules reach
# each other through go.mod replace lines pointing at those siblings, so a
# single repository will not build on its own. That is a real constraint of the
# layout and not an accident of this script.
set -eu

prefix=${1:-/usr/local}
bin="$prefix/bin"
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
estate=$(CDPATH= cd -- "$here/.." && pwd)

# The full set, derived once from the replace directives rather than
# remembered. A clean-environment build found mainframego missing from an
# earlier version of this list: on a development machine every sibling is
# already there, so an undocumented dependency costs nothing until somebody
# installs from scratch.
#
#   grep -h '=> \.\./\.\./' artio-ingest/*/go.mod artio-etl/go.mod
#
for sibling in artio-keyring artio-etl mainframego; do
	if [ ! -d "$estate/$sibling" ]; then
		echo "MISSING_SIBLING: $estate/$sibling is not there." >&2
		echo "The modules reach each other through go.mod replace directives, so artio," >&2
		echo "artio-keyring, artio-etl and mainframego have to sit under one parent directory." >&2
		exit 1
	fi
done

mkdir -p "$bin"

# What this build calls itself.
#
# Every manifest the platform wrote used to record tool_version "dev", because
# the field existed and nothing set it. A chain-of-custody record that cannot
# say which build produced it answers the easy half of the question and not the
# half that matters when someone asks whether a run predates a fix. So the
# version is stamped here, at the one place a build becomes an installation.
#
# Taken from git when there is a git, and overridable for a build from a
# tarball, which has no revision to read.
version=${ARTIO_VERSION:-}
revision=${ARTIO_REVISION:-}
if [ -z "$version" ] && command -v git >/dev/null 2>&1 && [ -d "$here/.git" ]; then
	version=$(cd "$here" && git describe --tags --always --dirty 2>/dev/null || echo dev)
	revision=$(cd "$here" && git rev-parse HEAD 2>/dev/null || echo "")
fi
version=${version:-dev}
stamp="-X github.com/xogtatech/artio-ingest/artio-obs/version.Version=$version"
if [ -n "$revision" ]; then
	stamp="$stamp -X github.com/xogtatech/artio-ingest/artio-obs/version.Revision=$revision"
fi
echo "version $version"

# The order is not load-bearing — the module graph decides that — but the list
# is: these are the programs a deployment runs, and anything not here is a
# library or a development tool.
echo "installing into $bin"
( cd "$here/artio-decode" && go build -ldflags "$stamp" -o "$bin/artio-decode" ./cmd/artio-decode )
( cd "$here/artio-extract" && go build -ldflags "$stamp" -o "$bin/artio-extract" ./cmd/artio-extract )
( cd "$here/artio-ship" && go build -ldflags "$stamp" -o "$bin/artio-ship" ./cmd/artio-ship )
( cd "$here/artio-load" && go build -ldflags "$stamp" -o "$bin/artio-load" ./cmd/artio-load )
( cd "$here/artio-run" && go build -ldflags "$stamp" -o "$bin/artio-run" ./cmd/artio-run )
# artio-etl is its own module with its own version variable, so it takes its own
# stamp rather than artio-obs's.
etlstamp="-X github.com/xogtatech/artio-etl/internal/version.Version=$version"
if [ -n "$revision" ]; then
	etlstamp="$etlstamp -X github.com/xogtatech/artio-etl/internal/version.Revision=$revision"
fi
( cd "$estate/artio-etl" && go build -ldflags "$etlstamp" -o "$bin/artio-etl" ./cmd/artio-etl )

# The variants that need a C library are deliberately not built here. They fail
# on a machine without the vendor's driver, and a failure at install time for
# something most deployments do not use would make the whole procedure look
# broken. docs/native-drivers.md covers them.

echo "installed:"
for tool in artio-decode artio-extract artio-ship artio-load artio-run artio-etl; do
	printf '  %s\n' "$bin/$tool"
done
