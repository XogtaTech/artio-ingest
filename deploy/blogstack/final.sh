#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# Final run: every fix in place — batched SQL, no foreign keys, in-memory
# resolve index, and a client that uses its concurrency on a serial reader.
set -eu
cd "$(dirname "$0")"
. ./run.env
run() { ./bench.sh "$1" "$2" -- env "${@:3}" }
PG="postgres://artio:artiopw@localhost:5433/sourcedb?sslmode=disable"
# artio-extract reads the DSN from the owner-only file PARQ_DSN_FILE names and
# refuses a password on its command line; mktemp makes the file 0600.
PG_FILE=$(mktemp)
trap 'rm -f "$PG_FILE"' EXIT
print -r -- "$PG" > "$PG_FILE"
FIXED=$(cat contracts/ebcdic-fixed.json)
FIXED2=$(cat contracts/ebcdic-fixed-2vault.json)
RDW2=$(cat contracts/ebcdic-rdw-2vault.json)
SQLC=$(cat contracts/sql-claims.json)
SQL2=$(cat contracts/sql-claims-2vault.json)
Q2="SELECT claim_id, patient_id, provider_npi, card_number, ssn, phone, claim_amount, diagnosis_cd, service_dt, 'member' || patient_id || '@example.test' AS member_email FROM claim_10m"

# One vault — the baseline the second vault is measured against.
run ebcdic-fixed-10M-1vault 2 ./artio-extract unload \
  -copybook data/cust10m.cpy -data data/cust10m.dat -record-format fixed \
  -decode-workers 2 -out f1.parquet -table cust10m -tokenize "$FIXED"
run postgres-10M-1vault 2 PARQ_DSN_FILE="$PG_FILE" ./artio-extract sql -driver postgres \
  -from-table claim_10m -out p1 -parallel 2 -partition-column claim_id \
  -table claim_10m -tokenize "$SQLC"

# Two vaults, warm — the steady state, every reload after the first.
run ebcdic-fixed-10M-2vault 2 ./artio-extract unload \
  -copybook data/cust10m.cpy -data data/cust10m.dat -record-format fixed \
  -decode-workers 2 -out f2.parquet -table cust10m -tokenize "$FIXED2"
run ebcdic-rdw-odo-10M-2vault 1 ./artio-extract unload \
  -copybook data/hard.cpy -data data/hard10m.dat -record-format rdw \
  -out r2.parquet -table hard10m -tokenize "$RDW2"
run postgres-10M-2vault 2 PARQ_DSN_FILE="$PG_FILE" ./artio-extract sql -driver postgres \
  -query "$Q2" -out p2 -parallel 2 -partition-column claim_id \
  -table claim_10m -tokenize "$SQL2"
