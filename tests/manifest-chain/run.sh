#!/usr/bin/env bash
# The manifest chain through the shipped commands: artio-run runs artio-extract
# over a SQLite table and artio-load into two Iceberg catalogs in local files,
# and `artio-extract verify -chain` reads the result back. No container and no
# network.
#
#   tests/manifest-chain/run.sh [bin dir]
#
# With no directory the three tools are built from this checkout. Every
# scenario checks the table's row count too: a chain that is intact over a
# table loaded twice proves nothing worth having.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "${WORK:?}"' EXIT
BIN=${1:-}
if [ -z "$BIN" ]; then
	BIN=$WORK/bin
	mkdir -p "$BIN"
	for t in artio-extract artio-load artio-run; do
		(cd "$REPO/$t" && go build -o "$BIN/$t" "./cmd/$t")
	done
fi
BIN=$(cd "$BIN" && pwd)

die() {
	echo "FAIL: $*" >&2
	[ -f "$WORK/log" ] && tail -20 "$WORK/log" >&2
	exit 1
}
say() { printf '\n== %s\n' "$*"; }
sql() { sqlite3 "$WORK/src.db" "$1"; }

secret() { # secret <name> <value>: a file only this user reads
	(umask 077 && printf '%s' "$2" >"$WORK/$1")
}

contract() { # contract <name>: orders, incremental, into two catalogs
	cat >"$WORK/$1.yaml" <<YAML
contract: 1
name: $1
source: {kind: sql, engine: sqlite, dsn_ref: "file:$WORK/dsn", table: orders}
schema:
  fields:
    - {name: id, type: integer, nullable: true}
    - {name: note, type: text, nullable: true}
    - {name: updated_at, type: text, nullable: true}
extract: {watermark_column: updated_at}
destination:
  format: iceberg
  table: raw.$1
  landed_prefix: file://$WORK/$1/main
  catalog: {provider: sql, uri: "$WORK/$1/main.db", props_ref: "file:$WORK/$1.main.props"}
  mirrors: ["file://$WORK/$1/also"]
  catalogs_also:
    - name: also
      mirror: file://$WORK/$1/also
      catalog: {provider: sql, uri: "$WORK/$1/also.db", props_ref: "file:$WORK/$1.also.props"}
  load: {mode: append}
  create_if_absent: true
policy: {schema_check: fingerprint, on_drift: fail}
run: {flow: direct-ingest}
YAML
	mkdir -p "$WORK/$1/main" "$WORK/$1/also"
	for c in main also; do
		secret "$1.$c.props" "sql.driver=sqlite,sql.dialect=sqlite,warehouse=file://$WORK/$1/$c-wh"
	done
}

run() { # run <contract> [flags...]
	local name=$1
	shift
	"$BIN/artio-run" run "$WORK/$name.yaml" -state "$WORK/state" -bin-dir "$BIN" "$@" >"$WORK/log" 2>&1
}

rows() { # rows <contract> <catalog>: what the table's current snapshot holds
	local meta
	meta=$(sqlite3 "$WORK/$1/$2.db" "select metadata_location from iceberg_tables where table_name = '$1'")
	jq -r '."current-snapshot-id" as $id | .snapshots[] | select(."snapshot-id" == $id) | .summary."total-records"' "${meta#file://}"
}

holds() { # holds <contract> <rows>: in both catalogs, once
	local c got
	for c in main also; do
		got=$(rows "$1" "$c")
		[ "$got" = "$2" ] || die "$1: catalog $c holds $got rows, want $2"
	done
}

newest() { # newest <contract> [n]: the nth newest run directory
	find "$WORK/state/$1/runs" -mindepth 1 -maxdepth 1 -type d | sort -r | sed -n "${2:-1}p"
}

field() { jq -r ".chain.$2 // \"\"" "$1/extract.manifest.json"; }

is() { # is <run dir> <status> [reason]
	[ "$(field "$1" status)" = "$2" ] || die "$1: chain status $(field "$1" status), want $2"
	[ "$(field "$1" break_reason)" = "${3:-}" ] || die "$1: break reason $(field "$1" break_reason), want ${3:-none}"
	[ "$(jq -r .chain.status "$1/run.json")" = "$2" ] || die "$1: run.json does not say $2"
}

follows() { # follows <run dir> <previous run dir>: linked, and the link holds
	is "$1" linked
	[ "$(field "$1" prev_run)" = "$(basename "$2")" ] || die "$1 is linked to $(field "$1" prev_run), want $(basename "$2")"
	"$BIN/artio-extract" verify -manifest "$1/extract.manifest.json" -prev-manifest "$2/extract.manifest.json" >/dev/null ||
		die "the link from $1 to $2 does not verify"
}

verify() { "$BIN/artio-extract" verify -chain "$@"; }
verifies() { verify "$@" || die "the chain does not verify"; }
refused() { # refused <words> <args...>: verify fails, and says why
	local want=$1 out
	shift
	if out=$(verify "$@"); then die "a broken chain verified"; fi
	echo "$out"
	grep -q "$want" <<<"$out" || die "verify did not say: $want"
}

secret dsn "$WORK/src.db"
sql "create table orders (id integer, note text, updated_at text);
     insert into orders values (1,'a','2026-01-01T00:00:01'), (2,'b','2026-01-01T00:00:02')"

say "two runs: the first says so, the second links to it"
contract orders
run orders -incremental || die "run 1"
one=$(newest orders)
is "$one" first
sql "insert into orders values (3,'c','2026-01-02T00:00:01')"
run orders -incremental || die "run 2"
two=$(newest orders)
follows "$two" "$one"
holds orders 3
verifies "$WORK/state/orders"
verifies "$one/extract.manifest.json" "$two/extract.manifest.json"

say "a mirror's catalog fails; the next run delivers the batch and links to it"
sql "insert into orders values (4,'d','2026-01-03T00:00:01')"
# It answers, and cannot write its next metadata file.
metadata=$(find "$WORK/orders/also-wh" -type d -name metadata)
chmod 500 "$metadata"
run orders -incremental && die "the mirror's catalog did not fail"
chmod 700 "$metadata"
owed=$(newest orders)
follows "$owed" "$two"
sql "insert into orders values (5,'e','2026-01-04T00:00:01')"
run orders -incremental || die "the retry"
retry=$(newest orders)
follows "$retry" "$owed"
holds orders 5
verifies "$WORK/state/orders"

say "a window extracted again is still the same batch, whatever ran in between"
contract again
run again || die "again, run 1"
holds again 5
run again || die "again, run 2"
follows "$(newest again)" "$(newest again 2)"
holds again 5
verifies "$WORK/state/again"

say "a business date run out of order: the chain is in run order"
run again -business-date 2026-02-02 || die "2 February"
run again -business-date 2026-02-01 || die "1 February"
follows "$(newest again)" "$(newest again 2)"
holds again 5
verifies "$WORK/state/again"

say "two runs at once both link to the run before them"
before=$(newest again)
run again &
other=$!
"$BIN/artio-run" run "$WORK/again.yaml" -state "$WORK/state" -bin-dir "$BIN" >"$WORK/log2" 2>&1 || die "one of two runs at once: $(tail -3 "$WORK/log2")"
wait "$other" || die "the other of two runs at once"
holds again 5
run again || die "the run after them"
verifies "$WORK/state/again" | tee "$WORK/out"
if [ "$(field "$(newest again 2)" prev_run)" = "$(field "$(newest again 3)" prev_run)" ]; then
	grep -q "fork: runs .* link to it" "$WORK/out" || die "a fork from $before was not reported"
fi

say "the previous manifest altered: a recorded break, no row lost or repeated"
sed -i.bak 's/"rows": [0-9]*/"rows": 999/' "$retry/extract.manifest.json"
refused "manifest edited" "$WORK/state/orders"
sql "insert into orders values (6,'f','2026-01-05T00:00:01')"
run orders -incremental || die "the run after an altered manifest"
broke=$(newest orders)
is "$broke" break previous_manifest_altered
[ "$(field "$broke" expected_prev_manifest_sha256)" = "$(jq -r '.steps[] | select(.name == "extract") | .manifest_sha256' "$retry/run.json")" ] ||
	die "the break does not record the digest the manifest had"
grep -q "manifest chain break recorded" "$WORK/log" || die "the break was not logged"
holds orders 6
refused "recorded chain break: previous_manifest_altered" "$WORK/state/orders"

say "the chain goes on after a break"
sql "insert into orders values (7,'g','2026-01-06T00:00:01')"
run orders -incremental || die "the run after a break"
after=$(newest orders)
follows "$after" "$broke"
verifies "$broke/extract.manifest.json" "$after/extract.manifest.json"

say "the previous manifest gone: a recorded break, not a first run"
mv "$after/extract.manifest.json" "$WORK/gone"
sql "insert into orders values (8,'h','2026-01-07T00:00:01')"
run orders -incremental || die "the run after a lost manifest"
is "$(newest orders)" break previous_manifest_missing
[ "$(field "$(newest orders)" prev_run)" = "$(basename "$after")" ] || die "the break does not name the run"
holds orders 8
refused "its manifest is missing" "$WORK/state/orders"

say "a state directory that does not outlive its job: not taken for a first run"
sql "insert into orders values (9,'i','2026-01-08T00:00:01')"
"$BIN/artio-run" run "$WORK/orders.yaml" -state "$WORK/fresh" -bin-dir "$BIN" -incremental >"$WORK/log" 2>&1 || die "the run with an empty state directory"
fresh=$(find "$WORK/fresh/orders/runs" -mindepth 1 -maxdepth 1 -type d)
is "$fresh" break no_local_history
holds orders 9

echo
echo "manifest chain: every scenario passed"
