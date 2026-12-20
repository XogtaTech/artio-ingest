#!/bin/sh
# Measure how much headroom sits above the synchronous-replication ceiling.
#
#   nosync-test.sh on|off
#
# MEASUREMENT ONLY. With the gate disabled and synchronous_commit=local, a token
# can be released to a caller before its mapping is durable on the standby. If
# the primary dies in that window the card can never be detokenized and no
# backfill can recover it, because the mapping never existed anywhere else.
# tokenize logs a warning saying exactly this. The slices minted under it are
# thrown away afterwards; it must never be a shipped configuration.
set -eu
mode=$1
# shellcheck disable=SC2034 # measurement harness: kept as the record of the custody address
CU=10.0.0.10

case "$mode" in
remote_write)
	# Permitted by the design: pgstore/replication.go accepts remote_apply,
	# remote_write or on, and requires "remote_write or stronger". It waits for
	# the standby to have written the WAL to its OS, not to have fsynced it, so
	# the ordering rule still holds against a process crash on the standby —
	# only a simultaneous OS-level failure there loses it. The gate stays on.
	echo "== synchronous_commit = remote_write (gate stays enforced)"
	ssh -o ConnectTimeout=20 b3 "docker exec -i custody-primary psql -U postgres -q -v ON_ERROR_STOP=1 <<'SQL'
ALTER SYSTEM SET synchronous_commit = 'remote_write';
SELECT pg_reload_conf();
SQL"
	;;
off)
	echo "== disabling synchronous commit on custody (measurement only)"
	ssh -o ConnectTimeout=20 b3 "docker exec -i custody-primary psql -U postgres -q -v ON_ERROR_STOP=1 <<'SQL'
ALTER SYSTEM SET synchronous_commit = 'local';
SELECT pg_reload_conf();
SQL"
	# Reuse role_custody rather than rebuilding tokenize's command line by hand:
	# the hand-written version needed three levels of quote nesting to pass a
	# DSN and a $(cat) through ssh, and that is how a measurement silently runs
	# the wrong binary flags.
	ssh -o ConnectTimeout=60 b3 'cd /opt/xogta/solo && PARTITIONS=64 TOKENIZE_EXTRA_FLAGS=-dev-allow-unreplicated sh up-multi.sh role-custody 10.0.0.10' 2>&1 | tail -2
	ssh -o ConnectTimeout=20 b3 'echo "   tokenize ready=$(curl -s -o /dev/null -w %{http_code} --max-time 5 http://127.0.0.1:9466/ready)"'
	;;
on)
	echo "== restoring synchronous commit and the replication gate"
	ssh -o ConnectTimeout=20 b3 "docker exec -i custody-primary psql -U postgres -q -v ON_ERROR_STOP=1 <<'SQL'
ALTER SYSTEM SET synchronous_commit = 'on';
SELECT pg_reload_conf();
SQL"
	ssh -o ConnectTimeout=30 b3 'cd /opt/xogta/solo && PARTITIONS=64 sh up-multi.sh role-custody 10.0.0.10' 2>&1 | tail -2
	;;
esac
ssh -o ConnectTimeout=15 b3 "docker exec custody-primary psql -U postgres -qtA -F'=' -c \
  \"SELECT name, setting FROM pg_settings WHERE name IN ('synchronous_commit','synchronous_standby_names')\"" | sed 's/^/   /'
