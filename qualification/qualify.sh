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

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
out=${1:-$root/qualification/evidence}
KCTX=${ARTIO_QUAL_KUBECONTEXT:-kind-artio-qual}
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

# part <script> <how many steps> <its first step>: a script of its own writes
# its lines to the same steps.tsv. Each of its steps has to be there, or the
# exercise would pass for want of an answer.
part() {
	before=$(wc -l < "$out/steps.tsv")
	"$root/qualification/$1.sh" "$out" || true
	tail -n +$((before + 1)) "$out/steps.tsv" > "$out/part.tsv"
	while IFS=$(printf '\t') read -r id v title detail; do
		case $v in PASS) pass=$((pass + 1)) ;; FAIL) fail=$((fail + 1)) ;; *) notrun=$((notrun + 1)) ;; esac
	done < "$out/part.tsv"
	[ "$(wc -l < "$out/part.tsv" | tr -d ' ')" = "$2" ] ||
		record "$3" FAIL "the steps of $1.sh" "the exercise did not say what became of its $2 steps; see $out/$1.log"
	rm -f "$out/part.tsv"
}

echo "qualification: $(date -u +%Y-%m-%dT%H:%M:%SZ)"

# ── the build under test ────────────────────────────────────────────
# Recorded first and unconditionally: a report that does not say what it
# qualified is an anecdote.
version=$(artio-run -version 2>/dev/null || echo "unavailable")
echo "build: $version"

# ── 1. install into a clean environment, published instructions only ──
# The Dockerfile runs docs/install.sh in an image that has never seen this
# project. If it builds, the published procedure works on a bare machine; if
# the four binaries report one version, the installation is complete rather
# than partial.
if command -v docker >/dev/null 2>&1; then
	if docker build -f "$root/qualification/Dockerfile" -t artio-qual:exercise \
		"$root/.." >"$out/step1.log" 2>&1; then
		versions=$(docker run --rm artio-qual:exercise sh -c \
			'for t in artio-run artio-load artio-extract artio-etl; do $t -version; done' \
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
# The contract's env:QUAL_DSN is read from the file QUAL_DSN_FILE names: the
# Artio tools refuse a secret in a plain variable unless told
# -allow-env-secrets, and the exercise does not tell them.
# Outside $out, which is evidence and may be committed.
qual_secrets=$(mktemp -d); trap 'rm -rf "$qual_secrets"' EXIT
( umask 077; printf '%s\n' "postgres://postgres:qualification@127.0.0.1:55432/source?sslmode=disable" > "$qual_secrets/qual-dsn" )
unset QUAL_DSN
export QUAL_DSN_FILE="$qual_secrets/qual-dsn"
export AWS_ACCESS_KEY_ID=minioadmin AWS_SECRET_ACCESS_KEY=minioadmin
export AWS_REGION=us-east-1 AWS_ENDPOINT_URL_S3=http://127.0.0.1:9100
contract="$root/qualification/fixtures/customers.yaml"
state="$out/state"
bindir=$(dirname "$(command -v artio-run 2>/dev/null || echo /nonexistent/x)")

# Every value below is read out of a log or a catalog and may legitimately not
# be there — a step that produced no rows, a table that does not exist yet. An
# assignment from a failed command substitution ends the whole script under
# `set -e`, which is how an earlier run reported six steps and stopped: not a
# failure, an exit. Hence the `|| true` on each of them; the emptiness is then
# a value the step can judge rather than the end of the exercise.
# A millisecond clock. `date +%s000` is epoch seconds with a literal "000"
# stuck on the end, not milliseconds — so two runs inside the same second
# measured as zero apart, and the sustained step reported the sixth day costing
# 0% of the first and passed on it. BSD date has no %N; python3 is already a
# stated requirement of this exercise.
now_ms() {
	python3 -c 'import time; print(int(time.time()*1000))' 2>/dev/null || echo 0
}

# A measurement that is absent is not a measurement of zero. Returning the empty
# string lets each step tell the difference and fail rather than assume.
count_rows() {
	grep -o 'artio-extract: [0-9]* rows' "$1" 2>/dev/null | tail -1 | grep -o '[0-9]*' || true
}

watermark_of() {
	artio-load watermark -catalog-provider rest -catalog-uri "$1" -table qual.customers 2>/dev/null |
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
	if artio-run run "$contract" -state "$state" -bin-dir "$bindir" >"$out/step2.log" 2>&1; then
		masked=$(grep -o '"values_tokenized": *[0-9]*' "$state"/qual-customers/runs/*/extract.manifest.json 2>/dev/null |
			tail -1 | grep -o '[0-9]*$' || true)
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
			# The exit status matters as much as the row count. Reading "500
			# rows extracted" out of a log says the extractor ran; it says
			# nothing about whether the ingest that followed it worked, and a
			# run that failed after extracting would have passed this step.
			incr_ok=yes
			artio-run run "$contract" -incremental -state "$state" -bin-dir "$bindir" \
				>"$out/step2b.log" 2>&1 || incr_ok=no
			window=$(count_rows "$out/step2b.log")
			after_primary=$(watermark_of http://127.0.0.1:8282)
			after_mirror=$(watermark_of http://127.0.0.1:8283)
			if [ "$incr_ok" != yes ]; then
				record 2 FAIL "representative ETL: protection, incremental, fan-out" \
					"the incremental run failed; see $out/step2b.log"
			elif [ -z "$window" ]; then
				record 2 FAIL "representative ETL: protection, incremental, fan-out" \
					"the incremental run reported no row count at all; the measurement is missing, not zero"
			elif [ "$after_primary" != "$after_mirror" ] || [ -z "$after_primary" ]; then
				record 2 FAIL "representative ETL: protection, incremental, fan-out" \
					"after the incremental run the destinations differ: primary=$after_primary mirror=$after_mirror"
			elif [ "$window" = "500" ]; then
				record 2 PASS "representative ETL: protection, incremental, fan-out" \
					"3000 values masked; both catalogs level at $after_primary; the incremental window read 500 rows, not 3500"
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
	if artio-run run "$contract" -incremental -state "$state" -bin-dir "$bindir" \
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
		artio-run run "$contract" -incremental -state "$state" -bin-dir "$bindir" \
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
# ── 4. state and keys ───────────────────────────────────────────────
# The run state is a cache, not a record of truth: the destination table owns
# where the contract has got to. So the test of "restore state" is to destroy
# it and check the pipeline still knows where it was — which is the property
# ADR 0003 claims and the only one that makes a lost state directory survivable.
if [ -d "$state" ] && command -v artio-load >/dev/null 2>&1; then
	before=$(watermark_of http://127.0.0.1:8282)
	rm -rf "$state"
	after_primary=$(watermark_of http://127.0.0.1:8282)
	if [ -n "$before" ] && [ "$before" = "$after_primary" ]; then
		# And a run from no state at all must not re-read what is already there.
		artio-run run "$contract" -incremental -state "$state" -bin-dir "$bindir" \
			>"$out/step4.log" 2>&1 || true
		# What this step proves is that the watermark survived on the table and
		# the next run therefore read nothing. The run then *fails*, and that is
		# expected rather than a defect of the recovery: this contract carries
		# row_count_min 1, and an incremental window with nothing in it trips
		# it. See FINDINGS.md 15 — a quiet day failing a pipeline is a real
		# question about that rule on an incremental contract, and it is not
		# what this step is measuring.
		#
		# So the assertion is the row count, and the count must exist. The
		# earlier version read a missing measurement as zero and passed, which
		# is how a genuinely failing run looked like a successful one.
		reread=$(count_rows "$out/step4.log")
		if [ -n "$reread" ] && [ "$reread" -eq 0 ] 2>/dev/null; then
			record 4 PASS "restore state: the destination knows where the contract had got to" \
				"state directory deleted; the watermark survived at $before and the next run re-read $reread rows (it then fails row_count_min, which is finding 15 and not this step)"
		elif [ -z "$reread" ]; then
			record 4 FAIL "restore state: the destination knows where the contract had got to" \
				"the run reported no row count; the measurement is missing, not zero"
		else
			record 4 FAIL "restore state: the destination knows where the contract had got to" \
				"after losing the state directory the run re-read $reread rows that were already loaded"
		fi
	else
		record 4 FAIL "restore state: the destination knows where the contract had got to" \
			"the watermark did not survive losing the state directory: before=$before after=$after_primary"
	fi
	# Key restore and the erasure consequences are a keyring exercise and are
	# not in this contract: the profile protects with a local mask, which has
	# no key to lose. Saying so is the point — the step above is half of what
	# step 4 asks for, and the report should not imply otherwise.
else
	record 4 "NOT RUN" "restore state: the destination knows where the contract had got to" \
		"needs step 2"
fi

# ── 5. upgrade, then roll back ──────────────────────────────────────
# The real question is not whether the new release runs. It is whether the old
# one still runs afterwards, against tables the new one has written — because
# that is what a rollback is, and a rollback that cannot read its own data is
# not a rollback.
oldbin=${ARTIO_PREVIOUS_BIN:-}
if [ -n "$oldbin" ] && [ -x "$oldbin/artio-run" ]; then
	oldver=$("$oldbin/artio-run" -version 2>/dev/null | awk '{print $2}' || true)
	newver=$(artio-run -version 2>/dev/null | awk '{print $2}' || true)
	docker exec qual-source psql -U postgres -d source -c "
		INSERT INTO customers (id, name, email, amount, updated_at)
		SELECT i, 'customer ' || lpad(i::text,6,'0'),
		       'user' || lpad(i::text,6,'0') || '@example.com',
		       (i::numeric/100)+0.01,
		       timestamp '2026-09-06 00:00:00' + (i * interval '1 second')
		FROM generate_series(3701, 3800) AS i;" >/dev/null 2>&1
	if "$oldbin/artio-run" run "$contract" -incremental -state "$state" -bin-dir "$oldbin" \
		>"$out/step5.log" 2>&1; then
		rolled=$(watermark_of http://127.0.0.1:8282)
		mrolled=$(watermark_of http://127.0.0.1:8283)
		if [ -n "$rolled" ] && [ "$rolled" = "$mrolled" ]; then
			record 5 PASS "upgrade to $newver, then roll back to $oldver" \
				"the previous release ran against tables the current one wrote, and both destinations stayed level"
		else
			record 5 FAIL "upgrade to $newver, then roll back to $oldver" \
				"after the rollback the destinations differ: primary=$rolled mirror=$mrolled"
		fi
	else
		record 5 FAIL "upgrade to $newver, then roll back to $oldver" \
			"the previous release could not run against tables the current one wrote; see $out/step5.log"
	fi
else
	record 5 "NOT RUN" "upgrade from the previous release, then roll back" \
		"set ARTIO_PREVIOUS_BIN to a previous release's bin directory"
fi

# ── 6. a sustained workload ─────────────────────────────────────────
# The thresholds are in PROFILE.md and are deliberately modest: this is a
# laptop, and a threshold nobody can meet on the machine the exercise runs on
# gets relaxed until it means nothing.
if command -v artio-run >/dev/null 2>&1 && [ -d "$state" ]; then
	sustained_start=$(now_ms)
	sustained_ok=yes
	first_ms=0
	last_ms=0
	day=7
	while [ "$day" -le 12 ]; do
		from=$((3800 + (day - 7) * 2000 + 1))
		to=$((3800 + (day - 6) * 2000))
		docker exec qual-source psql -U postgres -d source -c "
			INSERT INTO customers (id, name, email, amount, updated_at)
			SELECT i, 'customer ' || lpad(i::text,6,'0'),
			       'user' || lpad(i::text,6,'0') || '@example.com',
			       (i::numeric/100)+0.01,
			       timestamp '2026-09-$day 00:00:00' + (i * interval '1 second')
			FROM generate_series($from, $to) AS i;" >/dev/null 2>&1
		run_start=$(now_ms)
		if ! artio-run run "$contract" -incremental -state "$state" -bin-dir "$bindir" \
			>>"$out/step6.log" 2>&1; then
			sustained_ok=no
			break
		fi
		last_ms=$(( $(now_ms) - run_start ))
		[ "$first_ms" -eq 0 ] && first_ms=$last_ms
		day=$((day + 1))
	done
	elapsed=$(( ($(now_ms) - sustained_start) / 1000 ))
	rows=$(source_rows "SELECT count(*) FROM customers")
	sustained_want=$(source_rows "SELECT to_char(max(updated_at),'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') FROM customers")
	primary=$(watermark_of http://127.0.0.1:8282)
	mirror=$(watermark_of http://127.0.0.1:8283)
	# The assertion that matters is not the total. It is that the last day did
	# not cost much more than the first: each run's window is the same 2,000
	# rows, so a run that slows as the table grows has stopped being
	# incremental and has started to scale with the destination.
	#
	# A wall-clock ceiling is kept as well, but loosely and for a different
	# purpose — it catches a run that has stopped finishing at all, not one
	# that got slower. Six runs measured 0.8s each on an idle laptop; the
	# ceiling is two orders of magnitude above that on purpose, because a
	# tighter one would be measuring the machine.
	# A run too short to time cannot support a scaling claim, and saying "0%"
	# was worse than saying nothing: the report asserted the sixth day cost
	# nothing and passed on it. The floor is what makes the ratio mean
	# something; below it the step fails rather than inventing a number.
	growth=""
	if [ "$first_ms" -ge 50 ] && [ "$last_ms" -gt 0 ]; then
		growth=$(( last_ms * 100 / first_ms ))
	fi
	if [ "$sustained_ok" != yes ]; then
		record 6 FAIL "sustained workload: 6 consecutive incremental days" \
			"a run did not complete; see $out/step6.log"
	elif [ -z "$primary" ] || [ -z "$mirror" ]; then
		# Two empty watermarks are equal, and the check was only that they
		# matched — so a run where neither destination could be read passed on
		# the strength of both being unreadable. An assertion that a pair of
		# missing measurements satisfies is not an assertion.
		record 6 FAIL "sustained workload: 6 consecutive incremental days" \
			"a destination reported no watermark at all: primary=${primary:-<none>} mirror=${mirror:-<none>}"
	elif [ "$primary" != "$mirror" ]; then
		record 6 FAIL "sustained workload: 6 consecutive incremental days" \
			"the destinations ended at different points: primary=$primary mirror=$mirror"
	elif [ "$primary" != "$sustained_want" ]; then
		# And equal to each other is not the same as correct. Both destinations
		# agreeing on a stale window would satisfy every check above; what says
		# the work arrived is that they reached the source's own high-water
		# mark.
		record 6 FAIL "sustained workload: 6 consecutive incremental days" \
			"the destinations agree at $primary, which is not where the source is ($sustained_want)"
	elif [ "$elapsed" -gt 600 ]; then
		record 6 FAIL "sustained workload: 6 consecutive incremental days" \
			"took ${elapsed}s, over the 600s ceiling"
	elif [ -z "$growth" ]; then
		record 6 FAIL "sustained workload: 6 consecutive incremental days" \
			"the runs were too short to time (first ${first_ms}ms, last ${last_ms}ms); the scaling assertion has no measurement behind it"
	elif [ "$growth" -gt 400 ]; then
		record 6 FAIL "sustained workload: 6 consecutive incremental days" \
			"the sixth day cost ${growth}% of the first for the same 2000-row window; the run is scaling with the destination table, not with its window"
	else
		record 6 PASS "sustained workload: 6 consecutive incremental days" \
			"$rows source rows, 12000 loaded in ${elapsed}s; the sixth day cost ${growth}% of the first for the same window; both destinations at the source's own $primary"
	fi
else
	record 6 "NOT RUN" "sustained workload: 6 consecutive incremental days" \
		"needs step 2"
fi

# ── 8. the same pipeline on Kubernetes ──────────────────────────────
# Numbered after the seven the exercise was asked for, because it answers a
# different question: not whether the platform works, but whether it is the
# same platform on a cluster. The image is the one docs/install.sh builds, the
# contract differs only in the hostnames it reaches, and the assertions are the
# ones step 2 makes.
#
# The cluster is assumed, not created. Provisioning one is infrastructure and
# belongs to whoever runs the platform — the application has never made its own
# cluster and a qualification that quietly did so would be qualifying something
# nobody deploys. An earlier version of this step created a kind cluster,
# loaded the image into it and made the namespace; all three are now in
# k8s/README.md as what to have ready, and their absence is reported rather
# than repaired.
#
# So the step checks its preconditions and says which one is missing. "No
# cluster" is NOT RUN, because the exercise was not given one; a cluster that
# is there but cannot run the Job is a FAIL, because that is the platform's
# problem.
if ! command -v kubectl >/dev/null 2>&1; then
	record 8 "NOT RUN" "the same pipeline on Kubernetes" \
		"kubectl is not installed"
elif ! kubectl --context "$KCTX" version >/dev/null 2>&1; then
	record 8 "NOT RUN" "the same pipeline on Kubernetes" \
		"no cluster at context $KCTX; the exercise does not provision one — see qualification/k8s/README.md"
elif ! kubectl --context "$KCTX" get ns qualification >/dev/null 2>&1; then
	record 8 "NOT RUN" "the same pipeline on Kubernetes" \
		"namespace 'qualification' does not exist on $KCTX; see qualification/k8s/README.md"
else
	kubectl --context "$KCTX" -n qualification delete job qual-ingest --ignore-not-found >/dev/null 2>&1
	kubectl --context "$KCTX" -n qualification delete configmap qual-contract --ignore-not-found >/dev/null 2>&1
	kubectl --context "$KCTX" -n qualification create configmap qual-contract \
		--from-file="$root/qualification/fixtures/customers-k8s.yaml" >/dev/null 2>&1
	kubectl --context "$KCTX" apply -f "$root/qualification/k8s/job.yaml" >/dev/null 2>&1
	# If the image is not on the cluster the Job will sit in ImagePullBackOff
	# rather than failing, so the wait below ends in a timeout and the step
	# reports it. Getting the image there is the deployment's job: a registry
	# the cluster can pull from, or a preload for a local one.
	k8s_result=timeout
	i=0
	while [ "$i" -lt 60 ]; do
		st=$(kubectl --context "$KCTX" -n qualification get job qual-ingest \
			-o jsonpath='{.status.succeeded} {.status.failed}' 2>/dev/null)
		case "$st" in
		"1 "*) k8s_result=ok; break ;;
		*" 1") k8s_result=failed; break ;;
		esac
		i=$((i + 1)); sleep 3
	done
	kubectl --context "$KCTX" -n qualification logs job/qual-ingest >"$out/step8.log" 2>&1 || true
	kprimary=$(artio-load watermark -catalog-provider rest -catalog-uri http://127.0.0.1:8282 \
		-table qual.customers_k8s 2>/dev/null | sed -n 2p)
	kmirror=$(artio-load watermark -catalog-provider rest -catalog-uri http://127.0.0.1:8283 \
		-table qual.customers_k8s 2>/dev/null | sed -n 2p)
	if [ "$k8s_result" = ok ] && [ -n "$kprimary" ] && [ "$kprimary" = "$kmirror" ]; then
		record 8 PASS "the same pipeline on Kubernetes" \
			"a Job on kind ran the same image and contract; both catalogs level at $kprimary"
	else
		record 8 FAIL "the same pipeline on Kubernetes" \
			"job=$k8s_result primary=$kprimary mirror=$kmirror; see $out/step8.log"
	fi
fi

# ── 7. a second person and the runbook ──────────────────────────────
# Never automatable, by construction: the thing under test is whether a person
# who did not write the system can resolve a blocked batch from the written
# runbook. A script cannot stand in for that and should not pretend to.
record 7 "NOT RUN" "another person diagnoses a blocked batch from the runbook" \
	"by construction: a script cannot stand in for somebody who did not write the system. docs/RUNBOOK.md is what they read; block a batch by stopping a mirror mid-fan-out and hand it over"

# ── 9. the HANA connector, against a real SAP HANA ──────────────────
#
# The connector's own suite proves it satisfies the published contract against
# a scripted database/sql driver. It cannot prove that HANA behaves as the
# stub does — the wire protocol, the DSN as go-hdb parses it, and HANA's own
# type names all sit past where a stub reaches.
#
# That gap is not theoretical. It hid a defect where go-hdb's DECIMAL, which
# is `type Decimal big.Rat` and therefore has none of big.Rat's methods,
# rendered as "{{false [2469]} {false [2]}}" — every amount in an SAP system
# arriving in the warehouse as Go struct internals, with the whole suite
# green. It was caught by constructing the driver's type by hand on
# suspicion, and the next one of its kind will not be.
# artio-hana is its own public repository now; its live tests are run from
# the release artio-extract requires, so this checks the connector that ships.
hana_ver=$(sed -n 's/^[[:space:]]*github.com\/xogtatech\/artio-hana \(v[^ ]*\).*/\1/p' "$root/artio-extract/go.mod")
hana_dir="$out/artio-hana"
if [ -z "$hana_ver" ] || ! git clone -q --depth 1 --branch "$hana_ver" https://github.com/xogtatech/artio-hana "$hana_dir" 2>/dev/null; then
	record 9 "NOT RUN" "the HANA connector against a real SAP HANA" \
		"could not fetch artio-hana ${hana_ver:-(not in artio-extract/go.mod)} from github.com/xogtatech/artio-hana"
elif ! command -v go >/dev/null 2>&1; then
	record 9 "NOT RUN" "the HANA connector against a real SAP HANA" \
		"go is not installed; the live tests are go tests"
elif [ -z "${ARTIO_HANA_HOST:-}" ] || [ -z "${ARTIO_HANA_USER:-}" ] || [ -z "${ARTIO_HANA_PASSWORD:-}" ]; then
	# The rig can supply one, but only if somebody asked for it: the image is
	# 6.4 GB and the instance wants 8 GB of memory.
	record 9 "NOT RUN" "the HANA connector against a real SAP HANA" \
		"set ARTIO_HANA_HOST, ARTIO_HANA_USER and ARTIO_HANA_PASSWORD, or start one with 'docker compose --profile hana up -d hana' on an amd64 host"
else
	# -v is not for the log's benefit. Without it `go test` prints "ok" for a
	# package whose every test skipped, and the skip check below silently
	# matches nothing — which is how the first version of this step reported
	# PASS for a run with no credentials that tested precisely nothing. The
	# guard above now makes that unreachable; this is the second lock on the
	# same door, because that failure is the one thing this report must never
	# do.
	if (cd "$hana_dir" && go test -v -run TestLive ./... >"$out/step9.log" 2>&1); then
		if grep -q -- "--- SKIP" "$out/step9.log" || ! grep -q -- "--- PASS: TestLive" "$out/step9.log"; then
			record 9 "NOT RUN" "the HANA connector against a real SAP HANA" \
				"the live tests did not actually run against a server; see $out/step9.log"
		else
			record 9 PASS "the HANA connector against a real SAP HANA" \
				"types, NULL, conformance and credential handling, over the wire"
		fi
	elif grep -qiE "io_setup|Function not implemented" "$out/step9.log"; then
		record 9 "NOT RUN" "the HANA connector against a real SAP HANA" \
			"HANA could not start: io_setup(2) is ENOSYS under x86-64 emulation. This needs an amd64 host; see testdata/hana-express/README.md in github.com/xogtatech/artio-hana"
	else
		record 9 FAIL "the HANA connector against a real SAP HANA" \
			"the live tests failed; see $out/step9.log"
	fi
fi

# ── 10 to 14. the card vault and the keyring ─────────────────────────
# A file of card payments and a table of people through Artio Custody and
# Artio Keyring, and then what happens to those two in a year: an outage, both
# lost and restored from a backup, a person erased, the keys changed. A script
# of its own, which writes its lines to the same steps.tsv; it says NOT RUN for
# what it lacks.
part vaults 5 10

# ── 15 to 17. the transformation engine ──────────────────────────────
# Artio ETL on the tables that the steps above landed: a join with bad rows set
# aside, runs that fail, a history. Its own script too, and it compares every
# answer with one that was worked out without it.
part transform 3 15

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
	sh "$root/../artio-etl/ci/environment.sh" 2>/dev/null || echo "(unavailable)"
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
