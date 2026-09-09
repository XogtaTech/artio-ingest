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
	if docker build -q -f "$root/qualification/Dockerfile" -t snook-qual:exercise \
		"$root/.." >/dev/null 2>&1; then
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
	else
		record 1 FAIL "clean install from the published instructions" \
			"the image did not build; docs/install.sh does not work on a bare machine"
	fi
else
	record 1 "NOT RUN" "clean install from the published instructions" \
		"docker is not available; this step needs a machine that has never had the project on it"
fi

# ── 2-6: the steps that need the running platform ───────────────────
# Each names what it needs rather than being absent, so the gap between this
# report and a complete one is a list somebody can work through.
rig="$root/deploy/blogstack/docker-compose.yml"
record 2 "NOT RUN" "representative ETL: protection, incremental, historization, fan-out" \
	"needs the two-catalog rig up ($rig) and a contract for the profile"
record 3 "NOT RUN" "interrupt components and verify recovery" \
	"needs step 2; the recovery logic itself is covered by TestTheRecoveryMatrix in snook-run"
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
