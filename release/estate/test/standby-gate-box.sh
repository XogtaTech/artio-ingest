#!/bin/sh
# The inside of standby-gate-test.sh: the gate of a standby, under a real systemd.
# shellcheck disable=SC2154 # what it sets
. /test/vault-box.sh
D=/var/lib/postgresql/$PG_VERSION P=/srv/pg/postgresql/$PG_VERSION
RUN=/run/xogta-gate UNIT=xogta-standby-gate@keyring_standby
real() { /usr/bin/systemctl "$@"; }
must() { "$@" || { bad "$*"; journalctl -u 'xogta-standby-gate@*' -n 25 -o cat --no-pager; tail -n 15 /var/log/postgresql/*standby.log; exit 1; }; }
here() { su postgres -c "PGOPTIONS='-c synchronous_commit=local' psql -p ${2:-5432} -d keyring -qtAc \"$1\"" 2>/dev/null; }
state() { cat "$RUN/keyring_standby.state" 2>/dev/null; }
# shellcheck disable=SC2120 # within passes the port on
follows() { [ "$(q "${1:-5433}" 'SELECT status FROM pg_stat_wal_receiver')" = streaming ]; }
# shellcheck disable=SC2120 # the same
synced() { [ "$(q "${1:-5432}" "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'")" = 1 ]; }
# within <seconds> <command>...: until it is so; took is how long that was.
within() {
	w_most=$1 w_from=$(date +%s%N); shift
	until "$@"; do
		took=$((($(date +%s%N) - w_from) / 1000000))
		[ "$took" -lt $((w_most * 1000)) ] || return 1
		sleep 0.1
	done
	took=$((($(date +%s%N) - w_from) / 1000000))
}
says() { state | grep -q "$1"; }
no_password() { [ -z "$(find $RUN -name '*pass*' 2>/dev/null)" ]; }
facts() { (. $E/lib.sh; . /etc/xogta/estate.conf; pg_facts "$1") 2>/dev/null; }
crash() { (. $E/lib.sh; . /etc/xogta/estate.conf; pg_stop_now "$1"); }
up() { real start "postgresql@$PG_VERSION-$1"; }
# boot: as after the power was cut on both hosts: nothing runs, /run is empty.
cut_power() { real stop $UNIT xogta-standby-gate@keyring; crash keyring; crash keyring_standby; rm -f $RUN/*.state; find $RUN -mindepth 1 -delete; }
boot() { real start --no-block $UNIT xogta-standby-gate@keyring "postgresql@$PG_VERSION-keyring" "postgresql@$PG_VERSION-keyring_standby"; }

echo "-- switched on by an install"
fresh
grep -q "the gate of keyring_standby is on" /tmp/out && within 10 follows && ok "an install switches it on, and the standby follows" || { bad "switching it on"; state; }
auto=$P/keyring_standby/postgresql.auto.conf
grep -q "passfile=$RUN/keyring_standby/pass" $auto && ! grep -q "password=" $auto && ok "the standby's settings hold no password" || bad "the standby's settings: $(grep primary_conninfo $auto)"
within 5 no_password && ok "and none is in /run once it is connected" || bad "a password is in $RUN"
[ "$(stat -c '%a %U' /etc/xogta/gate-keyring_standby.pass)" = "600 root" ] && ok "the one the gate asks with is root's alone" || bad "gate-keyring_standby.pass: $(stat -c '%a %U' /etc/xogta/gate-keyring_standby.pass)"

echo "-- a connection that ends"
q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null; sleep 0.3
within 15 follows && ok "is made again (after $took ms)" || bad "it does not connect again: $(state)"
pg_ctlcluster $PG_VERSION keyring restart; within 20 synced && ok "and after a restart of the primary (synchronous after $took ms)" || bad "after a restart: $(state)"
# The file is there for a moment, for postgres alone.
seen=""; q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null
for _ in $(seq 1 400); do f=$(stat -c '%a %U' $RUN/keyring_standby/pass 2>/dev/null) && { seen=$f; break; }; sleep 0.02; done
[ -z "$seen" ] || [ "$seen" = "600 postgres" ] && ok "while the password is there, postgres alone can read it (${seen:-too short to be seen})" || bad "the password in /run is $seen"
[ "$(stat -c '%a %U' $RUN/keyring_standby)" = "700 postgres" ] || bad "its directory is $(stat -c '%a %U' $RUN/keyring_standby)"

sleep 2; since=$(date '+%Y-%m-%d %H:%M:%S'); sleep 10
n=$(journalctl -t su --since "$since" 2>/dev/null | grep -c "session opened"); [ "$n" = 0 ] && ok "while it is connected the unit writes nothing to the log of logins" || { journalctl -t su --since "$since" >/tmp/out; bad "$n logins in ten seconds"; }
# How long it was closed, and for what, is in its journal: when it asks, when it compares, and how much it fetched.
sleep 2; since=$(date '+%Y-%m-%d %H:%M:%S'); q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null; sleep 0.3; within 20 synced; sleep 1
said=$(journalctl -u $UNIT --since "$since" -o cat --no-pager | sed 's/[0-9A-F]*\/[0-9A-F]*/X/; s/ [1-9][0-9]* bytes/ N bytes/; s/^keyring_standby: //' | paste -sd'|' -)
case $said in "not connected; the primary is asked|the primary answered; its log up to X is compared|compared, N bytes were fetched|open: the primary has all that this standby has|open: it is connected"* ) ok "its journal has when it began to look, what it fetched, and when it opened" ;; * ) bad "the journal: $said" ;; esac

echo "-- much log since the last checkpoint"
fresh; within 20 synced; for p in 5432 5433; do q $p "ALTER SYSTEM SET max_wal_size = '64GB'"; q $p "ALTER SYSTEM SET checkpoint_timeout = '1d'"; q $p 'SELECT pg_reload_conf()' >/dev/null; done; q 5432 CHECKPOINT
here "SELECT count(pg_logical_emit_message(false, '', repeat(md5(i::text), 32768))) FROM generate_series(1, ${BIG_MB:-3000}) i" >/dev/null; within 300 synced || bad "the pair with much log"
gb=$(q 5433 "SELECT pg_size_pretty(pg_last_wal_replay_lsn() - redo_lsn) FROM pg_control_checkpoint()")
all=""; for _ in 1 2 3 4 5; do q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null; sleep 0.3; within 30 synced || bad "with $gb of log: $(state)"; all="$all $took"; [ "$took" -lt 5000 ] || bad "with $gb of log it took $took ms"; done
ok "$gb since the last checkpoint: connected again after$all ms"

echo "-- the unit killed, at any moment"
for i in $(seq 1 12); do
	q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null
	if [ $((i % 2)) = 0 ]; then for _ in $(seq 1 300); do [ ! -e $RUN/keyring_standby/pass ] || break; sleep 0.01; done; else sleep "0.$((i * 7 % 10))"; fi
	real kill -s KILL $UNIT; sleep 0.3
	real is-active --quiet $UNIT || no_password || { bad "killed in round $i, it left a password in /run"; break; }
	within 20 follows || { bad "killed in round $i, the standby does not come back: $(state)"; break; }
done
[ "$i" = 12 ] && within 5 no_password && ok "twelve times: no password stays, and the standby comes back" || bad "the unit killed"
real stop $UNIT; sleep 2; follows && ok "a stream that is up does not need it" || bad "the stream ended with the unit"
estate verify; grep -q "THE UNIT OF ITS GATE DOES NOT RUN.*systemctl start $UNIT" /tmp/out && ok "and verify says that it does not run" || bad "verify of a gate without its unit"
real start $UNIT

echo "-- both hosts boot together"
all=""; for _ in 1 2 3 4 5; do cut_power; boot; within 60 synced || { bad "the pair after a boot: $(state)"; break; }; all="$all $took"; done
ok "synchronous after$all ms, with the gate"
# The same without: the setting as it was before.
real stop $UNIT; mv /etc/xogta/gate-keyring_standby.on /tmp/on; cp -p $auto /tmp/auto.conf
sed -i "s#passfile=$RUN/keyring_standby/pass#password=pw#" $auto
all=""; for _ in 1 2 3 4 5; do crash keyring; crash keyring_standby; real start --no-block "postgresql@$PG_VERSION-keyring" "postgresql@$PG_VERSION-keyring_standby"; within 60 synced || bad "without the gate"; all="$all $took"; done
ok "and after$all ms without it"
crash keyring_standby; cp -p /tmp/auto.conf $auto; mv /tmp/on /etc/xogta/gate-keyring_standby.on; up keyring_standby; real start $UNIT; within 30 synced || bad "the gate back on: $(state)"

echo "-- the primary's host from an older image, and the standby runs"
# image <mb>: the standby has 100 rows, and about that much log, that the image lacks.
image() {
	# Without autovacuum: what it commits there on its own makes the two histories one that a
	# person decides about, which is the last case.
	fresh; within 20 synced; q 5432 'ALTER SYSTEM SET autovacuum = off'; q 5432 'SELECT pg_reload_conf()' >/dev/null; sleep 1; pg_ctlcluster $PG_VERSION keyring stop; rm -rf /tmp/older; cp -a $P/keyring /tmp/older; pg_ctlcluster $PG_VERSION keyring start; within 30 synced || bad "the pair before the image is used"
	for _ in $(seq 1 "$1"); do q 5432 "SELECT pg_logical_emit_message(false, '', repeat('x', 1000000))" >/dev/null; done
	q 5432 'INSERT INTO subject SELECT generate_series(101, 200)'; w_rows() { [ "$(rows 5433)" = 200 ]; }; within 20 w_rows || bad "the rows on the standby"
	crash keyring; mv $P/keyring "/tmp/lost.$(date +%s)"; cp -a /tmp/older $P/keyring; up keyring
}
for mb in 0 70; do
	image $mb; sleep 40
	follows && bad "$mb MB behind: the standby follows the older primary" || {
		facts keyring_standby >/tmp/facts; grep -qx log=ok /tmp/facts && says "closed: the primary is behind this standby" && ok "$mb MB behind: 40 s later the standby is not connected, and its log is whole" || bad "$mb MB behind: $(state); $(xargs </tmp/facts)"; }
	estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 200/200 ] && ok "  and promote has every row" || bad "  promote, $mb MB behind: rows $(rows 5432)/$(rows 5433)"
done
image 0; here 'INSERT INTO subject SELECT generate_series(301, 320)'; here 'CREATE TABLE more AS SELECT generate_series(1, 20000)' >/dev/null; sleep 20
follows && bad "past it: the standby follows another history" || { facts keyring_standby >/tmp/facts; grep -qx log=ok /tmp/facts && says "gone separate ways" && ok "that primary past it, with rows of its own: the same, and both sides' rows are there" || bad "past it: $(state)"; }

echo "-- what else closes it, and that it opens again by itself"
fresh; within 20 synced
here "ALTER ROLE replicator PASSWORD 'another'" >/dev/null; q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null
within 15 says "refuses its password" && ok "another password: it says so" || bad "another password: $(state)"
estate verify; grep -q "Its gate is closed: the primary refuses its password" /tmp/out && ok "  and so does verify" || bad "verify with another password"
sleep 20; here "ALTER ROLE replicator PASSWORD 'pw'" >/dev/null; within 15 synced && ok "  put right after a while, it connects within $took ms" || bad "after the password: $(state)"
cp -p $D/keyring/server.crt /tmp/crt; cp -p $D/keyring/server.key /tmp/key
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=x -keyout /tmp/k2 -out /tmp/c2 2>/dev/null; cat /tmp/c2 >$D/keyring/server.crt; cat /tmp/k2 >$D/keyring/server.key
pg_ctlcluster $PG_VERSION keyring reload; sleep 1; q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null
within 15 says "certificate is refused" && ok "another certificate: it says so" || bad "another certificate: $(state)"
cat /tmp/crt >$D/keyring/server.crt; cat /tmp/key >$D/keyring/server.key; pg_ctlcluster $PG_VERSION keyring reload; within 15 synced && ok "  and connects once it is right" || bad "after the certificate: $(state)"

inode=$(stat -c %i $P/keyring_standby)
here "ALTER ROLE replicator PASSWORD 'new'" >/dev/null; sed -i 's/^KEYRING_REPL_PASS=.*/KEYRING_REPL_PASS=new/' /etc/xogta/secrets.env; q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null
within 15 says "refuses its password"; estate rejoin keyring && within 15 synced && [ "$(stat -c %i $P/keyring_standby)" = "$inode" ] && ok "a password that was changed on both hosts: rejoin gives it to the standby, and copies nothing" || bad "rejoin after another password: $(state)"
here "ALTER ROLE replicator PASSWORD 'pw'" >/dev/null; sed -i 's/^KEYRING_REPL_PASS=.*/KEYRING_REPL_PASS=pw/' /etc/xogta/secrets.env; q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null; sleep 2; estate rejoin keyring; within 15 synced || bad "the password back: $(state)"
# One that takes no connection for long: by its files.
hba=/etc/postgresql/$PG_VERSION/keyring_standby/pg_hba.conf; cp -p $hba /tmp/hba; { echo 'local all all reject'; cat /tmp/hba; } >$hba; su postgres -c "psql -p 5433 -Atqc 'SELECT pg_reload_conf()'" >/dev/null; sleep 1
q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null; within 90 synced && ok "a standby that takes no connection is let in by its files, after $took ms" || bad "a standby that takes no connection: $(state)"
cat /tmp/hba >$hba; pg_ctlcluster $PG_VERSION keyring_standby reload; within 30 synced || bad "it takes connections again: $(state)"
# No room for the primary's log.
mkdir -p /etc/systemd/system/$UNIT.service.d /small; mount -t tmpfs -o size=4m none /small 2>/dev/null
printf '[Service]\nEnvironment=PG_PRIVATE_IN=/small\n' >/etc/systemd/system/$UNIT.service.d/t.conf; real daemon-reload; real restart $UNIT; sleep 2
q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null
within 20 says "/small on this host is full" && ok "no room for the primary's log: it says so" || bad "no room for the primary's log: $(state)"
rm /etc/systemd/system/$UNIT.service.d/t.conf; real daemon-reload; real restart $UNIT; within 20 synced || bad "after there is room: $(state)"
# A password that Postgres takes from its environment goes around the gate.
env=/etc/postgresql/$PG_VERSION/keyring_standby/environment; cp -p $env /tmp/env; echo "PGPASSWORD = 'pw'" >>$env
q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null
within 15 says "NOT IN EFFECT: $env sets PGPASSWORD" && estate verify; grep -q "Its gate is NOT IN EFFECT" /tmp/out && ok "a PGPASSWORD in the cluster's environment: it does not open, and verify says why" || bad "PGPASSWORD in the environment: $(state)"
cat /tmp/env >$env; within 30 synced || bad "without PGPASSWORD: $(state)"

echo "-- the replication password, and pieces of the primary's log"
private() { find /run -maxdepth 1 -name 'xogta-standby.*' | grep -c .; }
in_tmp() { grep -ls ':replication:replicator:' /tmp/tmp.* 2>/dev/null; find /tmp -path '/tmp/tmp.*' -name '0000000*' 2>/dev/null; }
# What an install of 1.0.0.106 left that was ended, and what is somebody else's.
su postgres -c 'echo h:1:replication:replicator:pw >/tmp/tmp.passpasspa; mkdir /tmp/tmp.walwalwalw /tmp/tmp.anotheroth; echo x >/tmp/tmp.walwalwalw/000000010000000000000007; echo x >/tmp/tmp.anotheroth/000000010000000000000007; echo x >/tmp/tmp.anotheroth/mine; echo x >/tmp/tmp.somefileof'
echo h:1:replication:replicator:pw >/tmp/tmp.rootrootro; mkdir /run/xogta-standby.999999999
estate install && [ ! -e /tmp/tmp.passpasspa ] && [ ! -e /tmp/tmp.walwalwalw ] && [ ! -e /run/xogta-standby.999999999 ] && ok "what an earlier install left of them goes" || bad "what an earlier install left: $(ls -d /tmp/tmp.* /run/xogta-standby.*)"
[ -e /tmp/tmp.anotheroth/mine ] && [ -e /tmp/tmp.somefileof ] && [ -e /tmp/tmp.rootrootro ] && ok "  and nothing else" || bad "it removed what is not its own: $(ls -d /tmp/tmp.*)"
rm -rf /tmp/tmp.anotheroth /tmp/tmp.somefileof /tmp/tmp.rootrootro; within 20 synced; within 5 eval '[ "$(private)" = 0 ]' && ok "  and this one leaves none" || bad "left in /run: $(ls -d /run/xogta-standby.*)"
# The operator's connection goes while it waits for the primary.
real stop $UNIT; pg_ctlcluster $PG_VERSION keyring stop
(FAKE_HOST=127.0.0.3 PG_BASEBACKUP_TRIES=60 sh /tmp/standby.sh 2>&1; echo $? >/tmp/ended) | grep -m 1 "waiting for" >/tmp/out & within 60 eval '[ "$(private)" = 1 ]' || bad "the test: the role does not wait: $(cat /tmp/out)"
[ -z "$(in_tmp)" ] && [ "$(find /run/xogta-standby.*/pass.?????? ! -perm 600 | grep -c .)" = 0 ] && ok "while it waits, the password is in memory and for postgres alone" || bad "the password: $(in_tmp) $(ls -la /run/xogta-standby.*)"
within 60 test -e /tmp/ended && [ "$(private)" = 0 ] && ok "  and goes when the install is ended from the other end" || bad "an install that was ended: $(ls -d /run/xogta-standby.*)"
wait; rm -f /tmp/ended; pg_ctlcluster $PG_VERSION keyring start; real start $UNIT; within 60 synced || bad "the pair after that: $(state)"

echo "-- the standby's own part of an install, beside a vault that takes people"
since_when() { sed -n 1p $P/keyring_standby/postmaster.pid; }
was=$(since_when); cut=$(q 5433 'SELECT pid FROM pg_stat_wal_receiver')
ONLY=kr-sb estate install && [ "$(since_when)" = "$was" ] && [ "$(q 5433 'SELECT pid FROM pg_stat_wal_receiver')" = "$cut" ] && ok "with nothing new for its Postgres that is not started again, and its stream goes on" || bad "an install of the standby's host cut its stream: postmaster $was, now $(since_when)"
echo 'track_activity_query_size = 2048' >/etc/postgresql/$PG_VERSION/keyring_standby/conf.d/90-later.conf
ONLY=kr-sb estate install && [ "$(since_when)" != "$was" ] && [ "$(q 5433 'SHOW track_activity_query_size')" = 2kB ] && ok "  and with a setting that is taken at a start alone it is" || bad "a setting that needs a start: postmaster $was, now $(since_when), $(q 5433 'SHOW track_activity_query_size')"
later=/etc/postgresql/$PG_VERSION/keyring_standby/conf.d/90-later.conf
# The same of the primary: whatever is asked of it ends when it is started again, and custody's tokenize with it.
of_primary() { sed -n 1p $P/keyring/postmaster.pid; }
p_was=$(of_primary); ONLY=kr estate install && [ "$(of_primary)" = "$p_was" ] && ok "  nor is the primary's when nothing is new for it" || bad "the primary was started again: $p_was, now $(of_primary)"
echo 'track_activity_query_size = 2048' >/etc/postgresql/$PG_VERSION/keyring/conf.d/90-later.conf
ONLY=kr estate install && [ "$(of_primary)" != "$p_was" ] && [ "$(q 5432 'SHOW track_activity_query_size')" = 2kB ] && within 30 synced && ok "  but it is for a setting that needs that" || bad "a setting of the primary's that needs a start: $p_was, now $(of_primary), $(q 5432 'SHOW track_activity_query_size')"
p_was=$(of_primary); echo 'work_mem = many' >/etc/postgresql/$PG_VERSION/keyring/conf.d/90-later.conf; ONLY=kr estate install && bad "an install says that all is well with settings that the primary refuses" || { grep -q "keyring refuses its settings.*90-later.conf line 1: work_mem" /tmp/out && [ "$(of_primary)" = "$p_was" ] && synced && ok "  and one that it refuses ends the install, and the vault goes on" || bad "settings that the primary refuses: $p_was, now $(of_primary)"; }
hba=/etc/postgresql/$PG_VERSION/keyring/pg_hba.conf; rm /etc/postgresql/$PG_VERSION/keyring/conf.d/90-later.conf; cp -p $hba /tmp/hba; echo 'host all all nowhere-at-all/99 trust' >>$hba; ONLY=kr estate install && bad "an install says that all is well with rules that the primary does not start with" || { grep -q "keyring refuses its settings.*$hba line [0-9]*: " /tmp/out && [ "$(of_primary)" = "$p_was" ] && synced && ok "  nor one with a rule that it does not understand" || bad "a rule that the primary does not understand: $p_was, now $(of_primary)"; }
cat /tmp/hba >$hba; ONLY=kr estate install && within 30 synced && [ "$(q 5432 'SHOW track_activity_query_size')" = 1kB ] || bad "the primary after that"; p_was=$(of_primary)
# A new certificate of the estate's: a reload is enough, and whoever connects from then on has it.
serves() { openssl s_client -starttls postgres -connect 127.0.0.2:5432 </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256; }
(cd /etc/xogta/tls && openssl req -newkey rsa:2048 -nodes -subj /CN=h -keyout host.key -out h.csr && openssl x509 -req -in h.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -extfile x -out host.crt) 2>/dev/null; new=$(openssl x509 -noout -fingerprint -sha256 -in /etc/xogta/tls/host.crt); had=$(serves)
ONLY=kr estate install && [ -n "$had" ] && [ "$had" != "$new" ] && [ "$(serves)" = "$new" ] && [ "$(of_primary)" = "$p_was" ] && synced && ok "  a new certificate is served without a start" || bad "a new certificate: it served $had, serves $(serves), and is to serve $new; $p_was, now $(of_primary)"
rm $later; up_again() { within 30 synced || bad "the pair after that: $(state)"; ONLY=kr-sb estate install || bad "an install after a setting was taken out"; was=$(since_when); }; up_again
[ "$(q 5433 'SHOW track_activity_query_size')" = 1kB ] && ok "  also when such a setting was taken out" || bad "a setting that was taken out: $(q 5433 'SHOW track_activity_query_size')"
echo 'work_mem = many' >$later; ONLY=kr-sb estate install && bad "an install says that all is well with settings that PostgreSQL refuses" || { grep -q "refuses its settings.*$later line 1: work_mem" /tmp/out && [ "$(since_when)" = "$was" ] && follows && ok "  settings that PostgreSQL refuses end the install, which names them, and the standby runs on" || bad "refused settings: postmaster $was, now $(since_when)"; }
rm $later; up_again
lib=$(awk '$6 ~ /libcrypto/ { print $6; exit }' /proc/$was/maps); cp -p $lib $lib.new; mv $lib.new $lib
ONLY=kr-sb estate install && [ "$(since_when)" != "$was" ] && ok "  and with a library that was replaced it is started again" || bad "a library that was replaced ($lib)"; within 30 synced || bad "the pair after that: $(state)"

echo "-- a primary that says no more, as when the network goes during the look at its log"
X=/usr/lib/postgresql/$PG_VERSION/bin/pg_receivewal; mv $X $X.real
# As pg_receivewal does then: it takes the signal to end, and waits for the primary.
printf '#!/bin/sh\ntrap "echo told to end" TERM\nn=0; while [ $n -lt 300 ]; do sleep 1; n=$((n + 1)); done\n' >$X; chmod 755 $X
since=$(date '+%Y-%m-%d %H:%M:%S'); q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null
within 85 says "closed: its WAL could not be fetched" && ok "the look ends (after $took ms), and the gate stays closed" || bad "a look that does not end: $(state), $(ps ax -o etime,args | grep '[p]g_receivewal')"
mv $X.real $X; within 85 synced && ok "  and opens once the primary answers again" || bad "after the primary said nothing: $(state)"

echo "-- a standby that is to be replaced, and does not stop"
# pg_ctlcluster's ordinary stop does nothing for the cluster that /tmp/no-stop names.
mv $B/pg_ctlcluster $B/pg_ctlcluster.stops; printf '#!/bin/sh\n[ "$2 $3 $4" != "$(cat /tmp/no-stop 2>/dev/null) stop " ] || exit 1\nexec %s/pg_ctlcluster.stops "$@"\n' $B >$B/pg_ctlcluster; chmod 755 $B/pg_ctlcluster
aside() { find $P -maxdepth 1 -name 'keyring_standby.stale-*' | grep -c .; }
in_aside() { for p in $(pgrep -u postgres); do readlink "/proc/$p/cwd"; done 2>/dev/null | grep -c stale; }
# It follows, and takes nothing in: so it is copied again, and until it ends it would go on confirming.
echo keyring_standby >/tmp/no-stop; n=$(aside); q 5433 'SELECT pg_wal_replay_pause()' >/dev/null; old=$(sed -n 1p $P/keyring_standby/postmaster.pid)
ONLY=kr-sb estate install && [ "$(aside)" = $((n + 1)) ] && [ "$(in_aside)" = 0 ] && ! kill -0 "$old" 2>/dev/null && grep -q "keyring_standby does not stop; it is ended at once" /tmp/out && within 30 synced && [ "$(rows 5433)" = 100 ] && ok "it is ended at once, before its directory is set aside, and the new copy follows" || bad "a standby that does not stop: $(in_aside) processes where it was set aside, postmaster $old"
# What is no standby is not ended, and stays where it is.
old=$(sed -n 1p $P/keyring_standby/postmaster.pid); mv $P/keyring_standby/standby.signal /tmp/signal
(. $E/lib.sh; . /etc/xogta/estate.conf; pg_set_aside keyring_standby) >/tmp/out 2>&1 && bad "what is no standby was set aside while it runs" || { grep -q "keyring_standby does not stop, and is no standby: process [0-9]* still works in $P/keyring_standby (.*postgres.*)[.] Nothing was changed" /tmp/out && kill -0 "$old" && [ "$(sed -n 1p $P/keyring_standby/postmaster.pid)" = "$old" ] && ok "  what is no standby is left as it is, and the install stops" || bad "what is no standby: $(cat /tmp/out)"; }
mv /tmp/signal $P/keyring_standby/standby.signal; rm /tmp/no-stop; within 30 synced || bad "the pair after that: $(state)"
# The other side runs as a primary of its own, and is damaged. An install goes as far as its role, as the services use the vault's.
real stop $UNIT; pg_ctlcluster $PG_VERSION keyring_standby promote; sleep 2; f=$(find $P/keyring_standby/base -mindepth 2 -maxdepth 2 -name PG_VERSION | head -n 1); cp -p "$f" /tmp/pg-version; : >"$f"; n=$(aside); old=$(sed -n 1p $P/keyring_standby/postmaster.pid)
ONLY=kr-sb estate install && bad "a damaged primary that runs was replaced by an install" || { grep -q "keyring_standby on this host is a primary, not a standby, and is damaged" /tmp/out && [ "$(aside)" = "$n" ] && kill -0 "$old" && ok "  a damaged primary that runs is not taken for a standby" || bad "a damaged primary that runs: $(aside) set aside, $n before"; }
crash keyring_standby; ONLY=kr-sb estate install && bad "a damaged primary that is down was replaced by an install" || { grep -q "is a primary, not a standby, and is damaged" /tmp/out && [ "$(aside)" = "$n" ] && ok "  nor is one that is down" || bad "a damaged primary that is down"; }
estate verify; grep -q "Run estate.sh rejoin keyring" /tmp/out && estate rejoin keyring && within 30 synced && [ "$(rows 5433)" = 100 ] && ok "  and verify names the way, which goes through" || bad "a damaged primary, and rejoin"
mv $B/pg_ctlcluster.stops $B/pg_ctlcluster; rm -rf $P/keyring_standby.stale-*

echo "-- promote and back, with a gate on both sides"
if estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && grep -q "passfile=$RUN/keyring/pass" $P/keyring/postgresql.auto.conf && within 20 synced 5433; then ok "promoted, and the other side is behind its own gate"; else bad "promote: $(cat $RUN/keyring.state)"; fi
q 5433 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null; sleep 0.3; within 20 synced 5433 && ok "  which opens for it (after $took ms)" || bad "the gate of the vault's host: $(cat $RUN/keyring.state)"
estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && within 20 synced && ok "and back" || bad "failing back: $(state)"

echo "-- an upgrade over the gate of v1.11.1, which runs"
# Each gate writes down that it opens, and which it is. The old one is of this release, with what v1.11.1 opened it by.
G=/usr/local/lib/xogta/standby-gate.sh
fresh; within 20 synced; cp -p $E/lib.sh /tmp/lib.sh
sed '/^gate_open() {/,/^}/d; /^gate_close() /d' /tmp/lib.sh >/tmp/lib-1.11.1.sh; cat >>/tmp/lib-1.11.1.sh <<'X'
gate_close() { rm -f "$(gate_file "$1")" "$(gate_file "$1").new"; }
gate_open() {
	echo old >>/tmp/openings
	install -d -m 0755 /run/xogta-gate
	install -d -o postgres -g postgres -m 0700 "$(gate_dir "$1")"
	(umask 077; cat "$(gate_conf "$1").pass" >"$(gate_file "$1").new") &&
		chown postgres:postgres "$(gate_file "$1").new" && mv -f "$(gate_file "$1").new" "$(gate_file "$1")"
}
X
sed -i 's/^gate_open() {$/&\n\techo new >>\/tmp\/openings/' $E/lib.sh
opened() { sort -u /tmp/openings 2>/dev/null | xargs; }
cut_off() { : >/tmp/openings; q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null; sleep 0.3; within 20 synced; }
old_gate() { # as v1.11.1 leaves it: its program and unit, and it runs
	(. $E/lib.sh; gate_program /tmp/lib-1.11.1.sh) >$G; real daemon-reload; real restart $UNIT; sleep 1; cut_off; [ "$(opened)" = old ] || bad "the test: the old gate does not open ($(opened))"
}
# With nothing new for Postgres the stream goes on, so no gate opens. The new one runs all the same, and it opens at the next cut.
old_gate; : >/tmp/openings; pid=$(q 5433 'SELECT pid FROM pg_stat_wal_receiver'); of_gate=$(real show -p MainPID --value $UNIT)
estate install && within 30 synced || bad "an install over the gate of v1.11.1: $(state)"
[ -z "$(opened)" ] && [ "$(q 5433 'SELECT pid FROM pg_stat_wal_receiver')" = "$pid" ] && [ "$(real show -p MainPID --value $UNIT)" != "$of_gate" ] && ok "both hosts installed at once: the stream goes on, and another gate stands behind it" || bad "openings with nothing cut: $(opened); stream $pid, now $(q 5433 'SELECT pid FROM pg_stat_wal_receiver'); gate $of_gate, now $(real show -p MainPID --value $UNIT)"
cut_off && [ "$(opened)" = new ] && ok "  which is the new one, at the first cut after that" || bad "the first cut after the install: $(opened)"
# And with one that starts Postgres again, on both hosts, in the middle of the install.
old_gate; for c in keyring keyring_standby; do echo 'track_activity_query_size = 2048' >/etc/postgresql/$PG_VERSION/$c/conf.d/90-later.conf; done; : >/tmp/openings; : >/tmp/gaps; rm -f /tmp/enough
(gap=0; while [ ! -e /tmp/enough ]; do if synced; then [ $gap = 0 ] || echo $gap >>/tmp/gaps; gap=0; else gap=$((gap + 1)); fi; sleep 0.1; done) & watcher=$!
estate install && within 30 synced || bad "an install over the gate of v1.11.1 that starts Postgres again: $(state)"
sleep 3; : >/tmp/enough; wait $watcher; rm /tmp/enough; [ "$(opened)" = new ] && ok "  the same when it starts Postgres again: the gate opened $(grep -c . /tmp/openings) times, and never as the old one (without a synchronous standby, in tenths of a second: $(xargs </tmp/gaps))" || bad "openings: $(sort /tmp/openings | uniq -c | xargs)"
rm /etc/postgresql/$PG_VERSION/keyring/conf.d/90-later.conf /etc/postgresql/$PG_VERSION/keyring_standby/conf.d/90-later.conf; estate install && within 30 synced || bad "the pair after that: $(state)"
# What it takes from a stream that is up, and one that is cut at just that moment.
old_gate; pid=$(q 5433 'SELECT pid FROM pg_stat_wal_receiver'); (. $E/lib.sh; gate_renew $E/lib.sh); [ "$(q 5433 'SELECT pid FROM pg_stat_wal_receiver')" = "$pid" ] && ok "a stream that is up goes on while the gate is changed" || bad "the gate was changed, and the stream ended"
from_cut() { fc_t=$(date +%s%N); q 5432 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null; [ -z "${1:-}" ] || (. $E/lib.sh; gate_renew $E/lib.sh); within 20 synced && [ "$(q 5433 'SELECT pid FROM pg_stat_wal_receiver')" != "$fc_p" ] || bad "cut: $(state)"; all="$all $((($(date +%s%N) - fc_t) / 1000000))"; }
all=""; for _ in 1 2 3 4 5 6 7 8; do old_gate; fc_p=$(q 5433 'SELECT pid FROM pg_stat_wal_receiver'); from_cut change; done; with=$all
all=""; for _ in 1 2 3 4 5 6 7 8; do sleep 1; fc_p=$(q 5433 'SELECT pid FROM pg_stat_wal_receiver'); from_cut; done; ok "one that is cut at that moment is in sync again after$with ms, and without the change after$all ms"
# The power goes between the steps: one of the two starts at boot, whole.
for step in "none old" "the program new" "both new"; do
	old_gate; : >/tmp/openings
	case $step in none* ) ;; the* ) (. $E/lib.sh; gate_program $E/lib.sh | put_file $G 0755) ;; * ) (. $E/lib.sh; gate_put $E/lib.sh) ;; esac
	cut_power; boot; within 60 synced && [ "$(opened)" = "${step##* }" ] && real is-enabled --quiet $UNIT && ok "the power goes with ${step% *} of the files there: the ${step##* } gate starts with the host" || bad "a power cut with ${step% *} of the files: $(opened), $(state)"
done
(rm -f $G; . $E/lib.sh; gate_renew $E/lib.sh); [ ! -e $G ] && ok "where there is no gate none is made" || bad "a gate was made"
cp -p /tmp/lib.sh $E/lib.sh

echo "-- an estate without it is installed again, one host at a time, while it takes people"
fresh; within 20 synced; real disable --now $UNIT xogta-standby-gate@keyring 2>/dev/null; rm -f /etc/xogta/gate-*
sed -i "s#passfile=$RUN/keyring_standby/pass#password=pw#" $auto; pg_ctlcluster $PG_VERSION keyring_standby reload; sleep 7; within 20 synced || bad "the pair without a gate"
estate verify; grep -q "keyring_standby: standby, streaming, WITHOUT A GATE" /tmp/out && ok "verify names a standby without a gate" || bad "verify of a standby without a gate"
: >/tmp/gaps; (gap=0; while [ ! -e /tmp/enough ]; do if synced; then [ $gap = 0 ] || echo $gap >>/tmp/gaps; gap=0; else gap=$((gap + 1)); fi; sleep 0.1; done) &
for h in kr-sb kr; do
	if ONLY=$h estate install; then ok "$h alone"; else bad "$h alone"; fi
	n=0; for _ in $(seq 80); do synced || n=$((n + 1)); sleep 0.1; done; [ "$n" = 0 ] && ok "  the pair is in sync when it ends, and nothing is cut after that" || bad "after the install of $h ended the standby was not in sync $n times in 8 seconds"
	within 30 synced || bad "no standby after $h alone: $(state)"
done
: >/tmp/enough; wait; rm /tmp/enough
grep -q "passfile=" $auto && ok "it is on after that. Without a synchronous standby, in tenths of a second: $(xargs </tmp/gaps)" || bad "it is not on after installing one host at a time"
[ "$(sort -n /tmp/gaps | tail -n 1)" -lt 300 ] || bad "the longest time without a standby was $(sort -n /tmp/gaps | tail -n 1) tenths of a second"
exit "$fails"
