#!/usr/bin/env bash
# The writes the CDP readers are asked to read, made with the released CLI
# commands only: artio-extract lands Parquet, artio-load commits it to Iceberg
# tables registered in a Hive Metastore.
#
# Runs inside the reader container (run.sh copies it there), so the warehouse
# path in every metadata file is the path every engine sees.
#
#   write.sh <metastore thrift URI> <warehouse URI>
#
# CDP_CATALOG_PROPS adds catalog properties (k=v,k=v): tests/kerberos-cdp
# passes the Hadoop configuration directory and the Kerberos login there.
set -euo pipefail

HMS=$1
WH=$2
BIN=/work/bin
FIX=/work/fixtures
OUT=/work/out
mkdir -p "$OUT"
cd "$OUT"

load() { # load <mode> <table> <manifest> [args...]
	local mode=$1 table=$2 manifest=$3
	shift 3
	"$BIN/artio-load" "$mode" -input-manifest "$manifest" \
		-catalog-provider hive -catalog-uri "$HMS" \
		-catalog-props "warehouse=$WH${CDP_CATALOG_PROPS:+,$CDP_CATALOG_PROPS}" \
		-table "$table" "$@"
}

# Every batch's file has its own name here, as artio-run's run directories
# give it; section 4 is the case where they do not.
extract_sql() { # extract_sql <table> <out dir> <added columns>
	"$BIN/artio-extract" sql -driver sqlite -dsn "$FIX/src.db" \
		-from-table "$1" -table "$1" -out "$2/$2.parquet" -add "$3"
}

added() { echo "load_date:date=$1,loaded_at:timestamp=$1T06:30:00Z"; }

# 1. accounts: an append that creates the table, then a copy-on-write upsert
#    that renames id 2 and adds id 6.
extract_sql accounts acc1 "$(added 2026-12-18)"
load append cdp.accounts acc1/acc1.parquet.manifest.json -object-prefix @table -create-if-absent
extract_sql accounts_change acc2 "$(added 2026-12-19)"
load upsert cdp.accounts acc2/acc2.parquet.manifest.json -object-prefix @table -key id

# 2. daily: a table partitioned by day (identity on a date column), loaded
#    with snapshot semantics. The same day loaded twice is one day's rows.
extract_sql accounts d1 "$(added 2026-12-18)"
load snapshot cdp.daily d1/d1.parquet.manifest.json -object-prefix @table -create-if-absent \
	-partition-column load_date -partition-value 2026-12-18
extract_sql accounts d1b "$(added 2026-12-18)"
load snapshot cdp.daily d1b/d1b.parquet.manifest.json -object-prefix @table \
	-partition-column load_date -partition-value 2026-12-18
extract_sql accounts d2 "$(added 2026-12-19)"
load snapshot cdp.daily d2/d2.parquet.manifest.json -object-prefix @table \
	-partition-column load_date -partition-value 2026-12-19

# 3. mainframe: a COBOL copybook unload, with packed and zoned decimals and
#    binary integers.
"$BIN/artio-extract" unload -copybook "$FIX/types.cpy" -data "$FIX/types.dat" \
	-table mf_types -out mf1/mf1.parquet
load append cdp.mf_types mf1/mf1.parquet.manifest.json -object-prefix @table -create-if-absent

# 4. mf_groups: a copybook with groups, one inside another. Each leaf lands
#    as a column named by its path (cust_addr_post_zip), and the manifest
#    names the same columns. Two batches, both unloaded to a file called
#    cust.parquet: artio-load must land the second beside the first, not take
#    the first for it.
"$BIN/artio-extract" unload -copybook "$FIX/groups.cpy" -data "$FIX/groups-1.dat" \
	-table mf_groups -out g1/cust.parquet
load append cdp.mf_groups g1/cust.parquet.manifest.json -object-prefix @table -create-if-absent
"$BIN/artio-extract" unload -copybook "$FIX/groups.cpy" -data "$FIX/groups-2.dat" \
	-table mf_groups -out g2/cust.parquet
load append cdp.mf_groups g2/cust.parquet.manifest.json -object-prefix @table

# 5. ints: TINYINT (INT32 annotated INT(8)), the unsigned types widened to
#    the next signed width (INT32, INT64) and UNSIGNED BIGINT as DECIMAL(20,0).
"$BIN/artio-extract" sql -driver sqlite -dsn "$FIX/src.db" -from-table ints -table ints -out i1/i1.parquet
load append cdp.ints i1/i1.parquet.manifest.json -object-prefix @table -create-if-absent

echo "write.sh: all loads committed"
