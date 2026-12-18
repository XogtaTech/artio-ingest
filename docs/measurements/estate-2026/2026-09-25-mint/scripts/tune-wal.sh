#!/bin/sh
# Stop the mint path from checkpointing itself to death.
#
#   tune-wal.sh <container> [max_wal_size] [checkpoint_timeout] [wal_compression]
#
# Measured on custody during a 10M-row premint, before this was applied:
#
#     num_timed          3          checkpoints on the 5-minute timer
#     num_requested    128          checkpoints forced by hitting max_wal_size
#     wal written     64 GB         for a database of 3.2 GB
#     write_time      838 s
#     top wait events  LWLock:WALInsert (46), LWLock:BufferContent (31)
#
# A checkpoint every ~20 seconds means full_page_writes keeps re-emitting whole
# 8 kB page images into WAL, which is where 20x amplification comes from, and
# the resulting WAL volume is what the WALInsert lock is queueing for.
#
# max_wal_size is a ceiling on WAL kept between checkpoints, not an allocation,
# so raising it costs disk only when the workload actually writes that much.
# These boxes have 3.5 T under /srv, and the custody database is 3 GB.
set -eu
c=$1
max=${2:-64GB}
timeout=${3:-30min}
compress=${4:-on}

# -i, or docker exec does not forward stdin and the heredoc never reaches
# psql: the settings silently stay stock and the run looks like it worked.
docker exec -i "$c" psql -U postgres -q -v ON_ERROR_STOP=1 <<SQL
ALTER SYSTEM SET max_wal_size = '$max';
ALTER SYSTEM SET checkpoint_timeout = '$timeout';
ALTER SYSTEM SET checkpoint_completion_target = 0.9;
-- The CPU this costs is free here: both vault boxes measured 87-99% idle
-- while the WAL was the thing under contention.
ALTER SYSTEM SET wal_compression = '$compress';
SELECT pg_reload_conf();
SQL
docker exec "$c" psql -U postgres -qtA -F'=' -c \
  "SELECT name, setting FROM pg_settings WHERE name IN ('max_wal_size','checkpoint_timeout','wal_compression','checkpoint_completion_target')"
# Reset so the next run's checkpoint counts describe only that run.
docker exec "$c" psql -U postgres -qtAc "SELECT pg_stat_reset_shared('checkpointer')" >/dev/null 2>&1 || true
echo "  $c tuned; checkpointer stats reset"
