#!/bin/sh
# The estate's reveal pipeline, as roles/target/reveal.sh writes it, passes
# `artio-etl validate` for every mode.
#
#   release/estate/test/reveal-validate-test.sh <artio-etl binary>
#
# validate answers what run answers before it reads a row: the document's
# structure, whether this engine can run it, and egress — clear values go only
# to a destination on premises. A reveal.sh that wrote a pipeline the pinned
# engine refuses (a landed table under --warehouse is one) used to be found on
# an installed estate; this finds it in CI. Nothing is opened: validate reads
# the connections and catalogs files as they state themselves.
set -eu

etl=${1:?usage: reveal-validate-test.sh <artio-etl binary>}
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
reveal=$here/../roles/target/reveal.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

failed=0
for mode in both card subject none; do
	dir=$tmp/$mode
	mkdir -p "$dir"
	sh "$reveal" --pipeline-only "$dir" bench.wide "ci-$mode" "$mode"
	if out=$("$etl" validate --file "$dir/reveal.pipeline.json" \
		--connections-file "$dir/connections.json" --catalogs-file "$dir/catalogs.json" 2>&1); then
		printf 'ok   %-8s %s\n' "$mode" "$(printf '%s\n' "$out" | tr '\n' ' ')"
		case $mode in
			none ) ;;
			* )
				# A revealing pipeline states its destination's egress; it must
				# be the local directory, permitted.
				case $out in
					*"egress: "*"permitted"*) ;;
					* ) echo "FAIL $mode: validate did not report a permitted destination" >&2; failed=1 ;;
				esac ;;
		esac
	else
		printf 'FAIL %-8s\n%s\n' "$mode" "$out" >&2
		failed=1
	fi
done
exit "$failed"
