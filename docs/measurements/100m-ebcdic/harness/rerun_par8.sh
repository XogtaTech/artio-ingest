#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# Re-run the eight-worker arm against the 1,000,000-distinct-card file.
#
# Card cardinality does not touch the decode path — FF1 here is applied to ssn
# and phone — so this is a confirmation run rather than a new measurement, and
# a second clean reading of the same configuration is worth having either way.
set -u
cd /home/artio/.claude/jobs/886f1786/tmp

# Wait for the generator, by size rather than by clock.
while [[ "$(stat -f%z big100.dat)" != "48900000000" ]]; do sleep 15; done
print -r -- "[$(date +%H:%M:%S)] input complete: $(stat -f%z big100.dat) bytes"

export SNOOK_FPE_KEY=$(openssl rand -hex 16)
FPE='[{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},{"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'

rm -rf out_1m; mkdir -p out_1m
print -r -- "[$(date +%H:%M:%S)] === par8 on 1M distinct cards ==="
/usr/bin/time -l ./snook-extract-new unload \
    -copybook cust100.cpy -data big100.dat \
    -out out_1m/part.parquet -manifest article/par8-1m.manifest.json \
    -table bench.card_txn_100m -decode-workers 8 -tokenize "$FPE" \
    > article/par8-1m.out 2> article/par8-1m.time

cat article/par8-1m.out
grep -E "real|user|sys|maximum resident" article/par8-1m.time | head -4
du -sm out_1m | awk '{print "output MiB:", $1}'
rm -rf out_1m
print -r -- "[$(date +%H:%M:%S)] DONE"
