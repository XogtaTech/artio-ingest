#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# Cold then warm, from empty vaults. Both arms of every source, so the mint
# path and the resolve path are each measured rather than averaged into one
# number that describes neither.
set -eu
cd "$(dirname "$0")"
. ./run.env
run() { ./bench.sh "$1" "$2" -- env "${@:3}" }
subj() { docker exec artio-keyring-pg-primary psql -U postgres -d artio_keyring -tA -c \
  "SELECT count(*) FROM subject" 2>/dev/null | tr -d ' ' }
tokens() { docker exec tok-pg psql -U postgres -d tokenization -tA -c \
  "SELECT count(*) FROM vault" 2>/dev/null | tr -d ' ' }

PG="postgres://artio:artiopw@localhost:5433/sourcedb?sslmode=disable"
# artio-extract reads the DSN from the owner-only file PARQ_DSN_FILE names and
# refuses a password on its command line; mktemp makes the file 0600.
PG_FILE=$(mktemp)
trap 'rm -f "$PG_FILE"' EXIT
print -r -- "$PG" > "$PG_FILE"
FIXED2=$(cat contracts/ebcdic-fixed-2vault.json)
RDW2=$(cat contracts/ebcdic-rdw-2vault.json)
SQL2=$(cat contracts/sql-claims-2vault.json)
Q2="SELECT claim_id, patient_id, provider_npi, card_number, ssn, phone, claim_amount, diagnosis_cd, service_dt, 'member' || patient_id || '@example.test' AS member_email FROM claim_10m"

fixed()    { run "$1" 2 ./artio-extract unload -copybook data/cust10m.cpy -data data/cust10m.dat \
              -record-format fixed -decode-workers 2 -out /tmp/o.parquet -table cust10m -tokenize "$FIXED2" }
rdw()      { run "$1" 1 ./artio-extract unload -copybook data/hard.cpy -data data/hard10m.dat \
              -record-format rdw -out /tmp/o.parquet -table hard10m -tokenize "$RDW2" }
postgres() { run "$1" 2 PARQ_DSN_FILE="$PG_FILE" ./artio-extract sql -driver postgres -query "$Q2" \
              -out /tmp/o -parallel 2 -partition-column claim_id -table claim_10m -tokenize "$SQL2" }

print -r -- "--- COLD: both vaults empty ---"
fixed    ebcdic-fixed-10M-cold
print -r -- "    after fixed:  $(subj) subjects, $(tokens) tokens"
rdw      ebcdic-rdw-10M-cold
print -r -- "    after rdw:    $(subj) subjects, $(tokens) tokens"
postgres postgres-10M-cold
print -r -- "    after pg:     $(subj) subjects, $(tokens) tokens"

print -r -- "--- WARM: same data, everything resolves ---"
fixed    ebcdic-fixed-10M-warm
rdw      ebcdic-rdw-10M-warm
postgres postgres-10M-warm
print -r -- "    final:        $(subj) subjects, $(tokens) tokens"
