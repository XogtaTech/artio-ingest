#!/bin/sh
# The production qualification exercise.
#
# Produces an evidence report: what was run, against which build, with a
# verdict per step and one overall. The overall verdict is PASS only when every
# required step ran and passed. A step that could not run is recorded as NOT
# RUN with the reason and what it needs — never skipped silently, and never
# counted as a pass.
#
# That rule is the whole point. "The demo worked" is not a qualification
# result, and neither is a report whose green ticks quietly omit the steps
# nobody got to.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out=${1:-$root/qualification/evidence}
mkdir -p "$out"
report="$out/report.md"
: > "$out/steps.tsv"

pass=0; fail=0; notrun=0

# record <id> <verdict> <title> <detail>
record() {
	printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$out/steps.tsv"
	case $2 in
	PASS) pass=$((pass + 1)) ;;
	FAIL) fail=$((fail + 1)) ;;
	*) notrun=$((notrun + 1)) ;;
	esac
	printf '  %-6s %s\n' "$2" "$3"
}

echo "qualification: $(date -u +%Y-%m-%dT%H:%M:%SZ)"

# ── the build under test ────────────────────────────────────────────
# Recorded first and unconditionally: a report that does not say what it
# qualified is an anecdote.
version=$(snook-run -version 2>/dev/null || echo "unavailable")
echo "build: $version"

# ── 1. install into a clean environment, published instructions only ──
# The Dockerfile runs docs/install.sh in an image that has never seen this
# project. If it builds, the published procedure works on a bare machine; if
# the four binaries report one version, the installation is complete rather
# than partial.
if command -v docker >/dev/null 2>&1; then
	if docker build -f "$root/qualification/Dockerfile" -t snook-qual:exercise \
		"$root/.." >"$out/step1.log" 2>&1; then
		versions=$(docker run --rm snook-qual:exercise sh -c \
			'for t in snook-run snook-load snook-extract snook-etl; do $t -version; done' \
			2>/dev/null | awk '{print $2}' | sort -u | wc -l | tr -d ' ')
		if [ "$versions" = "1" ]; then
			record 1 PASS "clean install from the published instructions" \
				"four binaries, one version"
		else
			record 1 FAIL "clean install from the published instructions" \
				"the installed binaries report $versions different versions; a partial upgrade"
		fi
	elif grep -qiE 'no space left|write error|exit code: 100' "$out/step1.log"; then
		# The machine ran out of disk. That is not a finding about the
		# installation procedure, and recording it as one would put a false
		# failure in the report — the same mistake as counting a step that did
		# not run as a step that passed, in the other direction.
		record 1 "NOT RUN" "clean install from the published instructions" \
			"this machine ran out of Docker disk; free space and re-run (docker system df)"
	else
		record 1 FAIL "clean install from the published instructions" \
			"the image did not build; docs/install.sh does not work on a bare machine. See $out/step1.log"
	fi
else
	record 1 "NOT RUN" "clean install from the published instructions" \
		"docker is not available; this step needs a machine that has never had the project on it"
fi

# ── 2 and 3: the platform, running ──────────────────────────────────
# These need the rig. They are skipped rather than failed when it is not up,
# because "the exercise was not run here" and "the platform is broken" are
# different results and a report that confuses them is worthless.
export QUAL_DSN="postgres://postgres:qualification@127.0.0.1:55432/source?sslmode=disable"
export AWS_ACCESS_KEY_ID=minioadmin AWS_SECRET_ACCESS_KEY=minioadmin
export AWS_REGION=us-east-1 AWS_ENDPOINT_URL_S3=http://127.0.0.1:9100
contract="$root/qualification/fixtures/customers.yaml"
state="$out/state"
bindir=$(dirname "$(command -v snook-run 2>/dev/null || echo /nonexistent/x)")

watermark_of() {
	snook-load watermark -catalog-provider rest -catalog-uri "$1" -table qual.customers 2>/dev/null |
		sed -n 2p
}
source_rows() {
	docker exec qual-source psql -U postgres -d source -tAc "$1" 2>/dev/null | tr -d ' '
}

if ! curl -fsS -o /dev/null http://127.0.0.1:8282/v1/config?warehouse=s3://warehouse/ 2>/dev/null; then
	record 2 "NOT RUN" "representative ETL: protection, incremental, fan-out" \
		"the rig is not up; start it with qualification/rig.sh up"
	record 3 "NOT RUN" "interrupt a destination and verify recovery" \
		"needs step 2"
else
	rm -rf "$state"
	docker exec -i qual-source psql -U postgres -d source \
		< "$root/qualification/fixtures/seed.sql" >/dev/null 2>&1

	# Reset the destinations too, not only the source. An exercise that reseeds
	# one side and not the other is not repeatable: the second run reads a
	# watermark left by the first, the incremental window comes out empty, and
	# the failure looks like the platform rather than the fixture.
	for port in 8282 8283; do
		curl -fsS -X DELETE "http://127.0.0.1:$port/v1/namespaces/qual/tables/customers?purgeRequested=true" \
			>/dev/null 2>&1 || true
	done

	# The full load, fanned out to the destination and the mirror, with the
	# email column protected on the way through.
	if snook-run run "$contract" -state "$state" -bin-dir "$bindir" >"$out/step2.log" 2>&1; then
		masked=$(grep -o '"values_tokenized": *[0-9]*' "$state"/qual-customers/runs/*/extract.manifest.json 2>/dev/null |
			tail -1 | grep -o '[0-9]*$')
		primary=$(watermark_of http://127.0.0.1:8282)
		mirror=$(watermark_of http://127.0.0.1:8283)
		if [ "$masked" = "3000" ] && [ -n "$primary" ] && [ "$primary" = "$mirror" ]; then
			# Incremental: new rows past the watermark, and only those.
			docker exec qual-source psql -U postgres -d source -c "
				INSERT INTO customers (id, name, email, amount, updated_at)
				SELECT i, 'customer ' || lpad(i::text,6,'0'),
				       'user' || lpad(i::text,6,'0') || '@example.com',
				       (i::numeric/100)+0.01,
				       timestamp '2026-09-04 00:00:00' + (i * interval '1 second')
				FROM generate_series(3001, 3500) AS i;" >/dev/null 2>&1
			snook-run run "$contract" -incremental -state "$state" -bin-dir "$bindir" \
				>"$out/step2b.log" 2>&1 || true
			window=$(grep -o 'snook-extract: [0-9]* rows' "$out/step2b.log" | tail -1 | grep -o '[0-9]*')
			if [ "$window" = "500" ]; then
				record 2 PASS "representative ETL: protection, incremental, fan-out" \
					"3000 values masked; both catalogs level; the incremental window read 500 rows, not 3500"
			else
				record 2 FAIL "representative ETL: protection, incremental, fan-out" \
					"the incremental window read $window rows, want the 500 added past the watermark"
			fi
		else
			record 2 FAIL "representative ETL: protection, incremental, fan-out" \
				"masked=$masked (want 3000), primary=$primary, mirror=$mirror"
		fi
	else
		record 2 FAIL "representative ETL: protection, incremental, fan-out" \
			"the run failed; see $out/step2.log"
	fi

	# Interrupt: stop the mirror mid-fan-out, then bring it back and check the
	# pipeline reaches the source's own high-water mark at both destinations.
	docker exec qual-source psql -U postgres -d source -c "
		INSERT INTO customers (id, name, email, amount, updated_at)
		SELECT i, 'customer ' || lpad(i::text,6,'0'),
		       'user' || lpad(i::text,6,'0') || '@example.com',
		       (i::numeric/100)+0.01,
		       timestamp '2026-09-05 00:00:00' + (i * interval '1 second')
		FROM generate_series(3501, 3700) AS i;" >/dev/null 2>&1
	docker stop qual-catalog-mirror >/dev/null 2>&1
	if snook-run run "$contract" -incremental -state "$state" -bin-dir "$bindir" \
		>"$out/step3.log" 2>&1; then
		record 3 FAIL "interrupt a destination and verify recovery" \
			"the run succeeded with a destination down; it should have refused"
	else
		docker start qual-catalog-mirror >/dev/null 2>&1
		i=0
		while [ "$i" -lt 60 ] && ! curl -fsS -o /dev/null \
			http://127.0.0.1:8283/v1/config?warehouse=s3://warehouse-mirror/ 2>/dev/null; do
			i=$((i + 1)); sleep 1
		done
		snook-run run "$contract" -incremental -state "$state" -bin-dir "$bindir" \
			>"$out/step3b.log" 2>&1 || true
		primary=$(watermark_of http://127.0.0.1:8282)
		mirror=$(watermark_of http://127.0.0.1:8283)
		want=$(source_rows "SELECT to_char(max(updated_at),'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') FROM customers")
		if [ -n "$primary" ] && [ "$primary" = "$mirror" ] && [ "$primary" = "$want" ]; then
			record 3 PASS "interrupt a destination and verify recovery" \
				"refused while the mirror was down, then both reached the source's own high-water mark $want"
		else
			record 3 FAIL "interrupt a destination and verify recovery" \
				"after recovery primary=$primary mirror=$mirror, source=$want"
		fi
	fi
fi
record 4 "NOT RUN" "restore state and keys; verify erasure and retirement consequences" \
	"needs a keyring instance and the KEK retirement window from ADR 0002"
record 5 "NOT RUN" "upgrade from the previous supported release, then roll back" \
	"needs a previous tagged release of snook; the repository has no tags yet, so there is nothing to upgrade from"
record 6 "NOT RUN" "sustained workload against explicit thresholds" \
	"needs step 2 and a stated volume and duration; PROFILE.md does not yet name them"

# ── 7. a second person and the runbook ──────────────────────────────
# Never automatable, by construction: the thing under test is whether a person
# who did not write the system can resolve a blocked batch from the written
# runbook. A script cannot stand in for that and should not pretend to.
record 7 "NOT RUN" "another person diagnoses a blocked batch from the runbook" \
	"by construction: this step tests the runbook against somebody who did not write the system"

# ── the report ──────────────────────────────────────────────────────
verdict=INCOMPLETE
if [ "$fail" -gt 0 ]; then
	verdict=FAIL
elif [ "$notrun" -eq 0 ]; then
	verdict=PASS
fi

{
	echo "# Production qualification — evidence"
	echo
	echo "| | |"
	echo "|---|---|"
	echo "| Verdict | **$verdict** |"
	echo "| Build | \`$version\` |"
	echo "| Date | $(date -u +%Y-%m-%dT%H:%M:%SZ) |"
	echo "| Profile | [PROFILE.md](../PROFILE.md) |"
	echo "| Steps | $pass passed, $fail failed, $notrun not run |"
	echo
	echo "A verdict of PASS requires every step to have run and passed."
	echo "INCOMPLETE means the exercise did not fail — it did not finish."
	echo
	echo "## Steps"
	echo
	echo "| # | Verdict | Step | Detail |"
	echo "|---|---|---|---|"
	while IFS=$(printf '\t') read -r id v title detail; do
		echo "| $id | $v | $title | $detail |"
	done < "$out/steps.tsv"
	echo
	echo "## Environment"
	echo
	echo '```'
	sh "$root/../snooketl/ci/environment.sh" 2>/dev/null || echo "(unavailable)"
	echo '```'
	echo
	echo "## Known limitations"
	echo
	sed -n '/^## Outside the profile/,/^## Why this shape/p' "$root/qualification/PROFILE.md" |
		sed '1d;$d'
	echo
	echo "See [FINDINGS.md](../FINDINGS.md) for what this exercise has already found."
} > "$report"

echo
echo "verdict: $verdict ($pass passed, $fail failed, $notrun not run)"
echo "report:  $report"
[ "$verdict" = FAIL ] && exit 1
exit 0
