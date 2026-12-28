#!/bin/sh
# Commit a source's delivered Parquet to an Iceberg table, and read it back.
#
#   load.sh <artio-extract manifest> <namespace.table>
#
# The extract on a source host lands its Parquet in this host's object store
# and writes a manifest; this is the step after it. artio-load appends the
# files the manifest names to the table (creating it the first time) through
# the estate's catalog, then the table is read back from the catalog: its
# current snapshot, as Iceberg records it, must hold the rows the manifest
# says were delivered. A table that does not is a failed load, whatever the
# loader printed.
#
# The ingest manifest goes beside the input one, as <manifest>.ingest.json.
set -eu

manifest=${1:?usage: load.sh <manifest.json> <namespace.table>}
table=${2:?usage: load.sh <manifest.json> <namespace.table>}
[ -r "$manifest" ] || { echo "error: no manifest at $manifest" >&2; exit 1; }

# shellcheck disable=SC1091 # estate.conf and target.env exist only on an installed target host (install.sh and setup.sh write them)
set -a; . /etc/xogta/estate.conf; . /etc/xogta/target.env; set +a
BIN=${XOGTA_BIN_DIR:-/usr/local/bin}
MASTER_PORT=${S3_MASTER_PORT:-9333}

# Where the files are: the directory of the manifest's output path.
out=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["output"]["path"])' "$manifest")
want=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["output"]["rows"])' "$manifest")
case $out in s3://* ) ;; * ) echo "error: $manifest delivered to $out, not to the object store" >&2; exit 1 ;; esac
prefix=${out%/*}/

"$BIN/artio-load" append -catalog-provider "${XOGTA_CATALOG_PROVIDER:-sql}" \
	-catalog-uri "$XOGTA_CATALOG_URI" -table "$table" \
	-input-manifest "$manifest" -object-prefix "$prefix" -create-if-absent \
	-ingest-manifest "$manifest.ingest.json"

# Read back: the table's current metadata, from the catalog, and the
# snapshot's own record count.
db=${XOGTA_CATALOG_URI#file:}
loc=$(python3 - "$db" "$table" <<'PY'
import sqlite3, sys
ns, t = sys.argv[2].rsplit(".", 1)
r = sqlite3.connect(sys.argv[1]).execute(
    "SELECT metadata_location FROM iceberg_tables WHERE table_namespace=? AND table_name=?",
    (ns, t)).fetchone()
print(r[0] if r else "")
PY
)
[ -n "$loc" ] || { echo "error: the catalog has no $table" >&2; exit 1; }
meta=$(mktemp)
trap 'rm -f "$meta"' EXIT
printf 'fs.cat /buckets/%s\n' "${loc#s3://}" |
	timeout -k 5 60 weed shell -master "127.0.0.1:$MASTER_PORT" >"$meta" 2>/dev/null || true
python3 - "$meta" "$table" "$want" <<'PY'
import json, sys
raw = open(sys.argv[1]).read()
try:
    m = json.loads(raw[raw.index("{"):raw.rindex("}") + 1])
except ValueError:
    sys.exit("error: could not read the table's metadata back from the object store")
cur = m.get("current-snapshot-id")
snap = next((s for s in m.get("snapshots", []) if s["snapshot-id"] == cur), None)
if snap is None:
    sys.exit("error: %s has no current snapshot" % sys.argv[2])
s = snap["summary"]
print("read back %s: snapshot %s, %s records in %s data files (this batch: %s added, manifest says %s)" % (
    sys.argv[2], cur, s.get("total-records"), s.get("total-data-files"),
    s.get("added-records"), sys.argv[3]))
if s.get("added-records") != sys.argv[3]:
    sys.exit("error: the snapshot added %s records; the manifest delivered %s" % (s.get("added-records"), sys.argv[3]))
PY
