#!/bin/sh
# Seed this source system and run jobs against the estate, recording enough
# that the run can be explained after the boxes are gone.
#
#   run.sh seed <rows> [cards] [customers]    fill this host's upstream
#   run.sh premint <rows> [cards] [customers] mint every key the run will need
#   run.sh job <label> <rows> [extra flags]   extract, protect and deliver
#   run.sh verify <label>                     what the manifest and the vaults say
#
# Everything lands under $XOGTA_WORK_DIR/results/<label>/: the manifest, the
# timings, the resource usage, the stdout of every stage, and a summary line
# that is the same shape whichever source this host reads from. estate.sh
# harvest copies that directory home.
#
# The four source kinds differ only in how rows arrive:
#
#   ebcdic    a fixed-length file, generated here in parallel
#   postgres  a table on this host, filled with generate_series
#   kafka     a topic on this host, filled with JSON messages
#   db2       a table in this host's Db2, filled by LOAD from a generated file
#
# What happens after that — the contract, the five protections, both vaults,
# the manifest, the destination — is identical, which is the point of running
# all of them against one estate.
#
# XOGTA_RUN_KIND=ebcdic runs the file source on a host installed as another
# kind: every source archive carries the generator and its copybook, so a db2
# or postgres host is an EBCDIC source as well without reinstalling.
set -eu

run_kind=${XOGTA_RUN_KIND:-}
# shellcheck disable=SC1091 # /etc/xogta/source.env exists only on an installed source host (setup.sh writes it)
set -a; . /etc/xogta/source.env; set +a
# The production environment the source archive ships (etc/artio-production.env,
# from release/etc): the strict connector sandbox and the trusted signing keys.
# Loaded after source.env, so nothing there can relax it.
prodenv=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)/etc/artio-production.env
[ -r "$prodenv" ] || { printf 'error: no %s: the source archive ships it (package-estate.sh)\n' "$prodenv" >&2; exit 1; }
set -a
# shellcheck disable=SC1090 # in the installed archive beside role/, so its path is known only at run time
. "$prodenv"
set +a
: "${XOGTA_WORK_DIR:?source.env must set XOGTA_WORK_DIR}"
KIND=${XOGTA_SOURCE_KIND:-ebcdic}
case ${run_kind:-$KIND} in
	"$KIND" | ebcdic ) KIND=${run_kind:-$KIND} ;;
	* ) printf 'error: XOGTA_RUN_KIND=%s: this host is installed as %s, and only ebcdic runs anywhere\n' "$run_kind" "$KIND" >&2; exit 1 ;;
esac
WORK=$XOGTA_WORK_DIR
RESULTS=$WORK/results
BIN=${XOGTA_BIN_DIR:-/usr/local/bin}
WORKERS=${XOGTA_DECODE_WORKERS:-8}
TABLE=${XOGTA_TABLE:-bench.wide}
SUBJECT_TYPE=${XOGTA_SUBJECT_TYPE:-holder}
mkdir -p "$RESULTS"

say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }
now()  { date -u +%Y-%m-%dT%H:%M:%SZ; }

# The contract every source applies, whatever it reads. Five protections: a
# vault token for the card, FF1 for the ssn, a pseudonym for the phone, a mask
# for one text column and a per-subject key for another.
tokspec() {
	cat <<EOF
[{"name":"card_number","class":"pci","mode":"vault-token"},
 {"name":"ssn","class":"pii","mode":"fpe","tweak_scope":"column"},
 {"name":"phone","class":"pii","mode":"pseudonymize","tweak_scope":"dataset"},
 {"name":"txt_02","class":"pii","mode":"mask","mask_keep_last":2},
 {"name":"txt_01","class":"pii","mode":"encrypt","subject_column":"cust_id","subject_type":"$SUBJECT_TYPE","determinism":"subject","on_unavailable":"fail"}]
EOF
}

# Where output goes: the estate's object store when there is one, this host's
# disk when there is not.
destination() {
	label=$1
	if [ -n "${XOGTA_S3_BUCKET:-}" ]; then
		printf 's3://%s/%s/%s/part.parquet' "$XOGTA_S3_BUCKET" "$(hostname -s)" "$label"
	else
		printf '%s/%s/part.parquet' "$WORK" "$label"
	fi
}

# ------------------------------------------------------------------- seeding

seed_ebcdic() {
	rows=$1 cards=$2 customers=$3
	# One generator writes about a million rows a second on one core. Every
	# field is a function of the record number, so N generators writing
	# N slices concatenate into exactly the file one would have written —
	# which is what -seq-base is for.
	jobs=${XOGTA_GEN_JOBS:-$WORKERS}
	per=$(( (rows + jobs - 1) / jobs ))
	rm -f "$WORK/big.dat"
	i=0
	while [ "$i" -lt "$jobs" ]; do
		# The last slice takes the remainder. Every generator writing a full
		# rounded-up slice overshoots by jobs - (rows mod jobs): a "100M row"
		# file on a 56-core box held 100,000,040 rows, so every rate and every
		# row count quoted from it was quietly wrong.
		base=$((i * per))
		this=$per
		[ $((base + this)) -gt "$rows" ] && this=$((rows - base))
		if [ "$this" -gt 0 ]; then
			"$BIN/xogta-gen" -rows "$this" -seq-base "$base" \
				-cards "$cards" -customers "$customers" \
				-data "$WORK/part-$i.dat" >/dev/null 2>&1 &
		fi
		i=$((i + 1))
	done
	wait
	# The copybook comes from the same table the data did, so the two cannot
	# disagree; a copybook that is one byte out decodes into plausible rubbish.
	"$BIN/xogta-gen" -rows 0 -cards "$cards" -customers "$customers" \
		-copybook "$WORK/cust.cpy" >/dev/null 2>&1
	i=0
	while [ "$i" -lt "$jobs" ]; do
		# A slice may not exist: when rows < jobs, the tail generators have
		# nothing to write.
		if [ -f "$WORK/part-$i.dat" ]; then
			cat "$WORK/part-$i.dat" >>"$WORK/big.dat"
			rm -f "$WORK/part-$i.dat"
		fi
		i=$((i + 1))
	done
	say "wrote $WORK/big.dat: $(du -h "$WORK/big.dat" | cut -f1), $jobs generators"
}

seed_postgres() {
	rows=$1 cards=$2 customers=$3
	dsn=${XOGTA_SOURCE_DSN:?source.env has no XOGTA_SOURCE_DSN}
	# The password in psql's environment, not among its arguments, which ps shows.
	source_at=$dsn source_login=""
	case $dsn in *://*:*@* )
		source_login=${dsn#*://}; source_login=${source_login%%@*}
		source_at="${dsn%%://*}://${source_login%%:*}@${dsn#*@}" ;;
	esac
	source_sql() { PGPASSWORD=${source_login#*:} psql "$source_at" "$@"; }
	# generate_series fills the table without an import or a generator: the
	# same shapes the file has, from the row number, so the two sources cover
	# the same key space.
	source_sql -v ON_ERROR_STOP=1 -q <<SQL
DROP TABLE IF EXISTS cards;
CREATE UNLOGGED TABLE cards (
  cust_id     bigint  NOT NULL,
  card_number text    NOT NULL,
  ssn         text    NOT NULL,
  phone       text    NOT NULL,
  txt_01      text    NOT NULL,
  txt_02      text    NOT NULL,
  amount      numeric(12,2) NOT NULL,
  seq         bigint  NOT NULL
);
INSERT INTO cards
SELECT s % $customers,
       lpad((4111111111110000 + s % $cards)::text, 16, '0'),
       lpad((100000000 + s % 800000000)::text, 9, '0'),
       lpad((2125550000 + s % 9000000)::text, 10, '0'),
       'T' || lpad((s % 1000000)::text, 5, '0'),
       'U' || lpad((s % 1000000)::text, 5, '0'),
       ((s % 100000)::numeric / 100),
       s
FROM generate_series(0, $rows - 1) AS s;
CREATE INDEX ON cards (seq);
ANALYZE cards;
SQL
	say "seeded $(source_sql -qAtc 'SELECT count(*) FROM cards') rows in the source database"
}

seed_db2() {
	rows=$1 cards=$2 customers=$3
	data=${XOGTA_DB2_DATA:?source.env has no XOGTA_DB2_DATA}
	# The rows go in through LOAD from a delimited file, the way a Db2 shop
	# bulk-loads: minimally logged, so 100M rows do not fill the transaction
	# log as an INSERT ... SELECT would. NONRECOVERABLE leaves no backup
	# pending. The file is under the database's own directory, which the
	# container sees as /database, and is removed once loaded.
	#
	# The columns are quoted lower case so that the extract's columns, and the
	# Iceberg table they land in, are the same as every other source's; an
	# unquoted name in Db2 folds to upper case. The table is not: -from-table
	# names it as written, unquoted, so it is CARDS, as a Db2 table would be.
	seed=$data/seed
	install -d -m 0755 "$seed"
	python3 - "$rows" "$cards" "$customers" >"$seed/cards.del" <<'PY'
import sys
rows, cards, customers = (int(x) for x in sys.argv[1:4])
w = sys.stdout.write
for s in range(rows):
    a = s % 100000
    w("%d,%016d,%09d,%010d,T%05d,U%05d,%d.%02d,%d\n"
      % (s % customers, 4111111111110000 + s % cards, 100000000 + s % 800000000,
         2125550000 + s % 9000000, s % 1000000, s % 1000000, a // 100, a % 100, s))
PY
	chmod 0644 "$seed/cards.del"
	cat >"$seed/load.sql" <<'SQL'
CONNECT TO CARDS;
CREATE TABLE cards (
  "cust_id"     BIGINT        NOT NULL,
  "card_number" VARCHAR(16)   NOT NULL,
  "ssn"         VARCHAR(9)    NOT NULL,
  "phone"       VARCHAR(10)   NOT NULL,
  "txt_01"      VARCHAR(8)    NOT NULL,
  "txt_02"      VARCHAR(8)    NOT NULL,
  "amount"      DECIMAL(12,2) NOT NULL,
  "seq"         BIGINT        NOT NULL
);
LOAD FROM /database/seed/cards.del OF DEL INSERT INTO cards NONRECOVERABLE;
CREATE INDEX cards_seq ON cards ("seq");
RUNSTATS ON TABLE db2inst1.cards AND INDEXES ALL;
CONNECT RESET;
SQL
	chmod 0644 "$seed/load.sql"
	docker exec xogta-db2 su - db2inst1 -c 'db2 connect to CARDS >/dev/null && db2 "DROP TABLE cards" >/dev/null' || true
	# The CLP exits 0, 1 (no rows) or 2 (a warning, which LOAD always gives
	# for its summary); 4 and 8 are errors.
	set +e
	docker exec xogta-db2 su - db2inst1 -c 'db2 -tvf /database/seed/load.sql' >"$seed/load.out" 2>&1
	rc=$?
	set -e
	rm -f "$seed/cards.del"
	if [ "$rc" -ge 4 ]; then
		cat "$seed/load.out"
		fail "the Db2 load failed (db2 rc $rc)"
	fi
	grep -E 'Number of rows (read|loaded|rejected)' "$seed/load.out" | sed 's/^ */  /'
	n=$(docker exec xogta-db2 su - db2inst1 -c 'db2 connect to CARDS >/dev/null && db2 -x "SELECT COUNT(*) FROM cards"' | tr -d ' ')
	say "seeded $n rows in the source Db2"
}

seed_kafka() {
	rows=$1 cards=$2 customers=$3
	brokers=${XOGTA_SOURCE_BROKERS:?source.env has no XOGTA_SOURCE_BROKERS}
	kafka=${XOGTA_KAFKA_HOME:-/opt/kafka}
	topic=${XOGTA_TOPIC:-cards}
	"$kafka/bin/kafka-topics.sh" --bootstrap-server "$brokers" --delete --topic "$topic" >/dev/null 2>&1 || true
	"$kafka/bin/kafka-topics.sh" --bootstrap-server "$brokers" --create --topic "$topic" \
		--partitions "${KAFKA_PARTITIONS:-16}" --replication-factor 1 >/dev/null
	# The producer is python writing JSON to the console producer: the messages
	# are what the extractor decodes, and their columns are the contract's.
	python3 - "$rows" "$cards" "$customers" <<'PY' | \
		"$kafka/bin/kafka-console-producer.sh" --bootstrap-server "$brokers" --topic "$topic" \
		--producer-property compression.type=lz4 --producer-property batch.size=1048576 \
		--producer-property linger.ms=100 >/dev/null
import sys
rows, cards, customers = (int(x) for x in sys.argv[1:4])
out = sys.stdout
for s in range(rows):
    out.write(
        '{"cust_id":%d,"card_number":"%016d","ssn":"%09d","phone":"%010d",'
        '"txt_01":"T%05d","txt_02":"U%05d","amount":%d,"seq":%d}\n'
        % (s % customers, 4111111111110000 + s % cards, 100000000 + s % 800000000,
           2125550000 + s % 9000000, s % 1000000, s % 1000000, s % 100000, s)
    )
PY
	say "produced $rows messages to $topic"
}

# --------------------------------------------------------------------- stages

# record <label> <stage> <command...>: run it, time it, keep everything.
record() {
	label=$1 stage=$2; shift 2
	d="$RESULTS/$label"
	mkdir -p "$d"
	started=$(now)
	begin=$(date +%s)
	set +e
	/usr/bin/time -v "$@" >"$d/$stage.out" 2>"$d/$stage.time"
	rc=$?
	set -e
	end=$(date +%s)
	printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
		"$stage" "$rc" "$((end - begin))" "$started" "$(now)" "$KIND" >>"$d/stages.tsv"
	say "$stage: rc=$rc in $((end - begin))s"
	return $rc
}

do_premint() {
	rows=$1 cards=$2 customers=$3 label=${4:-premint}
	[ "$KIND" = ebcdic ] || { say "premint applies to the file source only; skipping"; return 0; }
	# Pure minting: keep XOGTA_VAULT_WINDOW >= 8192 here (see do_job).
	record "$label" premint "$BIN/artio-extract" premint \
		-copybook "$WORK/cust.cpy" -data "$WORK/big.dat" -table "$TABLE" \
		-decode-workers "$WORKERS" -vault-window "${XOGTA_VAULT_WINDOW:-20000}" \
		-chunk "${XOGTA_PREMINT_CHUNK:-2000000}" \
		-custody-concurrency "${XOGTA_CUSTODY_CONC:-16}" \
		-keyring-concurrency "${XOGTA_KEYRING_CONC:-16}" \
		-tokenize "$(tokspec)"
}

# do_job runs one extract. The knobs, all from the environment so one phase
# can differ from the next without editing this file:
#
#   XOGTA_VAULT_WINDOW       values per vault request (default 20000). Set it
#                            per phase. A mint phase wants >= 8192: custody
#                            commits per partition per request, so a small
#                            window turns every request into ~one synchronous
#                            commit per partition (25 Sep: 128 -> 35k rows/s,
#                            8192 -> 93k rows/s, 49x fewer commits). Retrieval
#                            commits nothing and does not care.
#   XOGTA_TRANSFORM_WORKERS  -transform-workers (default 8)
#   XOGTA_IN_FLIGHT          -in-flight, batches between decode and write
#                            (default 16)
#   XOGTA_CUSTODY_CONC, XOGTA_KEYRING_CONC
#                            requests in flight per vault from this box. The
#                            keyring pool must exceed the sum over every
#                            source box running at once (keyring README).
do_job() {
	label=$1 rows=$2; shift 2
	out=$(destination "$label")
	d="$RESULTS/$label"; mkdir -p "$d"
	case $KIND in
		ebcdic )
			record "$label" job "$BIN/artio-extract" unload \
				-copybook "$WORK/cust.cpy" -data "$WORK/big.dat" \
				-out "$out" -manifest "$d/manifest.json" -table "$TABLE" \
				-decode-workers "$WORKERS" -vault-window "${XOGTA_VAULT_WINDOW:-20000}" \
				-custody-concurrency "${XOGTA_CUSTODY_CONC:-16}" \
				-keyring-concurrency "${XOGTA_KEYRING_CONC:-16}" \
				-transform-workers "${XOGTA_TRANSFORM_WORKERS:-8}" -in-flight "${XOGTA_IN_FLIGHT:-16}" \
				-tokenize "$(tokspec)" "$@"
			;;
		postgres )
			# The parallel read (one query per range) writes a local directory
			# and cannot deliver to the object store; with a destination there,
			# the job reads once and streams each shard up as it completes.
			read_mode="-partition-column seq -parallel $WORKERS"
			case $out in s3://* ) read_mode="" ;; esac
			# shellcheck disable=SC2086 # $read_mode is empty or the flags set two lines above with $WORKERS (XOGTA_DECODE_WORKERS, a count); one flag per word
			record "$label" job "$BIN/artio-extract" sql \
				-driver postgres -dsn "${XOGTA_SOURCE_DSN}" \
				-from-table cards $read_mode \
				-out "$out" -manifest "$d/manifest.json" -table "$TABLE" \
				-vault-window "${XOGTA_VAULT_WINDOW:-20000}" \
				-custody-concurrency "${XOGTA_CUSTODY_CONC:-16}" \
				-keyring-concurrency "${XOGTA_KEYRING_CONC:-16}" \
				-transform-workers "${XOGTA_TRANSFORM_WORKERS:-8}" -in-flight "${XOGTA_IN_FLIGHT:-16}" \
				-tokenize "$(tokspec)" "$@"
			;;
		db2 )
			# As postgres, with IBM's driver: the Db2 build of the extractor,
			# and the DSN (which carries the password) from its 0400 file
			# rather than the command line.
			read_mode="-partition-column seq -parallel $WORKERS"
			case $out in s3://* ) read_mode="" ;; esac
			# shellcheck disable=SC2086 # $read_mode is empty or the flags set two lines above with $WORKERS (XOGTA_DECODE_WORKERS, a count); one flag per word
			record "$label" job env PARQ_DSN_FILE="${XOGTA_SOURCE_DSN_FILE:?source.env has no XOGTA_SOURCE_DSN_FILE}" \
				"$BIN/artio-extract-db2" sql -driver db2 \
				-from-table cards $read_mode \
				-out "$out" -manifest "$d/manifest.json" -table "$TABLE" \
				-vault-window "${XOGTA_VAULT_WINDOW:-20000}" \
				-custody-concurrency "${XOGTA_CUSTODY_CONC:-16}" \
				-keyring-concurrency "${XOGTA_KEYRING_CONC:-16}" \
				-transform-workers "${XOGTA_TRANSFORM_WORKERS:-8}" -in-flight "${XOGTA_IN_FLIGHT:-16}" \
				-tokenize "$(tokspec)" "$@"
			;;
		kafka )
			record "$label" job "$BIN/artio-extract" kafka \
				-brokers "${XOGTA_SOURCE_BROKERS}" -topic "${XOGTA_TOPIC:-cards}" \
				-columns cust_id,card_number,ssn,phone,txt_01,txt_02,amount,seq \
				-max-messages "$rows" \
				-out "$out" -manifest "$d/manifest.json" -table "$TABLE" \
				-vault-window "${XOGTA_VAULT_WINDOW:-20000}" \
				-custody-concurrency "${XOGTA_CUSTODY_CONC:-16}" \
				-keyring-concurrency "${XOGTA_KEYRING_CONC:-16}" \
				-transform-workers "${XOGTA_TRANSFORM_WORKERS:-8}" -in-flight "${XOGTA_IN_FLIGHT:-16}" \
				-tokenize "$(tokspec)" "$@"
			;;
	esac
}

do_verify() {
	label=$1
	d="$RESULTS/$label"
	[ -r "$d/manifest.json" ] || fail "no manifest at $d/manifest.json"
	{
		printf 'host\t%s\nkind\t%s\nlabel\t%s\n' "$(hostname -s)" "$KIND" "$label"
		python3 - "$d/manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
out = m.get("output", {})
tok = m.get("tokenization", {}) or {}
print("rows\t%s" % out.get("rows"))
print("bytes\t%s" % out.get("bytes"))
print("sha256\t%s" % out.get("sha256"))
print("parts\t%s" % len(out.get("parts", []) or []))
for k in ("values_tokenized", "values_encrypted", "values_empty", "values_sent",
          "values_minted", "values_looked_up"):
    if k in tok:
        print("%s\t%s" % (k, tok[k]))
PY
		# What each stage cost, and what the machine was doing while it did.
		[ -r "$d/stages.tsv" ] && awk -F'\t' '{printf "stage_%s_seconds\t%s\n", $1, $3}' "$d/stages.tsv"
		for t in "$d"/*.time; do
			[ -r "$t" ] || continue
			awk -F': ' '/Maximum resident set size|Elapsed \(wall clock\)|Percent of CPU/ {
				gsub(/^\t/, "", $1); printf "%s_%s\t%s\n", FILENAME, $1, $2 }' "$t"
		done
	} >"$d/summary.tsv"
	cat "$d/summary.tsv"
}

case ${1:-} in
	seed )
		shift
		rows=${1:?rows}; cards=${2:-$((rows * 2 / 5))}; customers=${3:-$((rows * 3 / 10))}
		step "seed $KIND: $rows rows, $cards cards, $customers customers"
		case $KIND in
			ebcdic )   seed_ebcdic "$rows" "$cards" "$customers" ;;
			postgres ) seed_postgres "$rows" "$cards" "$customers" ;;
			kafka )    seed_kafka "$rows" "$cards" "$customers" ;;
			db2 )      seed_db2 "$rows" "$cards" "$customers" ;;
		esac
		;;
	premint )
		shift
		rows=${1:?rows}; cards=${2:-$((rows * 2 / 5))}; customers=${3:-$((rows * 3 / 10))}
		step "premint $cards cards and $customers customers"
		do_premint "$rows" "$cards" "$customers"
		;;
	job )
		shift
		label=${1:?label}; rows=${2:?rows}; shift 2
		step "job $label ($KIND, $rows rows)"
		do_job "$label" "$rows" "$@"
		;;
	verify )
		shift; step "verify ${1:?label}"; do_verify "$1" ;;
	* )
		sed -n '2,20p' "$0"; exit 2 ;;
esac
