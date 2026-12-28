#!/bin/sh
# Everything the ingestion platform claims, checked in one command.
#
#   ci/check.sh
#
# There is a GitHub workflow beside this file, which runs the same checks on
# every push. When this script was first written that workflow had no remote to
# run on, and two of the modules in its matrix carried files gofmt would
# rewrite, which its own formatting step would have failed on. A gate that
# cannot fire does not hold anything — it records an intention.
#
# This script covers more than the workflow does: the
# workflow names ten modules and the repository has fifteen. The five it
# leaves out are the deploy/ tools, and two of them were among the unformatted.
# Modules are found here rather than listed, so the next one cannot be missed
# the same way.
#
# What it does not cover is printed at the end.
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"

modules=$(find . -name go.mod \
	-not -path '*/vendor/*' -not -path '*/third_party/*' \
	-not -path '*/node_modules/*' -not -path '*/.claude/*' \
	-exec dirname {} \; | sort)

for m in $modules; do
	echo "== $m"
	(
		cd "$m"
		unformatted=$(gofmt -l . | grep -vE 'vendor/|third_party/' || true)
		if [ -n "$unformatted" ]; then
			echo "gofmt would rewrite:" >&2
			echo "$unformatted" >&2
			exit 1
		fi
		go vet ./...
		# Into a temporary directory when there is anything to write: `go build
		# ./...` puts a binary beside every main package, and some of those
		# binaries are committed, so the gate left the working tree dirty every
		# time it ran. A module with no main package writes nothing and takes
		# the plain form, because -o wants somewhere to put something.
		if go list -f '{{if eq .Name "main"}}x{{end}}' ./... | grep -q x; then
			go build -o "$(mktemp -d)/" ./...
		else
			go build ./...
		fi
		go test ./... -race -count=1 -timeout=900s
	)
done

# artio-ship's release targets. The loop above builds for this host only, and
# artio-ship ships static binaries for every platform its Makefile names, AIX
# among them, so each is compiled here as the workflow compiles them.
echo "== artio-ship cross-compile"
(
	cd artio-ship
	for target in linux/amd64 linux/arm64 darwin/amd64 darwin/arm64 windows/amd64 aix/ppc64; do
		echo "   $target"
		CGO_ENABLED=0 GOOS=${target%/*} GOARCH=${target#*/} go build -trimpath -o /dev/null ./cmd/artio-ship
	done
)

# The heap measurements, uninstrumented.
#
# They skip themselves under -race, and for a good reason: the detector
# allocates in proportion to allocation traffic, which is the very thing the
# two implementations differ in, so the measurement becomes one of the
# detector. Skipping them there and not running them anywhere would quietly
# drop the guarantee, so they are run here on their own.
echo "== memory (no -race)"
(cd artio-load && go test ./internal/ingest/ -run 'Holds|Memory|Heap' -count=1 -timeout=300s)

# The manifest chain through the three tools together, over SQLite and local
# Iceberg catalogs (needs sqlite3 and jq). The unit tests hold each tool to its
# half; this is the two halves meeting, with the rows counted.
echo "== manifest chain"
tests/manifest-chain/run.sh
# On S3 too where Go reads SSL_CERT_FILE, which is Linux.
if [ "$(uname)" = Linux ]; then tests/no-overwrite/run.sh; else LOCAL_ONLY=1 tests/no-overwrite/run.sh; fi

# The guide's evidence. Every screenshot it shows is a file in the repository,
# and a guide that points at one which is no longer there is broken for the
# reader and nobody else — the document renders, the image is a blank, and the
# PDF ships. Cheap to check, so it is checked.
echo "== guide evidence"
(
	cd deploy/platform-demo
	missing=0
	for f in $(grep -oE '!\[[^]]*\]\([^)]+\)' GUIDE.md | sed -E 's/.*\(([^)]+)\)/\1/'); do
		if [ ! -f "$f" ]; then
			echo "GUIDE.md references a missing file: $f" >&2
			missing=$((missing + 1))
		fi
	done
	[ "$missing" -eq 0 ] || exit 1
)

# No credential in any contract, fixture or artifact. The same scan the
# workflow runs, which is worth having here for the same reason as the rest.
echo "== secrets in contracts"
(cd artio-secrets && go run ./cmd/scan-secrets \
	../deploy/scale/artifacts/contracts \
	../deploy/testbed/contracts \
	../deploy/blogstack/contracts \
	../tests/liverun-artifacts/contracts \
	../artio-run/internal/contract/testdata \
	../artio-run/internal/governance/testdata)

# The Kerberos test cluster's libraries never reach a release archive.
echo "== no test-cluster jars in releases"
sh ci/no-test-jars.sh --self-test

# One version of every XogtaTech module: two go.mod files requiring the same
# github.com/xogtatech/... module at different versions fail here.
echo "== one version of each XogtaTech module"
sh ci/one-version.sh --self-test
sh ci/one-version.sh

# Pins behind the tree. A command requires this repository's libraries at
# tagged module versions (<dir>/vX.Y.Z; no replace, so that `go install` of it
# works), and is built and tested above against those pins, not against the
# library in this checkout. A library changed since its pin is therefore not
# yet in the command: that is a fact worth seeing, not a failure — it is how
# every library change looks between its push and the re-pin.
echo "== pins behind the tree"
for m in $modules; do
	grep -oE 'github\.com/xogtatech/artio-ingest/[A-Za-z0-9_./-]+ v[0-9]+\.[0-9]+\.[0-9]+[^ ]*' "$m/go.mod" |
		while read -r path version; do
			dir=${path#github.com/xogtatech/artio-ingest/}
			case $version in
			v0.0.0-*) sha=${version##*-} ;;  # a pseudo-version names its commit
			*) sha=$(git rev-parse -q --verify "$dir/$version^{commit}" || echo "$dir/$version") ;;
			esac
			if ! git cat-file -e "$sha^{commit}" 2>/dev/null; then
				echo "   $m: $dir pinned at $version, which is not in this clone (git fetch --tags)"
			elif ! git diff --quiet "$sha" HEAD -- "$dir" ":(exclude)$dir/*.md"; then
				echo "   $m: $dir pinned at $version; it has changed since (tag it, then go get $path@<version>)"
			fi
		done
done

cat <<'GAPS'

== passed. what this gate does not cover:

  - The live databases and the cloud catalogs. Everything here runs against
    fixtures, or against a real Iceberg catalog in a temp warehouse. Glue,
    BigLake and Unity are reached only when one is named:
    `ARTIO_CONFORMANCE_PROVIDER=… go test ./internal/ice -run Conformance`
    in artio-load, which prints the providers it could not check.
  - The Delta adapter, which is behind a build tag and unused: the platform
    moved to Iceberg. `go test -tags delta ./internal/delta/` runs its store
    contract, and cannot be folded in here — the tagged build panics at init,
    because delta-go pulls arrow v14 and the Iceberg path pulls v18 and both
    register Flight.proto. It is dead weight rather than an uncovered gate.
  - artio-ingest-api and artio-ingest-ui. The workflow runs pytest and the UI build; this
    does not, because neither has its dependencies installed by default.
  - Fuzzing beyond its seed corpus, and throughput. Nothing here fails when
    the platform gets slower.
GAPS
