#!/bin/sh
# Pull everything off the leased boxes before they are destroyed.
#
#   harvest.sh [destination]
#
# The boxes go at the end of the session and nothing on them can be revisited,
# so this errs towards taking too much. It verifies by content rather than by
# exit status: a previous harvest reported success while keeping only the first
# journal increment, and 5.5 hours of runs were nearly lost to it.
set -eu
DEST=${1:-$HOME/Desktop/XogtaTech/estate-lab/results-mint-$(date +%Y%m%d)}
mkdir -p "$DEST"

for h in b1 b2 b3 b4 b5; do
	name=$(ssh -o ConnectTimeout=10 "$h" 'hostname -s' 2>/dev/null || echo "$h")
	d="$DEST/$h-$name"
	mkdir -p "$d"
	echo "== $h ($name)"

	# Results, manifests and the per-run stdout/stderr.
	ssh -o ConnectTimeout=10 "$h" 'test -d /srv/xogta/results && tar cf - -C /srv/xogta results 2>/dev/null' > "$d/results.tar" 2>/dev/null || true
	[ -s "$d/results.tar" ] && echo "   results.tar $(du -h "$d/results.tar" | cut -f1)" || rm -f "$d/results.tar"

	# Container logs, one file each, while the containers still exist.
	for c in $(ssh -o ConnectTimeout=10 "$h" 'docker ps -a --format "{{.Names}}"' 2>/dev/null); do
		ssh -o ConnectTimeout=10 "$h" "docker logs $c 2>&1 | tail -20000" > "$d/docker-$c.log" 2>/dev/null || true
		[ -s "$d/docker-$c.log" ] || rm -f "$d/docker-$c.log"
	done

	# The state a number is only interpretable against.
	ssh -o ConnectTimeout=10 "$h" 'echo "== host"; hostname -s; nproc; free -g | head -2; lsblk -o NAME,SIZE,TYPE,MOUNTPOINT; df -h /srv 2>/dev/null; cat /proc/mdstat 2>/dev/null
	  echo "== docker"; docker ps -a --format "{{.Names}}\t{{.Image}}\t{{.Status}}"' > "$d/host.txt" 2>/dev/null || true

	for pair in custody-primary:tokenization keyring-primary:keyring; do
		c=${pair%%:*}; db=${pair##*:}
		ssh -o ConnectTimeout=10 "$h" "docker exec $c psql -U postgres -qtA -c \"
		  SELECT 'settings'; SELECT name||'='||setting FROM pg_settings WHERE name IN
		    ('max_wal_size','checkpoint_timeout','wal_compression','shared_buffers','synchronous_commit','synchronous_standby_names','full_page_writes');
		  SELECT 'checkpointer'; SELECT num_timed||' timed, '||num_requested||' forced, '||round(write_time/1000)||'s write' FROM pg_stat_checkpointer;
		  SELECT 'size'; SELECT pg_size_pretty(pg_database_size('$db'));
		  SELECT 'replication'; SELECT application_name||' '||state||' '||sync_state FROM pg_stat_replication;\"" \
		  > "$d/pg-$c.txt" 2>/dev/null || true
		[ -s "$d/pg-$c.txt" ] || rm -f "$d/pg-$c.txt"
	done
done

# Verify by content: an empty harvest that exited 0 is the failure mode here.
echo
echo "== harvested to $DEST"
find "$DEST" -type f -size +0 | wc -l | sed 's/^/   non-empty files: /'
du -sh "$DEST" | cut -f1 | sed 's/^/   total: /'
for h in b1 b2 b3 b4 b5; do
	n=$(find "$DEST" -path "*$h-*" -type f -size +0 2>/dev/null | wc -l | tr -d ' ')
	[ "$n" -gt 0 ] && printf '   %-4s %s files\n' "$h" "$n" || printf '   %-4s NOTHING HARVESTED\n' "$h"
done
