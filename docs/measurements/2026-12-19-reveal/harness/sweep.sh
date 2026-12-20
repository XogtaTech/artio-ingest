#!/bin/sh
# One reveal run per line of stdin: "<label> <mode> [VAR=value ...]", against
# table $1 on the target, through estate.sh reveal. "upstream B C" lines call
# estate.sh reveal-upstream first. Results append to estate-results/reveal/summary.tsv.
cd "${ESTATE_DIR:-.}" || exit 1
t=${1:?table}
while read -r label mode rest; do
	[ -n "$label" ] || continue
	case $label in \#*) continue ;; esac
	if [ "$label" = upstream ]; then
		sh estate.sh reveal-upstream "$mode" "$rest" </dev/null
		continue
	fi
	echo "== $(date -u +%T) $label $mode $rest"
	env $rest sh estate.sh reveal tgt "$t" "$label" "$mode" </dev/null 2>&1 |
		grep -E "^  (rows_per_s|values_per_s|seconds|client_cpu_s|gateway_cores|vaultsvc_cores|keyringd_cores|postgres_cores|custody_p|keyring_p|reconciled|status|upstream)|error" |
		tr -s " " | paste -sd" " -
done
