#!/bin/sh
# What the WAL did during one arm. Run on the operator's machine.
#   wal-report.sh <arm-label>
set -eu
label=${1:-arm}
for pair in "b3:custody-primary:tokenization" "b2:keyring-primary:keyring"; do
	h=${pair%%:*}; rest=${pair#*:}; c=${rest%%:*}; db=${rest##*:}
	ssh -o ConnectTimeout=10 "$h" "docker exec $c psql -U postgres -qtA -F'|' -c \
	  \"SELECT '$label', '$db', num_timed, num_requested, round(write_time/1000) AS write_s,
	           pg_size_pretty(pg_database_size('$db')) AS db_size
	      FROM pg_stat_checkpointer\"" |
	awk -F'|' '{printf "  %-12s %-13s timed=%-4s forced=%-5s ckpt_write=%-5ss db=%s\n", $1,$2,$3,$4,$5,$6}'
done
# Replication lag: under synchronous_commit=on the standby's flush is on the
# critical path of every commit, so a persistent gap is a gate, not a detail.
for pair in "b3:custody-primary" "b2:keyring-primary"; do
	h=${pair%%:*}; c=${pair##*:}
	ssh -o ConnectTimeout=10 "$h" "docker exec $c psql -U postgres -qtA -F'|' -c \
	  \"SELECT application_name, pg_size_pretty(pg_current_wal_lsn()-flush_lsn), pg_size_pretty(pg_current_wal_lsn()-replay_lsn) FROM pg_stat_replication\"" |
	awk -F'|' -v c="$c" '{printf "  %-26s flush_lag=%-10s replay_lag=%s\n", c, $2, $3}'
done
