#!/bin/sh
# Read a protected Iceberg table back to clear values, under a grant.
#
#   reveal.sh <namespace.table> <label> [both|card|subject|none]
#
# The extract protected the table's columns on the way in: card_number is an
# Artio Custody vault token, txt_01 is sealed under its holder's key in Artio
# Keyring. This runs artio-etl's Go engine over the table with the `reveal`
# column property (artio-etl docs/REVEAL.md): card_number is detokenised by
# Custody's gateway, txt_01 opened by Keyring, each under the grant the vault
# holds for this estate's reveal principal. `none` is the control: the same
# read and the same write, nothing revealed.
#
# The engine holds no vault credential and no key. It presents the workload
# identity token at REVEAL_TOKEN_FILE, which estate.sh reveal puts there
# (minted by Artio Orchestra's per-run issuer when the estate has Orchestra),
# and the host's estate certificate for mutual TLS.
#
# The table is read through the estate's catalog: on the target host, the
# catalog itself; on any other host, the copy estate.sh reveal puts at
# REVEAL_CATALOG_DB. The clear values are delivered as one Parquet file,
# $XOGTA_WORK_DIR/reveal/<label>/out/out.parquet, through a file connection
# whose base is that absolute local directory (artio-etl docs/DELIVER.md):
# artio-etl permits clear values only to a destination on premises, and a
# directory on the run host is one, where a landed table under --warehouse is
# not. The file is removed after it is counted (REVEAL_KEEP_OUTPUT=yes keeps
# it): this host is inside the reveal boundary, the bench is not a delivery.
#
#   reveal.sh --pipeline-only <dir> <namespace.table> <label> [mode]
#
# writes the three files the engine is given (reveal.pipeline.json,
# connections.json, catalogs.json) into <dir> and stops, reading no estate
# configuration: CI runs `artio-etl validate` over them (ci.yml, estate
# reveal pipeline), so a pipeline the pinned engine would refuse fails there
# rather than on an installed estate.
#
# The read is a bounded sample: the first REVEAL_ROWS rows of the table
# (default 1,000, the block's `limit`). A clear reveal stays small and bulk
# leaves sealed: each vault reveals at most bulk_above values of a grant in the
# clear per window, across runs (default 10,000 per 24 h), and refuses the rest
# `bulk`, so a whole bench table read back in the clear is refused by design.
# 1,000 leaves room for several reveals in one window (the smoke run's, then a
# card or subject run). An estate whose own grants raise bulk_above
# (REVEAL_POLICY_CUSTODY, REVEAL_POLICY_KEYRING) can raise REVEAL_ROWS with it.
#
# Tuning, passed through to the engine: ARTIO_REVEAL_BATCH (values per
# request), ARTIO_REVEAL_CONCURRENCY (requests in flight), ARTIO_REVEAL_TIMEOUT.
#
# Prints one JSON line: rows, seconds, rows/s, values/s, the engine's CPU and
# memory, its run id and its reveal counts per column, which estate.sh matches
# to the vaults' audit lines.
set -eu
# Clear values are written here: everything this creates (the work directory,
# the pipeline files, the engine's output and result) is the owner's alone,
# directories 0700 and files 0600, whatever umask the caller had.
umask 077

pipeline_only=""
if [ "${1:-}" = --pipeline-only ]; then
	pipeline_only=${2:?usage: reveal.sh --pipeline-only <dir> <namespace.table> <label> [both|card|subject|none]}
	shift 2
fi
table=${1:?usage: reveal.sh <namespace.table> <label> [both|card|subject|none]}
label=${2:?usage: reveal.sh <namespace.table> <label> [both|card|subject|none]}
mode=${3:-both}
case $mode in both | card | subject | none ) ;; * ) echo "error: mode is both, card, subject or none" >&2; exit 2 ;; esac
case $label in *[!A-Za-z0-9_.-]* | "" ) echo "error: label '$label' is not [A-Za-z0-9_.-]" >&2; exit 2 ;; esac
rows=${REVEAL_ROWS:-1000}
case $rows in *[!0-9]* | "" | 0* ) echo "error: REVEAL_ROWS '$rows' is not a positive whole number" >&2; exit 2 ;; esac

# write_pipeline <dir> <catalog db> <s3 endpoint> <bucket> <secret dir>
#
# The clear values go to a file connection whose base is <dir>/out, an
# absolute directory on this host; the table is reached through the catalog.
write_pipeline() {
	wdir=$1 wdb=$2 wendpoint=$3 wbucket=$4 wrun=$5
	# Read when called: target.env or source.env may set either.
	PURPOSE=${REVEAL_PURPOSE:-reconciliation}
	SUBJECT_TYPE=${XOGTA_SUBJECT_TYPE:-holder}
	# The clear output's directory is 0700 even where it already existed.
	mkdir -p "$wdir/out"
	chmod 0700 "$wdir/out"
	cat >"$wdir/connections.json" <<EOF
{"connections": {"out": {"driver": "file", "basePath": "$wdir/out"}}}
EOF
	# A SQL catalog keeps each table under the name of the catalog that
	# created it, and artio-load commits as "artio-load": the entry carries
	# that name.
	cat >"$wdir/catalogs.json" <<EOF
{"artio-load": {
  "kind": "sql",
  "warehouse": "s3://$wbucket/warehouse",
  "properties": {
    "uri": "file:$wdb", "sql.driver": "sqlite", "sql.dialect": "sqlite",
    "s3.endpoint": "$wendpoint", "s3.path-style-access": "true", "s3.region": "us-east-1"
  },
  "propertiesRef": {
    "s3.access-key-id": "file:$wrun/s3-access-key",
    "s3.secret-access-key": "file:$wrun/s3-secret-key"
  }
}}
EOF
	# The columns every source kind writes (roles/source/run.sh, "tokspec"); a
	# wide EBCDIC table has more, which are not read. ssn is FF1 and phone a
	# pseudonym: fpe is not reversed yet and a pseudonym never is (ADR 0004,
	# section 4), so they are read as they are.
	card=""
	subject=""
	case $mode in both | card ) card=', "reveal": {"protection": "vault-token", "purpose": "'"$PURPOSE"'", "class": "pci"}' ;; esac
	case $mode in both | subject ) subject=', "reveal": {"protection": "encrypt", "purpose": "'"$PURPOSE"'", "class": "pii", "subjectColumn": "cust_id", "subjectType": "'"$SUBJECT_TYPE"'"}' ;; esac
	cat >"$wdir/reveal.pipeline.json" <<EOF
{
  "version": "1.13",
  "pipeline": {
    "name": "reveal_$(printf '%s' "$label" | tr -c 'A-Za-z0-9_\n' _)",
    "blocks": [{
      "name": "protected",
      "source": {"kind": "iceberg", "catalog": "artio-load", "table": "$table"},
      "limit": $rows,
      "columns": [
        {"name": "cust_id", "type": "bigint", "keep": true},
        {"name": "card_number", "type": "string", "keep": true$card},
        {"name": "ssn", "type": "string", "keep": true},
        {"name": "phone", "type": "string", "keep": true},
        {"name": "txt_01", "type": "string", "keep": true$subject},
        {"name": "txt_02", "type": "string", "keep": true}
      ]
    }],
    "targets": [{"block": "protected",
                 "deliver": {"connection": "out", "kind": "file", "path": "out.parquet", "format": "parquet", "mode": "replace"}}]
  }
}
EOF
}

if [ -n "$pipeline_only" ]; then
	case $pipeline_only in /*) ;; *) pipeline_only=$(pwd)/$pipeline_only ;; esac
	write_pipeline "$pipeline_only" /srv/xogta/reveal/catalog.db https://s3.invalid:9000 landing /run/xogta/reveal/"$label"
	exit 0
fi

# shellcheck disable=SC1091 # /etc/xogta/estate.conf exists only on an installed host (install.sh writes it)
set -a; . /etc/xogta/estate.conf; set +a
envfile=""
for f in /etc/xogta/target.env /etc/xogta/source.env; do
	[ -r "$f" ] && { envfile=$f; break; }
done
[ -n "$envfile" ] || { echo "error: neither target.env nor source.env: run this on a target or source host" >&2; exit 1; }
set -a
# shellcheck disable=SC1090 # target.env or source.env, chosen at run time
. "$envfile"
set +a
BIN=${XOGTA_BIN_DIR:-/usr/local/bin}
WORK=${XOGTA_WORK_DIR:-/srv/xogta}/reveal/$label
TLS=/etc/xogta/tls
TOKEN=${REVEAL_TOKEN_FILE:-/run/xogta/reveal/token}

# The catalog: the target's own, or the copy beside this host's run.
case $envfile in
	*/target.env ) db=${XOGTA_CATALOG_URI#file:} ;;
	* ) db=${REVEAL_CATALOG_DB:-/srv/xogta/reveal/catalog.db} ;;
esac
[ -r "$db" ] || { echo "error: no catalog at $db (estate.sh reveal copies the target's to a source host)" >&2; exit 1; }
props=${ARTIO_S3_PROPS_FILE:?$envfile names no ARTIO_S3_PROPS_FILE: this host has no object store to read}
[ "$mode" = none ] || [ -s "$TOKEN" ] || { echo "error: no workload identity token at $TOKEN (estate.sh reveal mints one)" >&2; exit 1; }

rm -rf "$WORK"
install -d -m 0700 "$WORK"
run=/run/xogta/reveal/$label
rm -rf "$run"
install -d -m 0700 "$run"
trap 'rm -rf "$run"; [ "${REVEAL_KEEP_OUTPUT:-no}" = yes ] || rm -rf "$WORK/out"' EXIT

# The object store's keys go to the engine by reference: the catalogs file
# says where they are, never what they are.
prop() { tr ',' '\n' <"$props" | sed -n "s/^$1=//p" | head -1; }
(umask 077; prop s3.access-key-id >"$run/s3-access-key"; prop s3.secret-access-key >"$run/s3-secret-key")
endpoint=$(prop s3.endpoint)
bucket=${XOGTA_S3_BUCKET:-landing}
write_pipeline "$WORK" "$db" "$endpoint" "$bucket" "$run"

export ARTIO_VAULT_URI="https://$CUSTODY_BIND_IP:${GATEWAY_PORT:-8443}"
export ARTIO_KEYRING_URI="https://$KEYRING_BIND_IP:${KEYRING_PORT:-18090}"
export ARTIO_REVEAL_TOKEN_FILE=$TOKEN ARTIO_REVEAL_CA_FILE=$TLS/ca.pem
export ARTIO_REVEAL_CLIENT_CERT=$TLS/host.crt ARTIO_REVEAL_CLIENT_KEY=$TLS/host.key
export AWS_CA_BUNDLE=$TLS/ca.pem SSL_CERT_FILE=$TLS/ca.pem

start=$(date +%s.%N)
rc=0
# The engine's own CPU and peak memory, from the kernel's accounting of the
# child (no /usr/bin/time on a minimal image).
python3 -c '
import resource, subprocess, sys
rc = subprocess.call(sys.argv[2:], stdout=open(sys.argv[1] + "/result.json", "w"), stderr=open(sys.argv[1] + "/stderr", "w"))
u = resource.getrusage(resource.RUSAGE_CHILDREN)
open(sys.argv[1] + "/time", "w").write("0 %.2f %.2f %d\n" % (u.ru_utime, u.ru_stime, u.ru_maxrss))
sys.exit(rc)' "$WORK" \
	"$BIN/artio-etl" run --file "$WORK/reveal.pipeline.json" --catalogs-file "$WORK/catalogs.json" --connections-file "$WORK/connections.json" \
	--manifest-dir "$WORK" || rc=$?
end=$(date +%s.%N)
python3 - "$WORK" "$label" "$mode" "$table" "$start" "$end" "$rc" <<'PY'
import json, os, sys
work, label, mode, table, start, end, rc = sys.argv[1:]
try:
    res = json.load(open(os.path.join(work, "result.json")))
except ValueError:
    res = {}
wall, user, sys_, rss = (open(os.path.join(work, "time")).read().split() + ["0"] * 4)[:4]
rows = max(list((res.get("rowsRead") or {}).values()) + [0])
reveal = res.get("reveal") or []
values = sum(c.get("cells", 0) for c in reveal)
secs = float(end) - float(start)
out = {
    "label": label, "mode": mode, "table": table, "status": res.get("status", "failed"),
    "run_id": res.get("runId", ""), "rows": rows, "seconds": round(secs, 3),
    "rows_per_s": round(rows / secs) if secs else 0, "values_per_s": round(values / secs) if secs else 0,
    "cpu_user_s": float(user), "cpu_sys_s": float(sys_), "max_rss_mb": round(int(rss) / 1024),
    "batch": int(os.environ.get("ARTIO_REVEAL_BATCH") or 4096),
    "concurrency": int(os.environ.get("ARTIO_REVEAL_CONCURRENCY") or 8),
    "reveal": reveal, "started": float(start),
}
if res.get("error"):
    out["error"] = res["error"]
print(json.dumps(out))
PY
if [ "$rc" -ne 0 ]; then
	tail -5 "$WORK/stderr" >&2
	exit "$rc"
fi
