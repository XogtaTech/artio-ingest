#!/bin/sh
# Disaster recovery, with Artio DR, for both kinds of lake a bank keeps.
#
#   ./dr/dr.sh iceberg     bank-lake replicated to the second catalog, and proven
#   ./dr/dr.sh hadoop      a Kerberized Hadoop and Hive Metastore, reached and
#                          replicated from by artio-drd (thriftsasl underneath)
#   ./dr/dr.sh all         both
#
# iceberg: artio-drd reads every bank-lake table's snapshot log, copies the
# new snapshots' files into the second bucket, rewrites their metadata for it
# and commits them to the second catalog (the estate's local stand-in for a
# second cloud). It runs once, then again: the second pass must find nothing
# to copy. Then every table is compared on both sides: the snapshot, the row
# count, the schema. Run it after a day (day.sh), with the lake up.
#
# hadoop: artio-dr's secure-cluster acceptance. One container holds a KDC, a
# Kerberized HDFS (RPC and block transfer under SASL) and a Hive Metastore;
# artio-drd's HDFS client and metastore client authenticate with Kerberos, and
# thriftsasl takes the metastore by Hadoop delegation token, the credential a
# YARN container holds. It needs only Docker, and nothing of the estate.
#
# Needs ./setup.sh (it builds artio-drd from artio-dr beside artio-ingest).
set -eu
D=$(cd "$(dirname "$0")/.." && pwd); cd "$D"
ESTATE=$(cd "$D/../../.." && pwd)
BIN=${ARTIO_BIN:-$HOME/.artio/bin}
log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }
[ $# -gt 0 ] || { sed -n 2,6p "$0" >&2; exit 2; }
[ "$1" = all ] && set -- iceberg hadoop

iceberg() {
  [ -x "$BIN/artio-drd" ] || { echo "dr.sh: $BIN/artio-drd is missing; run ./setup.sh" >&2; return 2; }
  . "$D/ports.sh"
  curl -sf http://127.0.0.1:$ARTIO_CATALOG_PORT/v1/config >/dev/null && curl -sf http://127.0.0.1:$ARTIO_CATALOG_B_PORT/v1/config >/dev/null ||
    { echo "dr.sh: the lake is not up; run ./estate.sh 1 and a day first" >&2; return 2; }
  ST="$D/.state/dr"; mkdir -p "$ST"
  # Every namespace bank-lake has now: what a day and the EHR and bank sets
  # created, found rather than listed, so a new one is replicated too.
  ns=$(curl -sf http://127.0.0.1:$ARTIO_CATALOG_PORT/v1/namespaces | python3 -c 'import json,sys; print("\n".join(".".join(n) for n in json.load(sys.stdin)["namespaces"]))')
  [ -n "$ns" ] || { echo "dr.sh: bank-lake has no namespaces; run a day first" >&2; return 2; }
  # The keys are the lake's own (catalogs/local.json): a local stand-in, not a secret.
  {
    echo "source:"
    echo "  catalog: {kind: rest, auth: none, uri: 'http://127.0.0.1:$ARTIO_CATALOG_PORT', warehouse: 's3://warehouse/'}"
    echo "  store: {kind: s3, bucket: warehouse, region: us-east-1, endpoint: 'http://127.0.0.1:$ARTIO_LAKE_PORT', accessKeyId: minioadmin, secretAccessKey: minioadmin, pathStyle: true}"
    echo "  namespaces:"
    for n in $ns; do echo "    - '$n'"; done
    echo "target:"
    echo "  catalog: {kind: rest, auth: none, uri: 'http://127.0.0.1:$ARTIO_CATALOG_B_PORT', warehouse: 's3://warehouse-b/', location: 's3://warehouse-b', tableLayout: '{ns}/{table}'}"
    echo "  store: {kind: s3, bucket: warehouse-b, region: us-east-1, endpoint: 'http://127.0.0.1:$ARTIO_LAKE_PORT', accessKeyId: minioadmin, secretAccessKey: minioadmin, pathStyle: true}"
    echo "stateFile: '$ST/iceberg-state.json'"
  } > "$ST/iceberg.yaml"
  log "replicating bank-lake ($(echo $ns | wc -w | tr -d ' ') namespaces) to the second catalog"
  "$BIN/artio-drd" iceberg "$ST/iceberg.yaml" --once > "$ST/iceberg-1.log" 2>&1 ||
    { tail -20 "$ST/iceberg-1.log" >&2; echo "dr.sh: the replication failed (above; $ST/iceberg-1.log)" >&2; return 1; }
  log "again: nothing new should cross"
  "$BIN/artio-drd" iceberg "$ST/iceberg.yaml" --once > "$ST/iceberg-2.log" 2>&1 ||
    { tail -20 "$ST/iceberg-2.log" >&2; echo "dr.sh: the second pass failed (above; $ST/iceberg-2.log)" >&2; return 1; }
  again=$(grep -c "snapshot(s) applied" "$ST/iceberg-2.log" || true)
  [ "$again" = 0 ] || { grep "snapshot(s) applied" "$ST/iceberg-2.log" >&2; echo "dr.sh: the second pass copied $again tables again: the state file did not hold" >&2; return 1; }
  python3 "$D/dr/verify_iceberg.py" http://127.0.0.1:$ARTIO_CATALOG_PORT http://127.0.0.1:$ARTIO_CATALOG_B_PORT $ns
}

hadoop() {
  h="$ESTATE/artio-dr/artio-drd/integration/secure-hadoop/run.sh"
  [ -f "$h" ] || { echo "dr.sh: artio-dr is not beside artio-ingest in $ESTATE; clone it there" >&2; return 2; }
  # The image builds artio-drd from its vendored modules, so the thriftsasl in
  # it is artio-dr's copy: it must be the checkout beside it, or this stage
  # would prove an older thriftsasl than the one in the estate.
  v="$ESTATE/artio-dr/artio-drd/vendor/github.com/xogtatech/thriftsasl"
  [ -d "$ESTATE/thriftsasl" ] || { echo "dr.sh: thriftsasl is not beside artio-ingest in $ESTATE; clone it there" >&2; return 2; }
  for f in $(cd "$v" && find . -name '*.go'); do
    cmp -s "$v/$f" "$ESTATE/thriftsasl/$f" ||
      { echo "dr.sh: artio-dr's vendored thriftsasl ($f) is not the checkout's; in artio-dr/artio-drd run go mod vendor" >&2; return 1; }
  done
  mkdir -p "$D/.state/dr"
  log "Kerberized Hadoop and Hive Metastore: artio-drd and thriftsasl against them (the first build takes several minutes)"
  # The harness's verdict is its last word, SECURE_HADOOP_ACCEPTANCE=PASS; an
  # exit status alone would pass a run that stopped before the checks.
  if bash "$h" > "$D/.state/dr/hadoop.log" 2>&1 && grep -aqx "SECURE_HADOOP_ACCEPTANCE=PASS" "$D/.state/dr/hadoop.log"; then
    grep -a '^\[go\]' "$D/.state/dr/hadoop.log" | grep -av '^\[go\] {' | sed 's/^\[go\]/ /'
    log "hadoop: passed"
  else
    tail -30 "$D/.state/dr/hadoop.log" >&2
    echo "dr.sh: the secure-cluster acceptance failed (above; .state/dr/hadoop.log)" >&2; return 1
  fi
}

status=0
for s in "$@"; do
  case $s in
    iceberg|hadoop) "$s" || status=1 ;;
    *) echo "dr.sh: $s is not iceberg, hadoop or all" >&2; exit 2 ;;
  esac
done
exit $status
