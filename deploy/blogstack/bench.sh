#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# Run a command and record wall clock, CPU time, parallelism, peak RSS and the
# configured worker count in one TSV row.
#
# Parallelism (cpu/wall) is the column that matters: wall clock alone cannot
# separate a faster run from a machine that was less busy, and it is the only
# way to see that a run configured for 8 workers actually used them.
#
# Measure the BINARY, never a wrapper script. /usr/bin/time -l reports the peak
# RSS of its direct child only, so timing `./run-something.sh` reports the
# shell's footprint — about 1 MB — and silently understates the real one by two
# orders of magnitude. Where the run needs environment, prefix `env VAR=...`,
# which execs the binary in the same process and keeps the measurement honest.
#
#   ./bench.sh <label> <workers> -- <command...>
set -u
label=$1; workers=$2; shift 3   # drop the --
out=bench.tsv
[[ -f $out ]] || printf "%s
" "label	workers	wall_s	cpu_s	parallelism	peak_rss_mb	cores	ram_gb" > $out

tmp=$(mktemp)
/usr/bin/time -l "$@" > /dev/null 2> $tmp
rc=$?

# A failed run must not become a row.
#
# This discarded stderr and recorded whatever /usr/bin/time reported, so a run
# that died two seconds in on a vault rejection was written to the table as a
# 2.85s result for a 4.9GB file — a number that is not slow enough to look
# wrong, in a table nobody re-derives.
if [[ $rc -ne 0 ]]; then
  printf "%s\n" "$label: FAILED (exit $rc) — not recorded" >&2
  grep -v -E "^ *[0-9.]+ +(real|[a-z ]+)$|^ *[0-9]+ +[a-z]" $tmp | head -20 >&2
  rm -f $tmp
  exit $rc
fi

wall=$(grep -E "^ *[0-9.]+ real" $tmp | awk '{print $1}')
usr=$(grep -E "^ *[0-9.]+ real" $tmp | awk '{print $3}')
sys=$(grep -E "^ *[0-9.]+ real" $tmp | awk '{print $5}')
rss=$(grep "peak memory footprint" $tmp | awk '{print $1}')
cpu=$(echo "$usr + $sys" | bc)
par=$(echo "scale=2; $cpu / $wall" | bc 2>/dev/null || echo "-")
rssmb=$(echo "scale=0; $rss / 1048576" | bc 2>/dev/null || echo "-")
cores=$(sysctl -n hw.ncpu)
ram=$(( $(sysctl -n hw.memsize) / 1073741824 ))

printf "%s
" "$label	$workers	$wall	$cpu	${par}x	$rssmb	$cores	$ram" >> $out
printf "%s
" "$label: wall ${wall}s  cpu ${cpu}s  par ${par}x  peak ${rssmb} MB  (${workers} workers / $cores cores)"
rm -f $tmp
exit $rc
