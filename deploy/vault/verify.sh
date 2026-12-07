#!/bin/sh
# Prove the vault: path end to end against ./up.sh's Vault:
#   1. the resolver, over AppRole, returns version 2 as current and 1 as
#      previous, and is refused outside its policy;
#   2. a contract whose dsn_ref is vault:secret/artio/claims-db#dsn runs, with
#      artio-extract falling back to the previous password when the current
#      one is refused, and no credential written under the run;
#   3. the same contract with a value in dsn_ref is refused by validate;
#   4. when the artio-etl repository sits beside this one, its engine resolves a
#      urlRef: vault:... connection the same way, falls back the same way, and
#      lands the rows.
# Needs a Postgres reachable as in up.sh with role app/pw-v1 and
# claims.patient (seed.sql), and Go on the path.
set -eu
cd "$(dirname "$0")"
set -a; . ./.state/approle.env; set +a
ROOT=$(cd ../.. && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/res"
(cd "$ROOT/artio-run" && go build -o "$W/bin/artio-run" ./cmd/artio-run)
(cd "$ROOT/artio-extract" && go build -o "$W/bin/artio-extract" ./cmd/artio-extract)
cp stub-load.sh "$W/bin/artio-load"; chmod 700 "$W/bin/artio-load"

echo "== 1. resolver over AppRole"
printf 'module res\n\ngo 1.23\n\nrequire github.com/xogtatech/artio-ingest/artio-secrets v0.0.0\n\nreplace github.com/xogtatech/artio-ingest/artio-secrets => %s/artio-secrets\n' "$ROOT" > "$W/res/go.mod"
cp resolve.go.txt "$W/res/main.go"
(cd "$W/res" && go run .)

echo "== 2. a contract with dsn_ref: vault:... runs while the database still has the previous password"
cp claims.yaml "$W/claims.yaml"
"$W/bin/artio-run" validate "$W/claims.yaml" | head -1
LOG_FORMAT=json "$W/bin/artio-run" run "$W/claims.yaml" -bin-dir "$W/bin" -state "$W/state" > "$W/out" 2> "$W/err"
grep -q "retrying with the previous version" "$W/err" && echo "extract fell back to the previous credential"
grep "rows ->" "$W/out" | sed 's#-> .*#-> parquet#'
if grep -rq "pw-v1\|pw-v2" "$W/state"; then echo "A CREDENTIAL WAS WRITTEN UNDER THE RUN"; exit 1; fi
echo "no credential under the run directory"

echo "== 3. a value in dsn_ref is refused"
sed 's#dsn_ref: vault:secret/artio/claims-db\#dsn#dsn_ref: postgres://app:pw-v1@127.0.0.1:5455/keyring#' claims.yaml > "$W/leaky.yaml"
if "$W/bin/artio-run" validate "$W/leaky.yaml" >/dev/null 2>&1; then echo "validate accepted a literal DSN"; exit 1; fi
echo "validate refused it"

ETL="$ROOT/../artio-etl"
if [ -d "$ETL" ]; then
  echo "== 4. artio-etl: a connections file with urlRef: vault:... across the same rotation"
  (cd "$ETL" && go build -o "$W/bin/artio-etl" ./cmd/artio-etl)
  mkdir -p "$W/etl"; cp etl/connections.json etl/claims.pipeline.json "$W/etl/"
  (cd "$W/etl" && "$W/bin/artio-etl" run -file claims.pipeline.json -connections-file connections.json \
     -warehouse "$W/etl/wh" -format csv -manifest-dir "$W/etl/manifests" > "$W/etl/out.json" 2> "$W/etl/err")
  grep -q "retrying with the previous version" "$W/etl/err" && echo "engine fell back to the previous credential"
  rows=$(find "$W/etl/wh" -type f -name '*.csv' -exec cat {} + | grep -c '^[0-9]')
  echo "rows landed: $rows"
  if grep -rq "pw-v1\|pw-v2" "$W/etl/wh" "$W/etl/manifests"; then echo "A CREDENTIAL WAS WRITTEN BY THE ENGINE"; exit 1; fi
  echo "no credential under the warehouse or manifests"
else
  echo "== 4. artio-etl not found beside this repository; skipped"
fi
echo "ok"
