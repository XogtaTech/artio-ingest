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
#
# The read is bounded: the block carries a `limit` of REVEAL_ROWS (default
# 1,000), at or under the vaults' default bulk_above of 10,000 values a grant
# may reveal in the clear per window. An unbounded read of a bench table is
# refused `bulk` by both vaults, so a pipeline without the limit fails here.
# A REVEAL_ROWS that is not a positive whole number is refused.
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
	# The read is a bounded sample, under the default bulk_above.
	if ! limit=$(python3 -I -c 'import json, sys
b = json.load(open(sys.argv[1]))["pipeline"]["blocks"]
l = [x.get("limit") for x in b]
ok = all(isinstance(n, int) and 0 < n <= 10000 for n in l)
print(",".join(str(n) for n in l))
sys.exit(0 if ok else 1)' "$dir/reveal.pipeline.json"); then
		printf 'FAIL %-8s the read is not bounded under bulk_above: limit %s\n' "$mode" "$limit" >&2
		failed=1
	fi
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

# REVEAL_ROWS sets the limit, and anything but a positive whole number is
# refused before a pipeline is written.
dir=$tmp/rows
mkdir -p "$dir"
REVEAL_ROWS=250 sh "$reveal" --pipeline-only "$dir" bench.wide ci-rows both
got=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["pipeline"]["blocks"][0].get("limit"))' "$dir/reveal.pipeline.json")
if [ "$got" = 250 ]; then
	echo "ok   REVEAL_ROWS=250 reads 250 rows"
else
	echo "FAIL REVEAL_ROWS=250 gave limit $got" >&2
	failed=1
fi
for bad in 0 -5 1e4 all " "; do
	if REVEAL_ROWS=$bad sh "$reveal" --pipeline-only "$tmp/bad" bench.wide ci-bad both 2>/dev/null; then
		echo "FAIL REVEAL_ROWS='$bad' was accepted" >&2
		failed=1
	else
		echo "ok   REVEAL_ROWS='$bad' refused"
	fi
done
exit "$failed"
