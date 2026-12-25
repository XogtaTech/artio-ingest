#!/bin/sh
# The inside of vault-data-test.sh.
set -u
export DEBIAN_FRONTEND=noninteractive HOME=/root PG_VERSION=16 PG_BASEBACKUP_TRIES=3 PG_FOLLOW_TRIES=5
E=/estate B=/usr/local/bin fails=0
(apt-get update -q; apt-get install -yq --no-install-recommends postgresql-common; sed -i 's/^#*create_main_cluster.*/create_main_cluster = false/' /etc/postgresql-common/createcluster.conf
	apt-get install -yq --no-install-recommends postgresql-16 openssl jq curl python3) >/tmp/apt.log 2>&1 || { tail -5 /tmp/apt.log; exit 1; }
useradd -r keyvault 2>/dev/null; mkdir -p /var/lib/keyring /etc/xogta/tls /etc/xogta/keyring /srv/pg /work /opt/xogta/release /opt/xogta/keyring/current/role
cp $E/lib.sh /opt/xogta/keyring/current/role/
(
	cd /etc/xogta/tls || exit
	openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=ca -keyout ca.key -out ca.pem
	openssl req -newkey rsa:2048 -nodes -subj /CN=h -keyout host.key -out h.csr
	printf 'subjectAltName=IP:127.0.0.1,IP:127.0.0.2,IP:127.0.0.3,DNS:localhost\n' >x
	openssl x509 -req -in h.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -extfile x -out host.crt
) 2>/dev/null
# Which of the two hosts this is, ssh says. Neither is 127.0.0.1, which to estate.sh
# means a pair that shares a host.
cat >/etc/xogta/estate.conf <<'X'
THIS_BIND_IP=${FAKE_HOST:-127.0.0.2}
KEYRING_STANDBY_IP=127.0.0.3
STANDBY_OF=keyring STANDBY_PRIMARY_IP=127.0.0.2 STANDBY_PG_PORT=5433
PG_VERSION=16
X
printf 'KEYRING_REPL_PASS=pw\nARTIO_KEYRING_API_TOKEN=t\n' >/etc/xogta/secrets.env
cat >/work/estate.inventory <<'X'
ESTATE_NAME=t
VERSION=1
ARCH=arm64
SSH_USER=root
TRANSPORT=vlan
PRIVATE_CIDR=127.0.0.0/24
HOSTS="
kr    keyring 127.0.0.2 127.0.0.2
kr-sb standby 127.0.0.3 127.0.0.3 STANDBY_OF=keyring STANDBY_PG_PORT=5433
"
X
cat >$B/ssh <<'X'
#!/bin/sh
for a in "$@"; do last=$a; case $a in root@*) h=${a#root@} ;; esac; done
[ "$h" != "$(cat /tmp/unreachable 2>/dev/null)" ] || exit 255
FAKE_HOST=$h; export FAKE_HOST
exec sh -c "$last"
X
printf '#!/bin/sh\necho 200\n' >$B/curl
printf '#!/bin/sh\ncase $1 in is-active ) exit 3 ;; esac\nexit 0\n' >$B/systemctl
printf '#!/bin/sh\nexit 0\n' >$B/ssh-keyscan
printf '#!/bin/sh\necho "$*" >>/tmp/journal\n' >$B/logger; printf '#!/bin/sh\necho "$*" >>/tmp/timers\n' >$B/systemd-run
# Starting a cluster that is up is no error where systemd does it.
cat >$B/pg_ctlcluster <<'X'
#!/bin/sh
rc=0; /usr/bin/pg_ctlcluster "$@" || rc=$?
[ "$rc" != 2 ] || [ "$3" != start ] || rc=0
exit $rc
X
# The primary's role gives a standby ten minutes to attach; here, one that was refused.
part() { sed -n "/$2/,/$3/p" "$E/roles/$1/setup.sh" | sed -e '$d' -e 's/"$PG_PORT" 300/"$PG_PORT" 20/'; }
{
	echo 'set -eu; . /estate/lib.sh; . /etc/xogta/estate.conf; . /etc/xogta/secrets.env'
	echo 'TLS=/etc/xogta/tls PG_PORT=5432 PG_STANDBY_PORT=5433 PG_REPL_PASS=pw STATE=/var/lib/keyring ENVFILE=/etc/xogta/keyring.env KEYRING_POOL_MAX_CONNS=8'
	echo 'pg_numa_interleave() { :; }; pg_tune() { :; }'
	part keyring '^if \[ -n "${KEYRING_STANDBY_IP' '^# 2. The env file'
	echo 'echo >"$ENVFILE"'
} >/tmp/keyring.sh
{
	echo 'set -eu; . /estate/lib.sh; . /etc/xogta/estate.conf; REPL_PASS=pw PRIMARY_PORT=5432 PORT=5433; pg_numa_interleave() { :; }; pg_tune() { :; }'
	part standby '^step "base backup"' '^step "metrics"'
} >/tmp/standby.sh
cat >/opt/xogta/release/install.sh <<'X'
echo "$2" >>/tmp/installed
sh "/tmp/$2.sh"
X
chmod +x $B/*
q() { su postgres -c "psql -p $1 -d keyring -qtAc \"$2\"" 2>/dev/null; }
rows() { q "$1" 'SELECT count(*) FROM subject' || true; }
estate() { : >/tmp/installed; (cd /work && sh $E/estate.sh "$@") >/tmp/out 2>&1; }
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; tail -n 8 /tmp/out | sed 's/^/     /'; fails=$((fails + 1)); }
must() { "$@" || { bad "$*"; exit 1; }; }
drop() { for c in "$@"; do pg_ctlcluster $PG_VERSION "$c" stop -m immediate >/dev/null 2>&1; pg_dropcluster --stop $PG_VERSION "$c" 2>/dev/null; rm -rf /srv/pg/postgresql/*/"$c" /srv/pg/postgresql/*/"$c".stale-* "/etc/postgresql/$PG_VERSION/$c"; done; }
# A pair with 100 rows, by the installer itself.
fresh() {
	drop keyring keyring_standby; rm -f /etc/xogta/keyring/* /etc/xogta/keyring*.env
	mkdir -p /work/estate-state; must estate install
	q 5432 'CREATE TABLE subject (id int); INSERT INTO subject SELECT generate_series(1, 100); GRANT ALL ON subject TO keyvault_app'
	kek=$(cat /etc/xogta/keyring/kek)
}
# refused <what> <words> <command>...: with both databases as they were and nothing
# run on a host.
refused() {
	what=$1 words=$2 was="$(rows 5432)/$(rows 5433)"; shift 2
	if estate "$@"; then bad "$what: it went through, with rows $was before and $(rows 5432)/$(rows 5433) after"; return; fi
	[ "$(rows 5432)/$(rows 5433)" = "$was" ] || { bad "$what: rows were $was and are $(rows 5432)/$(rows 5433)"; return; }
	[ ! -s /tmp/installed ] || { bad "$what: roles were run: $(xargs </tmp/installed)"; return; }
	grep -q -- "$words" /tmp/out && ok "$what" || bad "$what: refused without saying '$words'"
}
again() { if estate install && [ "$(rows 5432)/$(rows 5433)" = "$1" ]; then ok "$2"; else bad "$2: rows $(rows 5432)/$(rows 5433)"; fi; }

fresh; ok "a first install, with no cluster on either host"
again 100/100 "an install over a healthy pair"

kek_part() { (echo 'set -eu; . /estate/lib.sh; . /etc/xogta/secrets.env; PG_PORT=5432 ENVFILE=/etc/xogta/keyring.env'; part keyring '^SECRETS=\/etc' '^if \[ ! -s "\$SECRETS\/api-token"') >/tmp/kek.sh; sh /tmp/kek.sh >/tmp/out 2>&1; }
unfinished() { sed -i 's/127.0.0.3:5433/localhost:5432/' /etc/xogta/keyring/dsn; } # a promote that stopped before the services moved

echo "-- failed over"
must estate promote keyring; q 5433 'INSERT INTO subject SELECT generate_series(101, 150)'; sleep 1
for c in "install" "up"; do refused "$c on a failed-over pair" "Run estate.sh promote keyring to fail back" "$c"; done
ONLY=kr-sb; export ONLY; refused "ONLY the promoted host" "to fail back" install; unset ONLY
echo 127.0.0.3 >/tmp/unreachable; refused "a standby host that cannot be asked" "kr-sb does not say" install; rm /tmp/unreachable
pg_ctlcluster $PG_VERSION keyring_standby stop -m fast
estate install && bad "a promoted primary that is down: it went through" || { grep -q "to fail back" /tmp/out && ok "a promoted primary that is down still counts" || bad "a promoted primary that is down"; }
pg_ctlcluster $PG_VERSION keyring_standby start
if must estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 150/150 ]; then ok "failed back"; else bad "failed back"; fi
again 150/150 "and installed"

echo "-- the vault host replaced by an empty one"
drop keyring; rm -f /etc/xogta/keyring/* /etc/xogta/keyring*.env
refused "its standby was not promoted" "holds no database and kr-sb holds the vault's (standby)" install
pg_ctlcluster $PG_VERSION keyring_standby promote; sleep 2
refused "its standby was promoted" "holds no database and kr-sb holds the vault's (primary)" install
if [ -s /etc/xogta/keyring/kek ] && [ "$(cat /etc/xogta/keyring/kek)" != "$kek" ]; then bad "a new KEK was made for the lost vault"; else ok "no new KEK was made"; fi

echo "-- below estate.sh: the clone itself, and rejoin"
fresh
clone() { (. $E/lib.sh; . /etc/xogta/estate.conf; pg_tune() { :; }; sleep() { :; }; pg_create_standby keyring_standby 5433 127.0.0.1 "$1" pw) >/tmp/out 2>&1; }
drop keyring
clone 5432 && bad "cloned from nothing" || { [ "$(rows 5433)" = 100 ] && grep -q "does not answer" /tmp/out && ok "a standby is kept while its primary does not answer" || bad "a standby whose primary does not answer"; }
(. $E/lib.sh; . /etc/xogta/estate.conf; pg_tune() { :; }; pg_create_primary keyring 5432 pw; pg_tls keyring; pg_ctlcluster $PG_VERSION keyring restart) >/dev/null 2>&1
clone 5432; [ "$(rows 5433)" = 100 ] && grep -q "is another" /tmp/out && ok "a standby is kept beside another database" || bad "a standby beside another, empty database"
fresh
must estate promote keyring
sed -i 's/127.0.0.3:5433/localhost:5432/' /etc/xogta/keyring/dsn # an unfinished one: promote ends it, and rebuilds
if estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && [ "$(q 5433 'SELECT pg_is_in_recovery()')" = f ]; then ok "promote still rebuilds the side it fenced"; else bad "promote no longer rebuilds"; fi

echo "-- a clone cut short, copies of different age, and a directory that is not there"
D=/var/lib/postgresql/$PG_VERSION
cut_short() { # cut_short <cluster> <port> <primary port>: killed during the base backup
	# What a kill leaves: a directory that has begun, without its last file.
	(. $E/lib.sh; . /etc/xogta/estate.conf; pg_tune() { :; }
		su() { case "$*" in *pg_basebackup* ) command su "$@"; rm -f "$D/${CUT:?}/global/pg_control" "$D/${CUT:?}/standby.signal"; kill -KILL "$(sh -c 'echo $PPID')" ;; * ) command su "$@" ;; esac; }
		CUT=$1; pg_create_standby "$1" "$2" 127.0.0.1 "$3" pw) >/dev/null 2>&1
}
fresh; drop keyring_standby; cut_short keyring_standby 5433 5432
again 100/100 "a first install cut short in its clone is finished by the next"
must estate promote keyring; q 5433 'INSERT INTO subject SELECT generate_series(101, 150)'; sleep 1
pg_ctlcluster $PG_VERSION keyring stop -m fast; drop keyring; cut_short keyring 5432 5433
unfinished keyring_standby
if estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 150/150 ]; then ok "a promote cut short in its rebuild is finished by the next"; else bad "a promote cut short in its rebuild: rows $(rows 5432)/$(rows 5433)"; fi
must estate promote keyring

# The marker of a clone that did finish, left by a crash, and the clone promoted since.
fresh; must estate promote keyring; q 5433 'INSERT INTO subject SELECT generate_series(101, 150)'; sleep 1
[ ! -e /etc/xogta/cloning-keyring_standby ] || bad "a finished clone keeps its marker"
echo "$PG_VERSION" >/etc/xogta/cloning-keyring_standby
(. $E/lib.sh; . /etc/xogta/estate.conf; pg_tune() { :; }; pg_create_standby keyring_standby 5433 127.0.0.1 5432 pw) >/tmp/out 2>&1
[ "$(rows 5433)" = 150 ] && [ "$(q 5433 'SELECT pg_is_in_recovery()')" = f ] && ok "a marker left behind does not give up a complete database" || bad "a marker left behind cost a promoted database"
rm -f /etc/xogta/cloning-keyring_standby; must estate promote keyring

# A vault host brought back from an older image: the same database, and behind. The
# image is of a pair with 100 rows, and the standby has 200.
imaged() {
	fresh; rm -rf /tmp/older; pg_ctlcluster $PG_VERSION keyring stop -m fast; cp -a "$(readlink -f $D/keyring)" /tmp/older; pg_ctlcluster $PG_VERSION keyring start
	q 5432 'INSERT INTO subject SELECT generate_series(101, 200)'; n=0; until [ "$(rows 5433)" = 200 ] || [ $n -gt 20 ]; do n=$((n + 1)); sleep 0.5; done
}
older() { pg_ctlcluster $PG_VERSION keyring stop -m fast; d=$(readlink -f $D/keyring); rm -rf "${d:?}"; mv /tmp/older "$d"; pg_ctlcluster $PG_VERSION keyring start; }
state() { pg_lsclusters -h | awk -v c="$1" '$2 == c { sub(",.*", "", $4); print $4 }'; }
# kept <words> <what>: the install refuses, and leaves the standby as it found it. Then
# what the message says is done, and both have the newer rows.
kept() {
	what=$2 found=$(state keyring_standby)
	if estate install; then bad "$what: it went through, with rows $(rows 5432)/$(rows 5433)"; return; fi
	grep -q "$1" /tmp/out && [ "$(state keyring_standby)" = "$found" ] || { bad "$what: refused in another way, or keyring_standby was $found and is $(state keyring_standby)"; return; }
	if grep -q "run estate.sh salvage keyring" /tmp/out; then advice=salvage
	elif grep -q "run estate.sh promote keyring" /tmp/out; then advice=promote
	else bad "$what: it does not say what to do"; return; fi
	if [ "$found" = online ] && [ "$(rows 5433)" != 200 ]; then bad "$what: the standby had 200 rows"; return; fi
	estate "$advice" keyring && [ "$(rows 5432)/$(rows 5433)" = 200/200 ] && ok "$what, and $advice, as it says, brings its rows back" || bad "$what: after estate.sh $advice rows are $(rows 5432)/$(rows 5433)"
	[ "$advice" = salvage ] || { estate promote keyring && again 200/200 "  failed back"; }
}
imaged; pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; older; kept "is ahead of" "a stopped standby that is ahead of a primary from an older image is kept"
imaged; older; kept "is ahead of" "and one that runs"
used() { su postgres -c "psql -p 5432 -d keyring -qc 'SET synchronous_commit = local' -c 'CREATE TABLE more AS SELECT generate_series(1, 20000)'" >/dev/null; sleep 6; }
imaged; older; used; kept "does not follow" "and one that runs, when that primary was used since and is past it"
ls /srv/pg/replaced-keyring-*.dump >/dev/null 2>&1 && ok "what the older one had is kept as a file" || bad "what the older one had is gone"
imaged; pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; older; used; kept "does not follow" "and a stopped one, which is not started on it"
# Promoted without an install before it: what cannot work changes nothing.
imaged; older; used
if estate promote keyring; then bad "a standby that lost its WAL was promoted"; else [ "$(state keyring)/$(state keyring_standby)" = online/online ] && [ "$(rows 5433)" = 200 ] && grep -q "estate.sh salvage keyring" /tmp/out && ok "promote stops before it touches anything" || bad "promote of a standby that lost its WAL"; fi
estate salvage keyring && [ "$(rows 5432)/$(rows 5433)" = 200/200 ] && ok "and salvage, as it says" || bad "salvage: rows $(rows 5432)/$(rows 5433)"
estate salvage keyring && bad "salvage of a pair in order" || { grep -q "can be promoted as it is" /tmp/out && ok "salvage leaves a pair in order alone" || bad "salvage of a pair in order"; }
imaged; pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; older; used
if estate rejoin keyring; then bad "rejoin replaced a standby with newer rows"; else [ "$(state keyring_standby)" = down ] && grep -q "promote keyring" /tmp/out && ok "rejoin does not replace it either" || bad "rejoin of a stopped standby with newer rows"; fi

here() { su postgres -c "PGOPTIONS='-c synchronous_commit=local' psql -p 5432 -d keyring -qtAc \"$1\"" 2>/dev/null; }
# Both end a segment at the same place.
imaged; q 5432 'SELECT pg_switch_wal()' >/dev/null; sleep 1; older; here 'INSERT INTO subject SELECT generate_series(5001, 5005)'; here 'SELECT pg_switch_wal()' >/dev/null; sleep 3
kept "does not follow" "and one that stands at the same place, at the end of a segment"
# A record of the new history begins where the standby stopped.
message() { here "SELECT pg_logical_emit_message(false, '', repeat('x', $1))" >/dev/null; }
gap() { here "SELECT '$at'::pg_lsn - pg_current_wal_insert_lsn()"; }
steered() {
	for try in 1 2 3 4 5; do
		imaged; q 5432 'UPDATE subject SET id = id'; sleep 1
		at=$(q 5433 'SELECT pg_last_wal_replay_lsn()'); older; here 'ALTER SYSTEM SET autovacuum = off'; here 'SELECT pg_reload_conf()' >/dev/null
		was=$(gap); message 100; takes=$((was - $(gap) - 100)); [ "$takes" -lt 90 ] || takes=$((takes - 24)) # a page began in it
		while [ "$(gap)" -gt 1200 ]; do message 500; done
		pages=$(here "SELECT div('$at'::pg_lsn - '0/1', 8192) - div(pg_current_wal_insert_lsn() - '0/0', 8192)")
		message $(($(gap) - takes - 3 - 24 * pages))
		[ "$(gap)" != 0 ] || { used; return 0; } # the server writes WAL of its own too: then again
	done
	bad "the test did not steer the WAL in $try tries: $(gap) bytes off"
}
steered; kept "does not follow" "and one with a record of the new history where it stopped"

# One that is only behind is made again, as the message says.
fresh; pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; su postgres -c "psql -p 5432 -d keyring -qc 'SET synchronous_commit = local' -c 'INSERT INTO subject SELECT generate_series(101, 150)'"
if estate promote keyring; then bad "a standby that is behind was promoted"; else grep -q "run estate.sh rejoin keyring" /tmp/out && estate rejoin keyring && [ "$(rows 5432)/$(rows 5433)" = 150/150 ] && ok "a stopped standby that is behind is not promoted, and rejoin, as it says, makes it again" || bad "a stopped standby that is behind: rows $(rows 5432)/$(rows 5433)"; fi
fresh; pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; echo "recovery_target_action = 'promote'" >>$D/keyring_standby/postgresql.auto.conf
if estate install; then bad "a standby with a recovery target"; else grep -q "recovery target" /tmp/out && [ "$(state keyring_standby)" = down ] && ok "a standby with a recovery target is not started" || bad "a standby with a recovery target"; fi
pg_dropcluster --stop $PG_VERSION keyring_standby; again 100/100 "and one that was dropped, as the message says, is made again"

# A host with the lib.sh of an earlier release: what this estate.sh runs brings its own.
fresh; echo 'fail() { echo "error: $*" >&2; exit 1; }' >/opt/xogta/keyring/current/role/lib.sh
estate promote keyring && estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && ok "promote and back on hosts of an earlier release" || bad "promote on hosts of an earlier release"
cp $E/lib.sh /opt/xogta/keyring/current/role/

# A quiet pair, and a standby that is not connected and had received it all.
fresh; q 5432 'ALTER SYSTEM SET autovacuum = off'; q 5432 'SELECT pg_reload_conf()' >/dev/null; q 5432 'VACUUM'; q 5432 'CHECKPOINT'; sleep 35
started=$(date +%s); again 100/100 "an install over a quiet pair"; [ $(($(date +%s) - started)) -lt 60 ] && ok "in a moment" || bad "it took $(($(date +%s) - started)) s"
q 5433 "ALTER SYSTEM SET primary_conninfo = 'host=127.0.0.2 port=1'"; q 5433 'SELECT pg_reload_conf()' >/dev/null; sleep 2
su postgres -c "psql -p 5432 -d keyring -qc 'SET synchronous_commit = local' -c 'INSERT INTO subject SELECT generate_series(101, 150)'"
again 150/150 "a standby that lost its connection is replaced"
fresh; q 5433 "ALTER SYSTEM SET primary_conninfo = 'host=127.0.0.2 port=1'"; q 5433 'SELECT pg_reload_conf()' >/dev/null; sleep 2; q 5433 'SELECT pg_wal_replay_pause()'
su postgres -c "psql -p 5432 -d keyring -qc 'SET synchronous_commit = local' -c 'INSERT INTO subject SELECT generate_series(101, 150)'"
if estate install; then bad "a paused standby: it went through"; else grep -q "its replay is paused" /tmp/out && ok "a paused standby is not one that follows" || bad "a paused standby"; fi
# One that stopped right after a new segment began.
fresh; q 5432 'SELECT pg_switch_wal()' >/dev/null; sleep 2; pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; q 5432 'CHECKPOINT'
again 100/100 "a standby stopped at the end of a segment is replaced"

# The fenced old primary has a tail that its standby never received. It is expected.
fresh
pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; su postgres -c "psql -p 5432 -qc \"ALTER SYSTEM SET synchronous_standby_names = ''\" -c 'SELECT pg_reload_conf()'" >/dev/null; sleep 1
q 5432 'INSERT INTO subject SELECT generate_series(901, 950)'; q 5432 'SELECT pg_switch_wal()' >/dev/null
pg_ctlcluster $PG_VERSION keyring stop -m immediate; pg_ctlcluster $PG_VERSION keyring_standby start
if estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 100/100 ]; then ok "a fenced old primary with a tail of its own is rebuilt"; else bad "a fenced old primary with a tail: rows $(rows 5432)/$(rows 5433)"; fi

# A power cut soon after a rebuild left the new cluster's certificate and key empty.
fresh; must estate promote keyring; q 5433 'INSERT INTO subject SELECT generate_series(101, 150)'; sleep 1
pg_ctlcluster $PG_VERSION keyring stop -m fast; : >$D/keyring/server.crt; : >$D/keyring/server.key; : >/var/lib/keyring/tls.crt
pg_ctlcluster $PG_VERSION keyring start 2>/dev/null; pg_lsclusters -h | grep -q "keyring .*down" || bad "the test did not break the cluster"
if estate rejoin keyring && [ "$(rows 5432)/$(rows 5433)" = 150/150 ] && cmp -s /etc/xogta/tls/host.crt /var/lib/keyring/tls.crt; then ok "rejoin puts empty copies of the certificate right"; else bad "rejoin with an empty certificate: rows $(rows 5432)/$(rows 5433)"; fi
must estate promote keyring; pg_ctlcluster $PG_VERSION keyring stop -m fast; : >$D/keyring/server.crt
again 150/150 "and so does an install"

# Listed, and its files are not there.
fresh; pg_ctlcluster $PG_VERSION keyring stop -m fast; mv /srv/pg/postgresql/$PG_VERSION/keyring /tmp/unmounted; rm -f /etc/xogta/keyring/kek* /etc/xogta/keyring.env
if estate install; then bad "a vault host whose data is not mounted: it went through"; else [ -z "$(cat /tmp/installed)" ] && grep -q "kr does not say" /tmp/out && ok "a vault host whose data is not mounted is not an empty one" || bad "a vault host whose data is not mounted"; fi
kek_part; ls /etc/xogta/keyring/kek* >/dev/null 2>&1 && bad "and a KEK was made for it" || ok "and no KEK is made for it"
drop keyring_standby
if estate install; then bad "nor with no standby on the other host: it went through"; else [ -z "$(cat /tmp/installed)" ] && ! ls /etc/xogta/keyring/kek* >/dev/null 2>&1 && ok "nor with no standby on the other host" || bad "nor with no standby on the other host"; fi
mv /tmp/unmounted /srv/pg/postgresql/$PG_VERSION/keyring
mkdir -p /etc/postgresql/15/keyring; cp /etc/postgresql/$PG_VERSION/keyring/postgresql.conf /etc/postgresql/15/keyring/; : >/etc/postgresql/15/keyring/pg_hba.conf
if estate install; then bad "two clusters of one name: it went through"; else grep -q "kr does not say" /tmp/out && ok "two clusters of one name are no answer" || bad "two clusters of one name"; fi
rm -r /etc/postgresql/15

echo "-- the KEKs lost, and the rows not"
fresh
no_kek() { # no_kek <what> <words>
	rm -f /etc/xogta/keyring/kek* /etc/xogta/keyring.env
	if kek_part; then bad "$1: a KEK was made"; elif ls /etc/xogta/keyring/kek* >/dev/null 2>&1; then bad "$1: refused, and a KEK was made"; else grep -q "$2" /tmp/out && ok "$1" || bad "$1"; fi
}
no_kek "keyring: no KEK is made beside rows" "holds keys that the KEKs wrapped"
mv /etc/postgresql/$PG_VERSION/keyring/pg_hba.conf /tmp/; echo 'local all all reject' >/etc/postgresql/$PG_VERSION/keyring/pg_hba.conf
chown postgres /etc/postgresql/$PG_VERSION/keyring/pg_hba.conf; pg_ctlcluster $PG_VERSION keyring reload
no_kek "keyring: nor when the database cannot be asked" "could not be asked"
mv /tmp/pg_hba.conf /etc/postgresql/$PG_VERSION/keyring/; pg_ctlcluster $PG_VERSION keyring reload
printf 'a\n' >/etc/xogta/keyring/kek; : >/etc/xogta/keyring/kek-restricted
if kek_part; then bad "keyring: an empty KEK file"; else [ ! -s /etc/xogta/keyring/kek-restricted ] && grep -q "is there and empty" /tmp/out && ok "keyring: a KEK that a power cut emptied is named as that, and not replaced" || bad "keyring: an empty KEK file"; fi
q 5432 'TRUNCATE subject'; rm -f /etc/xogta/keyring/kek* /etc/xogta/keyring.env
kek_part && [ -s /etc/xogta/keyring/kek ] && ok "keyring: a vault with no rows gets its KEKs" || bad "keyring: a vault with no rows"

echo "-- custody's Vault lost, and the cards not"
useradd -r vault 2>/dev/null
export VAULT_ADDR=http://127.0.0.1:8200
mkdir -p /var/lib/vault /run/xogta
printf 'disable_mlock = true\nstorage "file" { path = "/var/lib/vault" }\nlistener "tcp" {\n address = "127.0.0.1:8200"\n tls_disable = true\n}\n' >/etc/vault.hcl
vault_up() { [ ! -s /tmp/vault.pid ] || kill "$(cat /tmp/vault.pid)" 2>/dev/null; sleep 1; vault server -config=/etc/vault.hcl >/tmp/vault.log 2>&1 & echo $! >/tmp/vault.pid; n=0; until vault status >/dev/null 2>&1 || [ $? = 2 ] || [ $n -gt 20 ]; do n=$((n + 1)); sleep 0.5; done; }
{
	echo 'set -eu; . /estate/lib.sh; PG_PORT=5434 VAULT_UNSEAL=local VAULT_CACERT=/dev/null'
	echo 'vault_wait() { sleep 1; }; unseal_key_here() { :; }'
	echo 'systemctl() { case "$*" in "stop vault" ) kill "$(cat /tmp/vault.pid)"; sleep 1 ;; "start vault" ) c=$(sed -n "s/.*-config=//p" /run/systemd/system/vault.service.d/*.conf 2>/dev/null) || c=""; echo "${c:-usual}" >>/tmp/configs; vault server -config="${c:-/etc/vault.hcl}" >/tmp/vault.log 2>&1 & echo $! >/tmp/vault.pid; sleep 2 ;; "restart vault" ) systemctl stop vault; systemctl start vault ;; esac; }'
	echo 'curl() { cat >/dev/null; vault operator unseal "$VAULT_UNSEAL_KEY" >/dev/null; }'
	part custody '^UNSEAL_CRED=' '^install -d -m 0700 \/run\/xogta'
	echo 'HANDOFF_ENV=/run/xogta/handoff VAULT_UNSEAL_KEY=${KEY:-} VAULT_ROOT_TOKEN=${ROOT:-} VAULT_INSTALLER_SECRET_ID= handoff=no'
	part custody '^# cards_here' '^vault_init() {'
	part custody '^vault_init() {' '^# ---- An administrative token' | sed 's#/etc/vault.d/vault.hcl#/etc/vault.hcl#'
	part custody '^	# However this ends, the root token' '^	# Set up with the root token' | sed -e '1i if [ -n "$VAULT_ROOT_TOKEN" ]; then export VAULT_TOKEN=$VAULT_ROOT_TOKEN' -e '/^	trap /d'
	echo 'fi'
	echo 'export VAULT_TOKEN=$VAULT_ROOT_TOKEN; vault secrets enable -path=secret -version=2 kv >/dev/null 2>&1 || true'
	part custody '^step "key material' '^# The capability split'
	echo 'echo "KEY=$VAULT_UNSEAL_KEY ROOT=$VAULT_ROOT_TOKEN" >/tmp/keys'
} >/tmp/custody.sh
custody() { env "$@" sh /tmp/custody.sh >/tmp/out 2>&1; }
index() { env "ROOT=$ROOT" sh -c 'VAULT_TOKEN=$ROOT vault kv get -field=key secret/tokenization/k_index' 2>/dev/null; }
vault_up
if custody A=1; then . /tmp/keys; first=$(index); [ -n "$first" ] && ok "custody: a first install, before there is a cluster" || bad "custody: a first install"; else bad "custody: a first install"; fi
(. $E/lib.sh; pg_tune() { :; }; pg_create_primary custody 5434 pw; pg_app_role 5434 tokenization tok_app pw) >/dev/null 2>&1
su postgres -c "psql -p 5434 -d tokenization -qc 'CREATE TABLE vault (x int); CREATE TABLE pan_index (x int); INSERT INTO vault VALUES (1)'"
custody "KEY=$KEY" "ROOT=$ROOT" && [ "$(index)" = "$first" ] && ok "custody: an install over it keeps its keys" || bad "custody: an install over it"
no_keys() { # no_keys <what> <words> <env>...
	what=$1 words=$2; shift 2
	if custody "$@"; then bad "$what: it went through"; else grep -q "$words" /tmp/out && ok "$what" || bad "$what"; fi
}
VAULT_TOKEN=$ROOT vault kv metadata delete secret/tokenization/dek >/dev/null
no_keys "custody: no DEK is made beside cards" "holds no dek" "KEY=$KEY" "ROOT=$ROOT"
no_keys "custody: nor when Vault does not say what it has" "did not say" "KEY=$KEY" ROOT=wrong
sum() { find /var/lib/vault -type f -exec md5sum {} + | sort | md5sum; }
vault_up # sealed, and its key gone
before=$(sum)
no_keys "custody: XOGTA_VAULT_RESET does not destroy the keys of cards" "Nothing was destroyed" XOGTA_VAULT_RESET=yes
[ "$(sum)" = "$before" ] && ok "custody: and /var/lib/vault is as it was" || bad "custody: /var/lib/vault was changed"
kill "$(cat /tmp/vault.pid)"; sleep 1; mv /var/lib/vault /var/lib/vault.lost; mkdir /var/lib/vault; vault_up
no_keys "custody: an empty Vault beside cards is not initialised" "Restore /var/lib/vault" A=1
pg_ctlcluster $PG_VERSION custody stop -m fast; mv /srv/pg /srv/pg.off 2>/dev/null; mv /var/lib/postgresql/$PG_VERSION/custody /tmp/custody.off
no_keys "custody: nor when the database cannot be asked" "could not be asked" A=1
mv /tmp/custody.off /var/lib/postgresql/$PG_VERSION/custody; mv /srv/pg.off /srv/pg 2>/dev/null; pg_ctlcluster $PG_VERSION custody start
su postgres -c "psql -p 5434 -d tokenization -qc 'TRUNCATE vault'"
custody A=1 && ok "custody: a vault with no cards is made" || bad "custody: a vault with no cards"

echo "-- a new Vault whose only unseal key is still in memory"
sed -n '/^if \[ "$handoff" = yes \]; then/,/^fi$/p' $E/roles/custody/setup.sh >/tmp/wait.sh
[ "$(wc -l </tmp/wait.sh)" -gt 5 ] || bad "custody: the wait for the unseal key to be taken is gone"
waits() { (. $E/lib.sh; sleep() { command sleep 1; }; export handoff=yes HANDOFF_ENV=/tmp/handoff OPERATOR_ENV=/tmp/op HANDOFF_TRIES=4; . /tmp/wait.sh; echo went on) >/tmp/out 2>&1; }
: >/tmp/handoff; waits; grep -q "went on" /tmp/out && bad "custody: keys would be made while the unseal key is only in memory" || { grep -q "only unseal key" /tmp/out && ok "custody: no key is made in a Vault nobody else can open" || bad "custody: the wait"; }
(sleep 2; rm /tmp/handoff) & waits; grep -q "went on" /tmp/out && ok "custody: it goes on once the operator has the unseal key" || bad "custody: it does not go on"

echo "-- a new Vault, and the install cut before the operator had anything of it"
kill "$(cat /tmp/vault.pid)"; sleep 1; rm -rf /var/lib/vault /etc/xogta/vault-u* /run/xogta/handoff; mkdir /var/lib/vault; vault_up
su postgres -c "psql -p 5434 -d tokenization -qc 'TRUNCATE vault'"
sed '/vault secrets enable -path=secret/,$d' /tmp/custody.sh >/tmp/custody-cut.sh # it has initialised it, and made no key
CONFIRM=$(env sh /tmp/custody-cut.sh 2>&1); vault_up; rm -f /run/xogta/handoff # the power is cut
[ -e /etc/xogta/vault-unused ] || bad "custody: nothing says that this Vault was never used: $CONFIRM"
custody A=1 && grep -q "initialised again" /tmp/out && ok "custody: the next install begins again by itself" || bad "custody: an install cut before the hand-over"
. /tmp/keys; rm -f /etc/xogta/vault-unused # the operator has it now, and keys are made
su postgres -c "psql -p 5434 -d tokenization -qc 'INSERT INTO vault VALUES (1)'"; made=$(index)
# As v1.10.7 left it: keys in use, the unseal key on the host, and nothing with the operator.
custody "KEY=$KEY" && [ -n "$made" ] && . /tmp/keys && [ "$(index)" = "$made" ] && ok "custody: with the unseal key it makes itself another credential, and keeps the keys" || bad "custody: a hand-over that was lost"
vault operator generate-root -status >/dev/null 2>&1 && bad "custody: Vault still answers without a token" || ok "custody: and Vault asks for a token again"
[ "$(tail -n 2 /tmp/configs | xargs)" = "/run/xogta-vault-open.hcl usual" ] && grep -q "on-active=120.*systemctl restart vault" /tmp/timers && ok "custody: a timer closes it if the install cannot" || bad "custody: what closes it: $(tail -n 2 /tmp/configs | xargs)"
[ "$(VAULT_TOKEN=$ROOT vault list -format=json auth/token/accessors | jq length)" = 1 ] && ok "custody: no earlier root token is left" || bad "custody: earlier root tokens are left"
[ "$(grep -c 'without a token, for\|only with a token again\|a root token was made\|revoked an earlier' /tmp/journal)" -ge 4 ] && ok "custody: and all of it is in the journal" || bad "custody: the journal has: $(cat /tmp/journal)"
# Killed while it was open: the next install closes it first.
printf '[Service]\nExecStart=\nExecStart=vault server -config=/run/xogta-vault-open.hcl\n' >/run/systemd/system/vault.service.d/xogta-generate-root.conf
{ cat /etc/vault.hcl; echo 'enable_unauthenticated_access = ["generate-root"]'; } >/run/xogta-vault-open.hcl
custody "KEY=$KEY" "ROOT=$ROOT"; [ ! -e /run/xogta-vault-open.hcl ] && [ "$(tail -n 1 /tmp/configs)" = usual ] && ok "custody: what a killed install left open is closed by the next" || bad "custody: it is still open"
exit $fails
