#!/bin/sh
# Every repository's gate, in one command.
#
#   ci/check-estate.sh
#
# The platform is nine repositories that are deployed together and tested
# apart. Each carries its own ci/check.sh, and this runs all of them, because
# the failure that matters most is the one in the repository nobody was
# working in.
#
# Repositories are expected as siblings of this one, which is how the demo
# deployment already reaches them (deploy/platform-demo refers to ../../..).
# One that is absent is reported and skipped rather than failing the run: a
# checkout of artio alone is a legitimate thing to have.
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)

# artio-orchestra's gate predates this and runs a different set — python, helm, its own
# schema compatibility check — so it is invoked by the same name and left to
# say what it means.
repos="artio-ingest artio-etl artio-dr artio-orchestra artio-keyring mainframego mainframeconv artio-custody thriftsasl"

failed=""
missing=""
passed=""

for r in $repos; do
	gate="$root/$r/ci/check.sh"
	if [ ! -x "$gate" ]; then
		missing="$missing $r"
		continue
	fi
	echo "======== $r"
	if sh "$gate"; then
		passed="$passed $r"
	else
		failed="$failed $r"
	fi
done

echo
echo "======== estate"
[ -n "$passed" ] && echo "passed: $passed"
[ -n "$missing" ] && echo "no gate:$missing"
if [ -n "$failed" ]; then
	echo "FAILED:$failed"
	exit 1
fi
echo
echo "Every gate prints what it does not cover. Nothing here reaches a live"
echo "database, a cloud catalog, or a running cluster; those are in each"
echo "repository's own list and in deploy/platform-demo."
