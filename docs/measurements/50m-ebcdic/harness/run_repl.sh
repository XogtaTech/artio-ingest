#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# Where does the synchronous commit actually wait?
#
# DR is not negotiable: a token handed to a file before its assignment is
# durable off this box is an orphan waiting for a failover. So the question is
# not whether to wait, it is which wait is being paid.
#
#   write_lag   standby received it and wrote to its OS
#   flush_lag   standby fsynced it -- this is the one that makes a failover safe
#   replay_lag  standby replayed it so its own queries can see it
#
# synchronous_commit = remote_apply pays all three. Nothing reads the standby,
# so the third is being paid for nothing -- if replay_lag dominates, that is
# where the stall lives.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp
export SNOOK_FPE_KEY=${SNOOK_FPE_KEY:?hex FF1 key, 32/48/64 chars}
export SNOOK_VAULT_URI=http://localhost:18081
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=${SNOOK_VAULT_AUTH:?vault credential}
BOTH='[{"name":"card_number","class":"pci","mode":"vault-token"},{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
log() { print -r -- "[$(date +%H:%M:%S)] $*" }

# Half these cards are new, so half the batches mint and half resolve.
./gen/gen -rows 2000000 -cards 2000000 -data rp.dat > /dev/null 2>&1
log "generated 2M rows, 1M of them new cards"

# Sample the lags while it runs.
( while true; do
    docker exec tok-pg psql -U postgres -tA -F',' -c \
      "SELECT extract(epoch from now()),
              coalesce(extract(epoch from write_lag),0),
              coalesce(extract(epoch from flush_lag),0),
              coalesce(extract(epoch from replay_lag),0),
              coalesce(pg_wal_lsn_diff(sent_lsn, replay_lsn),0)
       FROM pg_stat_replication WHERE application_name='standby1';" 2>/dev/null
    sleep 0.5
  done ) > repl_samples.csv &
SAMPLER=$!

rm -rf rp_out; mkdir -p rp_out
/usr/bin/time -l ./snook-extract unload -copybook cust.cpy -data rp.dat \
  -out rp_out/f.parquet -manifest rp.mf.json -table b.t \
  -decode-workers 8 -shard-bytes 134217728 -tokenize "$BOTH" \
  > rp.out 2> rp.time
kill $SAMPLER 2>/dev/null

log "run: $(grep real rp.time | tr -s ' ' | sed 's/^ *//')"
cat rp.out | tail -2

python3 - <<'PY'
import csv
rows=[]
for r in csv.reader(open('/home/artio/.claude/jobs/886f1786/tmp/repl_samples.csv')):
    if len(r)!=5: continue
    try: rows.append([float(x) for x in r])
    except ValueError: pass
if not rows:
    print("no samples"); raise SystemExit
def stat(i,name):
    v=sorted(x[i] for x in rows)
    n=len(v)
    print(f"  {name:<12} max {v[-1]*1000:8.1f} ms   p95 {v[int(n*.95)-1]*1000:8.1f} ms   median {v[n//2]*1000:8.1f} ms")
print(f"samples: {len(rows)}")
stat(1,"write_lag"); stat(2,"flush_lag"); stat(3,"replay_lag")
b=sorted(x[4] for x in rows)
print(f"  replay bytes behind: max {b[-1]/1048576:.1f} MiB   median {b[len(b)//2]/1048576:.1f} MiB")
PY

rm -rf rp_out rp.dat
log "DONE"
