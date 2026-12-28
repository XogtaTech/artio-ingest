#!/bin/sh
# The inside of vault-data-test.sh.
# shellcheck disable=SC2154 # what it sets
. /test/vault-box.sh
D=/var/lib/postgresql/$PG_VERSION P=/srv/pg/postgresql/$PG_VERSION
here() { su postgres -c "PGOPTIONS='-c synchronous_commit=local' psql -p ${2:-5432} -d keyring -qtAc \"$1\"" 2>/dev/null; }
# refuses <what> <words> <command>...: and no role ran.
refuses() { r_what=$1 r_words=$2; shift 2; if estate "$@"; then bad "$r_what: it went through"; else [ ! -s /tmp/installed ] && grep -q -- "$r_words" /tmp/out && ok "$r_what" || bad "$r_what"; fi; }
lib() { (. $E/lib.sh; . /etc/xogta/estate.conf; set +e; "$@"); }
copies() { find $P $D -maxdepth 1 \( -name '*.stale-*' -o -name '*.removing-*' -o -name '*.cloning' \) | sort | xargs; }

fresh; ok "a first install, with no cluster on either host"
[ ! -e /etc/xogta/opening-keyring ] && grep -q "is on its disk" /tmp/out && ok "everything was on the disk before the vault opened, and it says how long that took" || bad "a first install ended without opening the vault"
was=$(stat -c %i $P/keyring_standby); again 100/100 "an install over a healthy pair"
: >/tmp/no-greeting; estate rejoin keyring && grep -q "nothing to do" /tmp/out && ok "  and no host that greets at a login: the pair is in order" || bad "without a greeting"; rm /tmp/no-greeting
[ "$(stat -c %i $P/keyring_standby)" = "$was" ] && ok "  its standby follows, and is not copied again" || bad "a standby in order was copied again"

# What more than one section uses. Each section begins with a pair of its own, so that a part of them can run alone, as
# vault-data-parts.txt has them; the three on custody's Vault stay together.
minting() { for w in 1 2 3 4; do (i=0; while su postgres -c "psql -p 5432 -d keyring -qc 'INSERT INTO subject VALUES ($w$i)'" 2>/dev/null; do i=$((i + 1)); done) & done; }
kek_part() { (echo 'set -eu; . /estate/lib.sh; . /etc/xogta/secrets.env; PG_PORT=5432 ENVFILE=/etc/xogta/keyring.env primary_at='; part keyring '^ensure_user keyvault' '^# Before anything is touched'; part keyring '^sync \/etc\/xogta' '^if \[ ! -s "\$SECRETS\/api-token"') >/tmp/kek.sh; sh /tmp/kek.sh >/tmp/out 2>&1; }
older() { pg_ctlcluster $PG_VERSION keyring stop -m fast; mv $P/keyring /tmp/newer.$1; cp -a /tmp/older $P/keyring; pg_ctlcluster $PG_VERSION keyring start; }
message() { here "SELECT pg_logical_emit_message(false, '', repeat('x', $1))" >/dev/null; }
gap() { here "SELECT '$at'::pg_lsn - pg_current_wal_insert_lsn()"; }
# A record of the new history begins where the standby stopped: its log looks whole there.
# steered later: and the standby's checkpoint is later than its last commit, as on a vault that
# is idle. Then only the log itself tells.
steered() {
	for try in 1 2 3 4 5 6; do
		fresh; rm -rf /tmp/older /tmp/newer.*; pg_ctlcluster $PG_VERSION keyring stop -m fast; cp -a $P/keyring /tmp/older; pg_ctlcluster $PG_VERSION keyring start; sleep 6
		q 5432 'INSERT INTO subject SELECT generate_series(101, 200)'; q 5432 'UPDATE subject SET id = id'; sleep 1
		[ -z "${1:-}" ] || { sleep 2; q 5432 CHECKPOINT; sleep 1; q 5433 CHECKPOINT; sleep 1; (. $E/lib.sh; pg_stop_now keyring); } # a clean stop sends a record more
		at=$(q 5433 'SELECT pg_last_wal_replay_lsn()'); older $try; here 'ALTER SYSTEM SET autovacuum = off'; here 'SELECT pg_reload_conf()' >/dev/null
		was=$(gap); message 100; takes=$((was - $(gap) - 100)); [ "$takes" -lt 90 ] || takes=$((takes - 24)) # a page began in it
		while [ "$(gap)" -gt 1200 ]; do message 500; done
		pages=$(here "SELECT div('$at'::pg_lsn - '0/1', 8192) - div(pg_current_wal_insert_lsn() - '0/0', 8192)")
		message $(($(gap) - takes - 3 - 24 * pages))
		[ "$(gap)" != 0 ] || { here 'INSERT INTO subject SELECT generate_series(301, 320)'; here 'CREATE TABLE more AS SELECT generate_series(1, 20000)' >/dev/null; sleep 7; return 0; } # the server writes WAL of its own too: then again
	done
	bad "the test did not steer the WAL in $try tries: $(gap) bytes off"
}
until_state() { n=0; until [ "$(q $1 "$2")" = "$3" ] || [ $n -gt 60 ]; do n=$((n + 1)); sleep 0.5; done; }
# image: A is from an older one, and only B has 100 of the 200 rows.
image() {
	# Autovacuum commits by itself, and that primary would then have something of its own.
	fresh; q 5432 'ALTER SYSTEM SET autovacuum = off'; q 5432 'SELECT pg_reload_conf()' >/dev/null; rm -rf /tmp/older; pg_ctlcluster $PG_VERSION keyring stop -m fast; cp -a $P/keyring /tmp/older; pg_ctlcluster $PG_VERSION keyring start; until_state 5432 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'" 1
	q 5432 'INSERT INTO subject SELECT generate_series(101, 200)'; until_state 5433 'SELECT count(*) FROM subject' 200
	[ "${1:-}" != stopped ] || pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; older "image$(date +%s%N)"
}
says_log() { lib pg_facts "${1:-keyring_standby}" | grep '^log='; }
# steps <name>: the commands under that mark.
steps() { awk -v m="<!-- steps: $1 -->" '$0 == m { on = 1; next } on && /^    / { print substr($0, 5); had = 1; next } on && had && NF { exit }' /ESTATE.md; }

# Each section begins with /tmp as it is here, so that none meets what another left, whatever stands before it. Not so one that goes on
# from the one before: it says so in its first line, and is in the same part.
find /tmp -mindepth 1 -maxdepth 1 >/root/tmp-kept
clean_tmp() { find /tmp -mindepth 1 -maxdepth 1 | grep -vxFf /root/tmp-kept | while read -r ct_f; do rm -rf "$ct_f"; done; }

clean_tmp; echo "-- both databases gone, and a copy of the vault's files kept"
fresh; drop keyring keyring_standby; mkdir -p /work/estate-state/kr/copy-keyring
refuses "both databases gone, and a copy of the vault's files kept" "is of one it had" install
mv /work/estate-state/kr/copy-keyring /work/estate-state/kr/copy-keyring.20260101T000000Z
refuses "and a copy that was never put in its place" "is of one it had" install
rm -r /work/estate-state/kr/copy-keyring.*

clean_tmp; echo "-- what a replaced side leaves"
fresh # the databases were dropped above
q 5432 "CREATE TABLE dek (id int, ct text); INSERT INTO dek VALUES (1, 'WRAPPED-KEY-OF-SOMEBODY')"; q 5432 CHECKPOINT; sleep 1
minting; sleep 2
if estate promote keyring && [ -z "$(copies)" ]; then ok "a promote while people are taken leaves nothing"; else bad "a promote while people are taken left: $(copies)"; fi
wait
q 5433 "UPDATE dek SET ct = NULL"; q 5433 'VACUUM FULL dek' >/dev/null; q 5433 CHECKPOINT
estate promote keyring && [ -z "$(copies)" ] && ok "and so does the way back" || bad "the way back left: $(copies)"
left=$(grep -rl WRAPPED-KEY-OF-SOMEBODY /srv/pg /var/lib/postgresql /var/lib/keyring /work /tmp /etc/xogta /root 2>/dev/null | grep -v "^$P/keyring/\|^$P/keyring_standby/\|^$D/keyring/\|^$D/keyring_standby/\|^/tmp/out$" | xargs)
[ -z "$left" ] && ok "the key of somebody erased is in no copy outside the pair" || bad "a key of somebody erased is in: $left"
grep -q "removing $P/keyring" /work/estate-state/fence-audit.log && ok "and what was removed is in the audit log" || bad "the audit log does not name what was removed"
# Copies with one fault each stay, are listed, and go by name.
fresh
copy() { [ ! -e "$P/$1" ] || return 1; cp -a "$P/$2" "$P/$1"; }
pg_ctlcluster $PG_VERSION keyring stop -m immediate; copy keyring.stale-20260101T000001Z keyring; pg_ctlcluster $PG_VERSION keyring start; sleep 2
pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; copy keyring_standby.stale-20260101T000002Z keyring_standby; pg_ctlcluster $PG_VERSION keyring_standby start; sleep 2
copy keyring_standby.stale-20260101T000003Z keyring_standby.stale-20260101T000002Z; mv $P/keyring_standby.stale-20260101T000003Z/pg_wal /tmp/gone; mkdir $P/keyring_standby.stale-20260101T000003Z/pg_wal; chown postgres $P/keyring_standby.stale-20260101T000003Z/pg_wal
pg_createcluster $PG_VERSION elsewhere -p 5999 >/dev/null; mv $D/elsewhere $P/keyring.stale-20260101T000004Z; rm -rf /etc/postgresql/$PG_VERSION/elsewhere
copy keyring_standby.stale-20260101T000005Z keyring_standby.stale-20260101T000002Z; mkdir -p /srv/pg/other; ln -s /srv/pg/other $P/keyring_standby.stale-20260101T000005Z/pg_tblspc/16999
estate verify; n=$(sed -n 's/^ *copy  *[^:]*:\([^,]*\),.* An erasure is not complete while this copy exists.*/\1/p' /tmp/out | sort -u | grep -c .); [ "$n" = 5 ] && ok "verify lists each copy, and what it means for an erasure" || bad "verify lists $n copies of 5"
estate discard-copies keyring
[ "$(copies)" = "$P/keyring.stale-20260101T000001Z $P/keyring.stale-20260101T000004Z $P/keyring_standby.stale-20260101T000003Z $P/keyring_standby.stale-20260101T000005Z" ] && ok "discard-copies takes the one that holds nothing, and no other" || bad "discard-copies left $(copies)"
grep -q "not shut down cleanly" /tmp/out && grep -q "of another database" /tmp/out && ok "and says why each of the others stays" || bad "why the others stay"
copy keyring_standby.kept-20260101T000006Z keyring_standby.stale-20260101T000003Z; estate discard-copies keyring; [ -d $P/keyring_standby.kept-20260101T000006Z ] && grep -q "set aside by hand" /tmp/out && ok "nor one that a person set aside" || bad "a directory set aside by hand went"
estate discard-copies keyring $P/keyring_standby.kept-20260101T000006Z; [ ! -e $P/keyring_standby.kept-20260101T000006Z ] && ok "  which goes when it is named" || bad "a directory set aside by hand stays"
estate discard-copies keyring $P/keyring.stale-20260101T000001Z; case $(copies) in *000001Z* ) bad "a copy that was named stays" ;; * ) ok "one that is named goes" ;; esac
estate discard-copies keyring $P/keyring_standby.stale-20260101T000005Z; [ -d $P/keyring_standby.stale-20260101T000005Z ] && ok "but none with files elsewhere" || bad "a copy with a tablespace went"
rm -f $P/keyring_standby.stale-20260101T000005Z/pg_tblspc/16999; pg_ctlcluster $PG_VERSION keyring_standby stop
estate discard-copies keyring $P/keyring_standby.stale-20260101T000005Z && bad "a copy went while the pair is not in order" || { [ -d $P/keyring_standby.stale-20260101T000005Z ] && ok "and none while the pair is not in order" || bad "a copy went while the pair is not in order"; }
pg_ctlcluster $PG_VERSION keyring_standby start; sleep 2; mv $P/keyring_standby.stale-20260101T000005Z $P/keyring_standby.removing-20260101T000005Z
estate promote keyring; case $(copies) in *removing* ) bad "a removal that was cut short is not finished" ;; * ) ok "a removal that was cut short is finished by the next" ;; esac

clean_tmp; echo "-- cut in the first install"
fresh; rows0() { [ "$(q 5432 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'")" = 1 ] && [ "$(q 5433 'SELECT pg_is_in_recovery()')" = t ] && [ ! -e /etc/xogta/opening-keyring ]; }
begun() { drop keyring keyring_standby; rm -f /etc/xogta/keyring/* /etc/xogta/keyring*.env; : >/etc/xogta/opening-keyring; }
# As after a cut in the package step: dpkg is content, and the certificate that a new
# cluster is pointed at is empty.
: >/etc/ssl/certs/ssl-cert-snakeoil.pem; : >/etc/ssl/private/ssl-cert-snakeoil.key
begun; estate install && rows0 && ok "before there was a database, the distribution's certificate empty" || bad "cut before there was a database"
# What pg_createcluster takes the include of conf.d from, empty for good.
cc=/etc/postgresql-common/createcluster.conf; cp -p $cc /tmp/cc; : >$cc
ours() { [ "$(su postgres -c "psql -p $1 -Atqc \"SELECT current_setting('ssl') || (SELECT count(*) > 0 FROM pg_settings WHERE sourcefile LIKE '%/conf.d/%')\"")" = ontrue ]; }
begun; estate install && rows0 && ours 5432 && ours 5433 && ok "createcluster.conf empty: both sides run with our settings all the same" || bad "createcluster.conf empty: $(grep -c include_dir /etc/postgresql/$PG_VERSION/keyring*/postgresql.conf | xargs)"
# A vault that was made so by an earlier release, and runs.
make-ssl-cert generate-default-snakeoil --force-overwrite # it was emptied above, and without our settings Postgres needs it
fresh; bare() { for c in "$@"; do sed -i '/^include_dir/d' /etc/postgresql/$PG_VERSION/$c/postgresql.conf; echo "listen_addresses = '*'" >>/etc/postgresql/$PG_VERSION/$c/postgresql.conf; pg_ctlcluster $PG_VERSION $c restart; done; sleep 6; ! ours 5433 || bad "the test made no cluster without our settings"; }
bare keyring keyring_standby; estate verify; [ "$(grep -c "NONE OF THE SETTINGS IN" /tmp/out)" -ge 2 ] && ok "a vault that runs without them: verify says so" || bad "verify of a vault without our settings"
again 100/100 "  an install mends it"; ours 5432 && ours 5433 && ok "  on both sides" || bad "an install left a side without our settings"
bare keyring keyring_standby; estate promote keyring && bad "a standby that does not follow took over"; estate rejoin keyring && ours 5432 && ours 5433 && [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && ok "  and so does rejoin, as promote says" || bad "rejoin of a vault without our settings"
bare keyring_standby; estate promote keyring && ours 5432 && ours 5433 && [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && ok "  and promote, of a standby without them" || bad "promote of a standby without our settings"
cp -p /tmp/cc $cc
begun; pg_createcluster $PG_VERSION keyring -p 5432 >/dev/null; : >/etc/postgresql/$PG_VERSION/keyring/start.conf; : >/etc/postgresql/$PG_VERSION/keyring/postgresql.conf; : >$D/keyring/PG_VERSION
estate install && rows0 && ok "after pg_createcluster, with its files empty" || bad "cut after pg_createcluster"
begun; pg_createcluster $PG_VERSION keyring -p 5432 >/dev/null; mkdir -p $P; cp -a $D/keyring $P/keyring.moving; rm $P/keyring.moving/PG_VERSION
estate install && rows0 && ok "while its directory was moved" || bad "cut while its directory was moved"
fresh; kek=$(cat /etc/xogta/keyring/kek); : >/etc/xogta/opening-keyring; rm /etc/xogta/keyring/kek-restricted
if estate install; then bad "a vault with rows was begun again"; else [ "$(rows 5432)" = 100 ] && [ "$(rows 5433)" = 100 ] && ok "a vault with rows is not begun again, whatever the mark says" || bad "a vault with rows: $(rows 5432)/$(rows 5433)"; fi
q 5432 'DROP TABLE subject'; sleep 1; estate install && rows0 && [ "$(cat /etc/xogta/keyring/kek)" = "$kek" ] && [ -s /etc/xogta/keyring/kek-restricted ] && ok "one KEK of the two: it is kept, and the other made" || bad "one KEK of the two"
# What pg_createcluster writes, empty after a cut, on a vault in use.
fresh; pg_ctlcluster $PG_VERSION keyring stop; for f in start.conf environment pg_ctl.conf pg_ident.conf; do : >/etc/postgresql/$PG_VERSION/keyring/$f; done; : >$D/keyring/server.crt; : >/var/lib/keyring/tls.crt
estate rejoin keyring && [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && [ "$(cat /etc/postgresql/$PG_VERSION/keyring/start.conf)" = auto ] && cmp -s /etc/xogta/tls/host.crt /var/lib/keyring/tls.crt && ok "rejoin puts right the files that a power cut emptied beside the data" || bad "files emptied beside the data"
# A package that was being installed.
mkdir -p /tmp/deb/DEBIAN; printf 'Package: half-done\nVersion: 1\nArchitecture: all\nMaintainer: t\nDescription: t\n' >/tmp/deb/DEBIAN/control; dpkg-deb -b /tmp/deb /tmp/half.deb >/dev/null; dpkg --unpack /tmp/half.deb >/dev/null 2>&1
(. $E/lib.sh; apt_quiet() { :; }; pkg_install jq) >/tmp/out 2>&1; dpkg -s half-done | grep -q "install ok installed" && ok "a package that was half installed is finished first" || bad "a package that was half installed"
# Ubuntu updates itself in the first minutes after a boot, and has the lock then.
locked() { python3 -c 'import fcntl, sys, time; f = open("/var/lib/dpkg/lock-frontend", "w"); fcntl.lockf(f, fcntl.LOCK_EX); time.sleep(float(sys.argv[1]))' "$1" & sleep 1; }
locked 7; (. $E/lib.sh; apt_quiet() { :; }; pkg_install jq) >/tmp/out 2>&1 && grep -q "waiting for whoever installs packages here now: dpkg: error: dpkg frontend lock was locked by another process with pid" /tmp/out && ok "somebody else installs packages: it waits, and says for whom" || bad "a lock of dpkg that is let go"; wait
locked 20; (. $E/lib.sh; apt_quiet() { :; }; export PKG_LOCK_TRIES=1; pkg_install jq) >/tmp/out 2>&1 && bad "a lock of dpkg that stays: it went on" || { grep -q "held the lock of dpkg for 5 seconds, so no package was installed" /tmp/out && ! grep -q "could not be finished" /tmp/out && ok "  and when that takes too long, it says so" || bad "a lock of dpkg that stays"; }; wait
# No package archive answers.
(. $E/lib.sh; apt_quiet() { [ "$1" = update ] || { echo "E: Unable to fetch some archives" >&2; return 100; }; }; pkg_install jq openssl; echo went on) >/tmp/out 2>&1; grep -q "went on" /tmp/out && grep -q "jq openssl.*goes on with the versions that are here" /tmp/out && ok "no package archive answers, and all packages are here: it goes on, and says so" || bad "packages that are here, and no archive"
(. $E/lib.sh; set -e; apt_quiet() { [ "$1" = update ] || return 100; }; pkg_install jq not-there; echo went on) >/tmp/out 2>&1; grep -q "went on" /tmp/out && bad "a package that is not here: it went on" || ok "  one that is not here ends it"
# Both at once, on a vault in use: a package half installed, and the primary's directory torn.
fresh; mkdir -p /tmp/deb2/DEBIAN; sed 's/half-done/half-too/' /tmp/deb/DEBIAN/control >/tmp/deb2/DEBIAN/control; dpkg-deb -b /tmp/deb2 /tmp/half2.deb >/dev/null; dpkg --unpack /tmp/half2.deb >/dev/null 2>&1
pg_ctlcluster $PG_VERSION keyring stop -m immediate; find $P/keyring/ -type f \( -name PG_VERSION -o -name '1*' \) -exec truncate -cs 0 {} +
if estate install; then bad "an install over a torn primary"; else
	grep -q "Run estate.sh promote keyring" /tmp/out && estate promote keyring && estate promote keyring && again 100/100 "a package half installed and a torn primary at once: promote, as install says, and back" || bad "a torn primary and a half installed package"
fi
(. $E/lib.sh; apt_quiet() { :; }; pkg_install jq) >/tmp/out 2>&1; dpkg -s half-too | grep -q "install ok installed" && ok "  and the package is finished" || bad "the package beside a torn primary"
# An archive's key that the same cut left empty.
: >/usr/share/keyrings/pgdg.gpg; echo 'deb [signed-by=/usr/share/keyrings/pgdg.gpg] https://apt.example.invalid/ x main' >/etc/apt/sources.list.d/pgdg.list
gpg --batch --quiet --passphrase '' --quick-gen-key t@example.invalid default default never 2>/dev/null; gpg --armor --export t@example.invalid >/tmp/pub.asc
(. $E/lib.sh; curl() { cat /tmp/pub.asc; }; apt_quiet() { [ ! -e /etc/apt/sources.list.d/pgdg.list ] || [ -s /usr/share/keyrings/pgdg.gpg ] || { echo "apt met an empty key"; return 1; }; }
	pkg_install jq && apt_source pgdg https://x/key "deb [SIGNED] https://apt.example.invalid/ x main") >/tmp/out 2>&1
[ -s /usr/share/keyrings/pgdg.gpg ] && grep -q "signed-by=/usr/share/keyrings/pgdg.gpg" /etc/apt/sources.list.d/pgdg.list && ok "a package archive's key that was left empty is fetched again" || bad "an archive's empty key"
# The other half of the pair does not wait for one that failed.
mkdir -p /run/xogta; echo "the keyring role on kr failed" >/run/xogta/failed-keyring
# shellcheck disable=SC2034 # read in lib.sh
(. $E/lib.sh; sleep() { :; }; OF_VAULT=keyring; pg_wait_attached 5999 300) >/tmp/out 2>&1 && bad "it waits for one that failed" || { grep -q "role on kr failed" /tmp/out && ok "one half does not wait for the other when that has failed" || bad "the other half failed"; }
rm /run/xogta/failed-keyring

clean_tmp; echo "-- a commit that waits for a standby"
fresh; pg_ctlcluster $PG_VERSION keyring_standby stop
(su postgres -c "psql -p 5432 -d keyring -qc 'INSERT INTO subject VALUES (9001)'" >/dev/null 2>&1; echo $? >/tmp/waited) & sleep 1
(. $E/lib.sh; . /etc/xogta/estate.conf; . /test/pg-tune-stub.sh; pg_create_primary keyring 5432 pw 127.0.0.3/32; pg_tls keyring; pg_app_role 5432 keyring keyvault_app pw2) >/tmp/out 2>&1 || bad "the installer's own statements"
sleep 1; [ ! -e /tmp/waited ] && ok "an install does not let it report success, and its own statements do not wait" || bad "a commit that waited returned $(cat /tmp/waited)"
pkill -f 'INSERT INTO subject VALUES .9001' 2>/dev/null; pg_ctlcluster $PG_VERSION keyring_standby start; wait; rm -f /tmp/waited

clean_tmp; echo "-- a standby that comes back while rows are written without a pause"
# Its primary refuses it for some seconds, so that it is asked for the first time before it follows, and again after.
comes_back() { # comes_back <the primary's port> <the standby's>
	q $2 "ALTER SYSTEM SET wal_retrieve_retry_interval = '300ms'"; q $2 'SELECT pg_reload_conf()' >/dev/null
	rm -f /tmp/enough; for w in 1 2 3; do (while [ ! -e /tmp/enough ]; do here "INSERT INTO subject SELECT 7 FROM generate_series(1, 20)" $1; done) & done
	wrong=0; for cb_i in $(seq 1 12); do
		here 'ALTER ROLE replicator NOLOGIN' $1; q $1 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null
		(sleep "$((1 + cb_i % 4)).$((cb_i % 10))"; here 'ALTER ROLE replicator LOGIN' $1) & back=$!
		estate verify; wait $back; ! grep -q "back from an older image\|separate ways\|systemctl stop\|Run estate.sh promote\|has more log" /tmp/out || { wrong=$((wrong + 1)); cp /tmp/out /tmp/wrong; }
	done
	: >/tmp/enough; wait; [ $wrong = 0 ] || cp /tmp/wrong /tmp/out
}
fresh; comes_back 5432 5433; [ $wrong = 0 ] && grep -q "keyring_standby follows it" /tmp/out && ok "asked twelve times, it is never said to have rows that the primary lacks" || bad "a pair in order is said not to be, $wrong times of 12"
estate promote keyring || bad "promote"; comes_back 5433 5432; [ $wrong = 0 ] && grep -q "keyring follows it" /tmp/out && ok "  and not with the primary on the other host" || bad "a pair in order on the other host is said not to be, $wrong times of 12"

clean_tmp; echo "-- below estate.sh: the clone itself"
fresh
clone() { (. $E/lib.sh; . /etc/xogta/estate.conf; . /test/pg-tune-stub.sh; sleep() { :; }; pg_create_standby keyring_standby 5433 127.0.0.1 "$1" pw) >/tmp/out 2>&1; }
drop keyring
clone 5432 && bad "cloned from nothing" || { [ "$(rows 5433)" = 100 ] && grep -q "does not answer" /tmp/out && ok "a standby is kept while its primary does not answer" || bad "a standby whose primary does not answer"; }
(. $E/lib.sh; . /etc/xogta/estate.conf; . /test/pg-tune-stub.sh; pg_create_primary keyring 5432 pw; pg_tls keyring; pg_ctlcluster $PG_VERSION keyring restart) >/dev/null 2>&1
clone 5432; [ "$(rows 5433)" = 100 ] && grep -q "is another" /tmp/out && ok "a standby is kept beside another database" || bad "a standby beside another, empty database"
fresh; must estate promote keyring; clone 5432; [ "$(q 5433 'SELECT pg_is_in_recovery()')" = f ] && grep -q "failed over to it" /tmp/out && ok "and a promoted one is not made a standby again" || bad "a promoted one was replaced"
# As in a first install, whose primary is up later than the standby's host asks. Root is where postgres may not go.
fresh; drop keyring_standby; pg_ctlcluster $PG_VERSION keyring stop; ! su postgres -c 'cd /root' 2>/dev/null || bad "postgres may go to /root, so this shows nothing"
(sleep 3; pg_ctlcluster $PG_VERSION keyring start) & (cd /root; . $E/lib.sh; . /etc/xogta/estate.conf; . /test/pg-tune-stub.sh; sleep() { command sleep 1; }; export PG_BASEBACKUP_TRIES=60; pg_create_standby keyring_standby 5433 127.0.0.1 5432 pw) >/tmp/out 2>&1; rc=$?; wait
[ $rc = 0 ] && grep -q "waiting for 127.0.0.1:5432" /tmp/out && [ "$(rows 5433)" = 100 ] && ok "a copy whose first try comes too early is made at a later one" || bad "a copy whose first try comes too early: $rc"

clean_tmp; echo "-- a primary from an older image, and the log of its standby"
steered; (. $E/lib.sh; . /etc/xogta/estate.conf; pg_facts keyring_standby) >/tmp/out 2>&1
grep -qx log=lost /tmp/out && ok "a log that was written over is known, also where a record of the other history begins at the same place" || bad "a log that was written over"
steered later; lib pg_facts keyring_standby >/tmp/out
# shellcheck disable=SC2034 # read by pg_wal_read
(. $E/lib.sh; lg_did=$at lg_cp=0/0 lg_redo=0/0 lg_time=""; pg_wal_read $P/keyring_standby 1 "$(printf '0/%X000000' $((0x${at#*/} / 16777216)))" && [ "$lg_leads" = yes ]) || bad "the test: no record of the other history ends where the standby is ($at)"
grep -qx log=lost /tmp/out && ok "  and on a vault that was idle after its last checkpoint" || bad "a log written over after an idle standby's checkpoint: $(grep '^log=' /tmp/out)"

clean_tmp; echo "-- a promotion that fails, and a log lost at the wrong moment"
PROMOTE_TRIES=3; export PROMOTE_TRIES
fresh; : >/tmp/no-promote
if estate promote keyring; then bad "a promotion without effect"; else [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && [ "$(q 5432 'SELECT pg_is_in_recovery()')" = f ] && grep -q "is the primary as before" /tmp/out && ok "of a pair in order: the old primary and the services are back" || bad "a promotion without effect: rows $(rows 5432)/$(rows 5433)"; fi
rm /tmp/no-promote
for b in running stopped; do
	image $b; : >/tmp/no-promote
	if estate promote keyring; then bad "a promotion without effect, B $b"; else
		pg_lsclusters -h | grep -q "keyring  *5432 down" && grep -q "Do not start keyring\." /tmp/out && ok "of a standby that is ahead ($b): the older primary stays stopped, and it says why" || bad "an older primary after a failed promotion, B $b: $(pg_lsclusters -h | awk '{ print $2, $4 }' | xargs)"
	fi
	rm /tmp/no-promote
	# As when its host starts again.
	pg_ctlcluster $PG_VERSION keyring start; sleep 8; (. $E/lib.sh; . /etc/xogta/estate.conf; pg_facts keyring_standby) >/tmp/facts
	grep -qx log=ok /tmp/facts && grep -qx follows=no /tmp/facts && ok "  started all the same, it does not reach the standby, whose log is whole" || bad "an older primary that starts again, B $b: $(xargs </tmp/facts)"
	estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 200/200 ] && ok "  and promote again, as it says, has every row" || bad "promote again, B $b: rows $(rows 5432)/$(rows 5433)"
done
image running
printf "su postgres -c \"PGOPTIONS='-c synchronous_commit=local' psql -p 5432 -d keyring -qc 'CREATE TABLE more AS SELECT generate_series(1, 20000)'\"; sleep 8\n" >/tmp/at-fence
if estate promote keyring; then bad "a log lost before the fence"; else
	[ "$(rows 5433)" = 200 ] && pg_lsclusters -h | grep -q "keyring  *5432 down" && grep -q "URGENT" /tmp/out && ok "a log that is lost before the primary is stopped: its standby runs on, and how to save its rows is said" || bad "a log lost before the fence: B has $(rows 5433), $(pg_lsclusters -h | awk '{ print $2, $4 }' | xargs)"
fi
unset PROMOTE_TRIES

clean_tmp; echo "-- a question that fails is no answer"
fresh; at=$(q 5432 'SELECT pg_current_wal_flush_lsn()'); first=$at; q 5432 'INSERT INTO subject SELECT generate_series(101, 200)'; sleep 1; end=$(q 5432 'SELECT pg_current_wal_flush_lsn()')
# What the primary wrote of a record that is not whole yet is up to the start of a page.
part_of() { q 5432 CHECKPOINT; at=$(q 5432 'SELECT pg_current_wal_insert_lsn()'); here "SELECT pg_logical_emit_message(false, '', repeat('x', 30000), true)" >/dev/null; sleep 1; lib pg_tail $P/keyring 1 "$at" "$(here "SELECT '$at'::pg_lsn - ('$at'::pg_lsn - '0/0') % 8192 + 16384")" 5432; }
[ "$(lib pg_tail $P/keyring 1 "$at" "$end" 5432 | head -n 1)" = commits=1 ] && ok "a log that is read to its end counts its commits" || bad "pg_tail: $(lib pg_tail $P/keyring 1 "$at" "$end" 5432)"
part=$(part_of); [ "$part" = commits=0 ] && ok "  also when that end is in the middle of a record" || bad "pg_tail up to the middle of a record: $part"
: >/tmp/no-waldump
[ "$(lib pg_tail $P/keyring 1 "$at" "$end" 5432 | head -n 1)" = commits=unknown ] && ok "with a pg_waldump that fails, how many commits is unknown" || bad "pg_waldump fails: $(lib pg_tail $P/keyring 1 "$at" "$end" 5432)"
for c in keyring keyring_standby; do lib pg_facts $c >/tmp/out; grep -qx kind=unread /tmp/out && grep -q "Input/output error" /tmp/out && ok "  and $c is unread, not damaged, and why" || bad "facts of $c with a pg_waldump that fails"; done
for w in promote rejoin install "discard-copies"; do cmd="$w keyring"; [ $w != install ] || cmd=install; was=$(stat -c %i $P/keyring $P/keyring_standby | xargs); if estate $cmd; then bad "$w went through"; else [ "$(stat -c %i $P/keyring $P/keyring_standby | xargs) $(rows 5432)/$(rows 5433)" = "$was 200/200" ] && grep -q "could not be read" /tmp/out && ! grep -q "powered-off\|kept-" /tmp/out && ok "  $w changes nothing, and says so" || bad "$w with a pg_waldump that fails"; fi; done
rm /tmp/no-waldump
# A full disk under the temporary files.
pg_ctlcluster $PG_VERSION keyring stop; pg_ctlcluster $PG_VERSION keyring_standby stop
head -c 4G /dev/zero >/dev/shm/full 2>/dev/null; full=$(TMPDIR=/dev/shm lib pg_tail $P/keyring 1 "$first" "$end" 2>/tmp/out | head -n 1); rm /dev/shm/full
[ "$full" = commits=1 ] && ok "a full disk under the temporary files hides no commit" || bad "a full disk under the temporary files: $full"
: >/tmp/no-lsclusters
[ "$(lib pg_facts keyring | head -n 1)" = kind=unread ] && ok "without a list of clusters, what is there is unread, and not nothing" || bad "without a list of clusters: $(lib pg_facts keyring)"
lib pg_set_aside keyring >/tmp/out 2>&1; [ -s $P/keyring/PG_VERSION ] && [ -z "$(copies)" ] && ok "  nothing is set aside" || bad "without a list of clusters its files went: $(copies)"
cp -a $P/keyring $P/keyring.stale-20260101T000001Z; lib pg_remove_copy $P/keyring.stale-20260101T000001Z >/tmp/out 2>&1; [ -s $P/keyring.stale-20260101T000001Z/PG_VERSION ] && ok "  and no copy removed" || bad "without a list of clusters a copy went"
rm /tmp/no-lsclusters; pg_ctlcluster $PG_VERSION keyring start; pg_ctlcluster $PG_VERSION keyring_standby start; sleep 3
# A copy with a commit of its own, and the log of it cannot be read.
pg_ctlcluster $PG_VERSION keyring_standby stop; here 'INSERT INTO subject VALUES (900)'; pg_ctlcluster $PG_VERSION keyring stop; rm -rf $P/keyring.stale-20260101T000001Z; cp -a $P/keyring $P/keyring.stale-20260101T000001Z; pg_ctlcluster $PG_VERSION keyring start; pg_ctlcluster $PG_VERSION keyring_standby start; sleep 3
: >/tmp/no-waldump; estate discard-copies keyring; rm /tmp/no-waldump; [ -d $P/keyring.stale-20260101T000001Z ] && ok "a copy whose log cannot be read stays" || bad "a copy whose log could not be read went"
echo "127.0.0.3 ACT=copies" >/tmp/quiet
estate discard-copies keyring && bad "discard-copies ends well though a host did not answer" || { grep -q "kr-sb did not say whether it has copies" /tmp/out && ok "a host that does not say what copies it has is named" || bad "discard-copies with a silent host"; }
echo "127.0.0.3 ACT=copies" >/tmp/quiet; estate verify && bad "verify passes though a host did not say what copies it has" || { grep -q "kr-sb did not say whether it has copies" /tmp/out && ok "  by verify too" || bad "verify with a silent host"; }
rm -rf $P/keyring.stale-*
: >/tmp/no-psql; [ "$(lib pg_facts keyring_standby | grep '^log=')" = log=unknown ] && ok "whether a standby that takes no connection has its log is unknown" || bad "a standby that takes no connection: $(lib pg_facts keyring_standby)"
[ "$(lib pg_facts keyring_standby | grep '^follows=')" = follows=unknown ] && [ -n "$(lib pg_facts keyring_standby | sed -n 's/^followswhy=failed: //p')" ] && ok "  and whether it follows is unknown, with the reason, and not \"no\"" || bad "a standby that cannot be asked: $(lib pg_facts keyring_standby)"; rm /tmp/no-psql
[ "$(lib pg_facts keyring_standby | grep '^follows=')/$(lib pg_facts keyring | grep '^attached=')" = follows=streaming/attached=sync ] && ok "  and both sides say that it follows when they can be asked" || bad "a pair in order: $(lib pg_facts keyring_standby) $(lib pg_facts keyring)"
# What an install that never opened the vault left, and it cannot be told what is in it.
: >/etc/xogta/opening-keyring; : >/tmp/no-waldump; lib pg_begin_again keyring 5432 >/tmp/out 2>&1; rm /tmp/no-waldump
[ -s $P/keyring/PG_VERSION ] && grep -q "could not be read: .*It was not touched" /tmp/out && ok "a database that an install left and that cannot be read is not begun again" || bad "a database that cannot be read was begun again"
: >/tmp/no-psql; lib pg_begin_again keyring 5432 >/tmp/out 2>&1; rm /tmp/no-psql; [ -n "$(find $P -maxdepth 1 -name 'keyring.stale-*')" ] && ok "  and one that takes no connection stays beside the new one" || bad "a database that takes no connection was removed"
rm -f /etc/xogta/opening-keyring
fresh; echo "127.0.0.3 ACT=sums" >/tmp/after-install
estate install && [ ! -e /tmp/quiet ] && [ ! -e /tmp/after-install ] && ! grep -q "could not be read" /tmp/out && ok "a host silent once at the end of an install is asked again" || bad "a host silent once at the end of an install"
printf '127.0.0.3 ACT=sums\n127.0.0.3 ACT=sums\n' >/tmp/after-install
estate install && grep -q "whether its two sides are in order could not be read" /tmp/out && ok "a host silent at the end of an install: it says so, and the rest of the install goes on" || bad "a host silent at the end of an install"
# In the middle of a promote, with the services stopped and the old primary fenced.
fresh; printf 'echo "127.0.0.3 ACT=sums" >/tmp/quiet\n' >/tmp/at-fence
if estate promote keyring; then bad "a comparison that failed before the promotion"; else
	[ "$(rows 5432)/$(rows 5433)/$(q 5432 'SELECT pg_is_in_recovery()')" = 100/100/f ] && grep -q "keyring is the primary as before, and the services run on it" /tmp/out && ok "a host silent once before the promotion: the old primary and the services are back" || bad "a host silent before the promotion: rows $(rows 5432)/$(rows 5433)"
fi
until_state 5432 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'" 1; echo "127.0.0.2 ACT=sums" >/tmp/after-promote
if estate promote keyring; then bad "a comparison that failed after the promotion"; else
	[ "$(q 5433 'SELECT pg_is_in_recovery()')" = f ] && grep -q "the vault serves nobody until you run estate.sh rejoin keyring" /tmp/out && ok "and once after it: it says that the vault is stopped" || bad "a host silent after the promotion"
fi
estate rejoin keyring && [ "$(rows 5432)/$(rows 5433)/$(q 5432 'SELECT pg_is_in_recovery()')" = 100/100/t ] && grep -q "@127.0.0.3:5433" /etc/xogta/keyring/dsn && ok "  and rejoin, as it says, ends in order" || bad "rejoin after that: rows $(rows 5432)/$(rows 5433)"

clean_tmp; echo "-- an older image, and the network between the two hosts is cut"
image stopped; : >/tmp/cut
for w in "promote keyring" verify; do
	if estate $w; then bad "$w with the network cut"; else [ "$(rows 5432)/$(rows 5433)" = 100/ ] && grep -q "kr and kr-sb do not reach each other" /tmp/out && ok "$w says so, and changes nothing" || bad "$w with the network cut: rows $(rows 5432)/$(rows 5433)"; fi
done
stops=$(sed -n 's/.*First stop the older side, on kr as root: \(systemctl stop .* -m immediate\)\. Then give the network back.*/\1/p' /tmp/out | head -n 1)
[ -n "$stops" ] && sh -c "$stops" >>/tmp/out 2>&1; rm /tmp/cut
estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 200/200 ] && ok "  and after what it says to do, promote has every row" || bad "promote after the network is back: rows $(rows 5432)/$(rows 5433)"

clean_tmp; echo "-- an ordinary week"
fresh; sed '/^case ${1:-} in$/,$d' $E/estate.sh >/tmp/part.sh
for p in 5432 5433; do for s in "max_wal_size = '64MB'" "min_wal_size = '32MB'" "checkpoint_timeout = '30s'"; do q $p "ALTER SYSTEM SET $s"; done; q $p 'SELECT pg_reload_conf()' >/dev/null; done
# zeros <cluster>: a segment for later, filled with zeros, that the disk lists before any other.
zeros() {
	z_l=$(find "$P/$1/pg_wal" -maxdepth 1 -name '0*' ! -name '*.history' ! -name '*.partial' | sort | tail -n 1); z_n=$(printf '%d' "0x${z_l##*000000}")
	for z_i in $(seq 2 200); do
		z_f="$P/$1/pg_wal/$(printf '0000000100000000%08X' $((z_n + z_i)))"; su postgres -c "truncate -s 16777216 $z_f"
		[ "$(find "$P/$1/pg_wal" -maxdepth 1 -name '0*' ! -name '*.history' -printf '%f\n' | head -n 1)" != "${z_f##*/}" ] || return 0
		rm "$z_f"
	done
	return 1
}
zeros keyring && zeros keyring_standby && estate rejoin keyring && grep -q "nothing to do" /tmp/out && ok "a log file for later, filled with zeros, that the disk lists first: the pair is in order" || bad "with a log file full of zeros"
ls $P/keyring/pg_wal >/dev/null; [ -z "$(find /tmp -maxdepth 1 -name 'tmp.*' -type d -user root 2>/dev/null)" ] && ok "  and nothing of the look is left in /tmp" || bad "left in /tmp: $(ls -d /tmp/tmp.*)"
# A commit that ends where a page of the log ends: pg_waldump says no end then.
edge() {
	for _ in $(seq 1 30); do
		e_a=$(q 5432 "SELECT pg_current_wal_insert_lsn() - '0/0'"); here "SELECT pg_logical_emit_message(true, '', repeat('x', 1000))" >/dev/null; e_b=$(q 5432 "SELECT pg_current_wal_insert_lsn() - '0/0'")
		[ $((e_a / 8192)) = $((e_b / 8192)) ] && [ $((e_b % 8192 + e_b - e_a)) -lt 8000 ] || continue
		e_len=$((1000 + 8192 - (e_b % 8192) - (e_b - e_a)))
		here "SELECT pg_logical_emit_message(true, '', repeat('x', $e_len))" >/dev/null; e_end=$(q 5432 'SELECT pg_current_wal_flush_lsn()')
		[ "$(q 5432 "SELECT ('$e_end'::pg_lsn - '0/0') % 8192")" != 0 ] || return 0
	done
	return 1
}
# Postgres writes a record of its own every fifteen seconds. One that came between is tried again.
for e_try in 1 2 3; do
	edge || { found="no commit that ends with a page"; break; }
	(. $E/lib.sh; pg_stop_now keyring_standby; pg_stop_now keyring); found=$(lib pg_position $P/keyring | cut -d' ' -f2)
	own=$(lib pg_wal_dump $P/keyring 1 "$e_end" -n 1 2>/dev/null | grep -c RUNNING_XACTS)
	pg_ctlcluster $PG_VERSION keyring start; pg_ctlcluster $PG_VERSION keyring_standby start; sleep 3
	[ "$found" != "$e_end" ] && [ "$own" = 1 ] && [ "$e_try" -lt 3 ] || break
done
[ "$found" = "$e_end" ] && ok "a commit that ends with a page of the log is in it, read from the files" || bad "the log ends at $e_end, and is read as: $found"
# asked <how many>: the whole state, that often, and what was said of it, counted.
cat >/tmp/ask.sh <<'X'
. /tmp/part.sh
RELEASE_LIB=$(cat /estate/lib.sh); load_inventory
for _ in $(seq 1 "$1"); do (pair_state keyring; echo "LOOK=$LOOK CAN=$CAN: $SAY") 2>&1 | tail -n 1; done
X
asked() { (cd /work && sh /tmp/ask.sh "$1") | sed -e 's/[0-9A-F]*\/[0-9A-F]\{6,\}/N/g' -e 's/[0-9-]* [0-9:]* UTC/T/g' | sort | uniq -c | sort -rn; }
n=${ASKS:-100}
asked $n >/tmp/idle; [ "$(grep -c "$n LOOK=no CAN=ok switch: " /tmp/idle)" = 1 ] && ok "an idle pair, asked $n times: in order each time" || { bad "an idle pair, asked $n times"; cat /tmp/idle; }
minting; (while [ ! -e /tmp/enough ]; do q 5432 CHECKPOINT; q 5433 CHECKPOINT; q 5432 'SELECT pg_switch_wal()' >/dev/null; sleep 0.7; done) &
asked $n >/tmp/busy; [ "$(grep -c "$n LOOK=no CAN=ok switch: " /tmp/busy)" = 1 ] && ok "  one that is written to, with a checkpoint and a new segment each second: the same" || { bad "a busy pair, asked $n times"; cat /tmp/busy; }
(while [ ! -e /tmp/enough ]; do pg_ctlcluster $PG_VERSION keyring_standby restart -m fast; sleep 2; done) >/dev/null 2>&1 &
asked $n >/tmp/restarts; ! grep -v "LOOK=no CAN=\(ok switch\|settle\|settle switch\): " /tmp/restarts | grep -q . && ok "  and while its standby restarts again and again: each time an answer, and none for a person" || { bad "a standby that restarts, asked $n times"; cat /tmp/restarts; }
: >/tmp/enough; pkill -f 'psql -p 5432 -d keyring -qc INSERT'; pg_ctlcluster $PG_VERSION keyring stop -m immediate; wait; rm /tmp/enough

clean_tmp; echo "-- an install cut after the vault opened, before its services were there"
# As 1.0.0.103 leaves a host that is cut right after its first card: rows, and no file that
# names the database, so nothing to point at the other side. Every command that is printed is
# run, until install goes through.
walk() { # walk <what>: from install on, what each command prints
	said=""; next=install
	for _ in 1 2 3 4 5 6 7; do
		said="$said, $next"; w_rc=0; estate $next || w_rc=$?
		[ "$next$w_rc" != install0 ] || break
		next=$(grep -a 'Run estate.sh\|Run estate' /tmp/out | tail -n 1 | grep -o 'estate.sh [a-z-]* keyring\|estate.sh install' | head -n 1 | sed 's/^estate.sh //'); [ -n "$next" ] || break
	done
	[ "$next$w_rc" = install0 ] && [ "$(rows 5432)/$(rows 5433)" = 30/30 ] && [ -s /etc/xogta/keyring/dsn ] && ok "$1: it ends in order with every row$said" || bad "$1$said: rows $(rows 5432)/$(rows 5433)"
}
young() { fresh; q 5432 'DELETE FROM subject WHERE id > 30'; sleep 1; rm -f /etc/xogta/keyring/dsn /etc/xogta/keyring.env; (. $E/lib.sh; pg_stop_now keyring); }
young; walk "the primary only stopped"
young; find "$P/keyring/" -type f \( -name PG_VERSION -o -name '1*' \) -exec truncate -cs 0 {} +; : >"$P/keyring/postgresql.auto.conf"; walk "the primary torn"
# A cluster minutes old, right after both were killed.
for i in 1 2 3; do
	fresh; (. $E/lib.sh; pg_stop_now keyring; pg_stop_now keyring_standby); pg_ctlcluster $PG_VERSION keyring start; [ $i = 1 ] || sleep $i; estate rejoin keyring; e_rc=$?; sleep 1; estate verify
	[ "$e_rc" = 0 ] && ! grep -q "cannot be compared\|Decide which" /tmp/out && [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && ok "a pair minutes old, both sides killed: rejoin puts it in order ($i)" || bad "a pair minutes old, both sides killed ($i), exit $e_rc"
done

clean_tmp; echo "-- where the standby's own checkpoint is"
fresh; [ "$(says_log)" = log=ok ] && ok "a standby just copied, with no checkpoint of its own yet" || bad "just copied: $(says_log)"
# One that is starting up: said every half minute, and a standby is given up on, a primary not.
# shellcheck disable=SC2034 # read by pg_in_force
up_after() { (. $E/lib.sh; sleep() { echo x >>/tmp/tried; }; su() { [ "$(wc -l </tmp/tried)" -lt 100 ] || { echo "9 0 on"; return 0; }; echo "FATAL:  the database system is starting up" >&2; return 2; }; STANDBY_UP_TRIES=70; pg_in_force "$1") >/tmp/out 2>&1; }
: >/tmp/tried; up_after keyring_standby && bad "it waits for a standby without end" || { [ "$(grep -c 'is starting up: it replays its log' /tmp/out)" = 2 ] && grep -q "a standby, still takes no connection" /tmp/out && ok "a standby that goes on starting up is given up on, and says so meanwhile" || bad "a standby that goes on starting up"; }
: >/tmp/tried; up_after keyring && [ "$(grep -c 'is starting up' /tmp/out)" = 3 ] && ok "  and a primary is waited for" || bad "a primary that goes on starting up"
# Its checkpoint moves while it is read.
minting; (while [ ! -e /tmp/enough ]; do q 5432 CHECKPOINT; q 5433 CHECKPOINT; done) & said=$(for _ in $(seq 1 25); do says_log; done | sort | uniq -c | xargs); : >/tmp/enough
pg_ctlcluster $PG_VERSION keyring stop -m immediate; wait; rm /tmp/enough; pg_ctlcluster $PG_VERSION keyring start; until_state 5432 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'" 1 # what writes ends with it
[ "$said" = "25 log=ok" ] && ok "one that makes checkpoints all the time, asked 25 times" || bad "one whose checkpoint moves: $said"
sleep 2; [ "$(says_log)" = log=ok ] && ok "  and idle after that" || bad "idle after checkpoints: $(says_log)"
# The segment of its checkpoint is not there any more.
q 5432 'INSERT INTO subject VALUES (9001)'; q 5432 CHECKPOINT; sleep 1; q 5433 CHECKPOINT
seg=$(q 5433 "SELECT pg_walfile_name(checkpoint_lsn) FROM pg_control_checkpoint()" 2>/dev/null); [ -n "$seg" ] || seg=$(printf '00000001%016X' $((0x$(q 5433 "SELECT split_part(checkpoint_lsn::text, '/', 2) FROM pg_control_checkpoint()") / 16777216)))
mkdir -p /tmp/gone-wal; mv "$P/keyring_standby/pg_wal/$seg" /tmp/gone-wal/; [ "$(says_log)" = log=unknown ] && ok "with the segment of its checkpoint gone it cannot be told, and is not called lost" || bad "with that segment gone: $(says_log)"; mv "/tmp/gone-wal/$seg" "$P/keyring_standby/pg_wal/"
[ "$(says_log)" = log=ok ] || bad "the segment back: $(says_log)"
# One that went on to a new timeline after its checkpoint, without being copied again.
crosses() { # the other side is promoted, and keyring follows it
	[ "$(q 5433 'SELECT pg_is_in_recovery()')" = f ] || pg_ctlcluster $PG_VERSION keyring_standby promote; until_state 5433 'SELECT pg_is_in_recovery()' f; q 5433 "SELECT pg_create_physical_replication_slot('standby1')" >/dev/null
	(
		. $E/lib.sh
		# shellcheck disable=SC2034 # read by pg_conninfo
		replpass=pw primary_host=127.0.0.1 primary_port=5433
		pg_conninfo keyring "$P/keyring"; su postgres -c "touch $P/keyring/standby.signal"; pg_tls keyring_standby
	)
	echo "primary_slot_name = 'standby1'" >>$P/keyring/postgresql.auto.conf
	printf 'host replication replicator 127.0.0.1/32 scram-sha-256\n' >>/etc/postgresql/$PG_VERSION/keyring_standby/pg_hba.conf; pg_ctlcluster $PG_VERSION keyring_standby reload; pg_ctlcluster $PG_VERSION keyring start
}
# Its last commit is after its checkpoint, and before the new timeline begins.
fresh; q 5432 CHECKPOINT; sleep 1; q 5432 'INSERT INTO subject VALUES (9001)'; sleep 1; pg_ctlcluster $PG_VERSION keyring stop -m immediate; crosses; until_state 5432 "SELECT count(*) FROM pg_stat_wal_receiver WHERE received_tli = 2 AND status = 'streaming'" 1; sleep 1
[ "$(q 5432 'SELECT timeline_id FROM pg_control_checkpoint()')/$(lib pg_position $P/keyring 5432 | cut -d' ' -f1)" = 1/2 ] && [ -n "$(q 5432 'SELECT pg_last_xact_replay_timestamp()')" ] || bad "the test made no standby that crossed with a commit before that"
[ "$(says_log keyring)" = log=ok ] && ok "one that crossed to a new timeline, on which nobody has written yet" || bad "one that crossed, and idle since: $(says_log keyring)"
fresh; q 5432 'INSERT INTO subject VALUES (9002)'; q 5432 CHECKPOINT; pg_ctlcluster $PG_VERSION keyring stop -m fast; pg_ctlcluster $PG_VERSION keyring_standby promote; until_state 5433 'SELECT pg_is_in_recovery()' f
here 'INSERT INTO subject VALUES (9003)' 5433; crosses; until_state 5432 'SELECT count(*) FROM subject WHERE id = 9003' 1
[ "$(lib pg_position $P/keyring 5432 | cut -d' ' -f1)" = 2 ] || bad "the test made no standby that crossed: $(lib pg_position $P/keyring 5432)"
[ "$(says_log keyring)" = log=ok ] && ok "one that crossed to a new timeline after its checkpoint" || bad "one that crossed: $(says_log keyring)"
q 5433 CHECKPOINT; sleep 1; q 5432 CHECKPOINT; sleep 1; [ "$(says_log keyring)" = log=ok ] && ok "  and with a checkpoint on that one" || bad "one that crossed, with a checkpoint since: $(says_log keyring)"

clean_tmp; echo "-- the primary's host is lost"
# The standby has replayed all of its log, and only the end of it is read, however much it is, when each piece of it is
# there. It is cut off first, makes a checkpoint right after its promotion, and is not restarted before. If it restarts all
# the same, nothing is promoted by what was read before, and one that lacks rows is never called a vault.
lost_host() { echo 127.0.0.2 >/tmp/unreachable; estate promote keyring --old-primary-is-down=powered-off; l_rc=$?; rm -f /tmp/unreachable; return $l_rc; }
long_log() { # a pair with some segments since the standby's checkpoint, and its primary gone
	fresh; for port in 5432 5433; do q $port "ALTER SYSTEM SET checkpoint_timeout = '1d'"; q $port 'SELECT pg_reload_conf()' >/dev/null; done; q 5432 CHECKPOINT; sleep 1; q 5433 CHECKPOINT
	for i in 1 2 3 4 5 6 7 8; do q 5432 "INSERT INTO subject VALUES (910$i)"; q 5432 'SELECT pg_switch_wal()' >/dev/null; done; here 'INSERT INTO subject VALUES (9110)'; sleep 2; had=$(rows 5433)
	pg_ctlcluster $PG_VERSION keyring stop -m immediate
	seg_of() { echo $((0x$(q 5433 "SELECT split_part($1::text, '/', 2)${2:-}") / 16777216)); }
	from=$(seg_of checkpoint_lsn ' FROM pg_control_checkpoint()') to=$(seg_of 'pg_last_wal_replay_lsn()'); began=$(q 5433 'SELECT pg_postmaster_start_time()')
}
beyond() { [ "$(q 5433 "SELECT timeline_id = 2 AND redo_lsn >= split_part(trim(E'\\n' FROM pg_read_file('pg_wal/00000002.history')), E'\\t', 2)::pg_lsn FROM pg_control_checkpoint()")" = t ]; }
facts_end() { LOG_END=yes lib pg_facts keyring_standby | grep '^read=\|^log=' | xargs; }
piece_of() { printf "$P/keyring_standby/pg_wal/00000001%016X" $((from + $1)); }
long_log; [ "$(facts_end)" = "read=end log=ok" ] && lost_host && beyond && [ "$(rows 5433)" = "$had" ] && [ ! -e /etc/xogta/judged-keyring_standby ] || bad "a promotion by the end of the log alone"
pg_ctlcluster $PG_VERSION keyring_standby stop -m immediate; pg_ctlcluster $PG_VERSION keyring_standby start; until_state 5433 'SELECT pg_is_in_recovery()' f
[ "$(rows 5433)" = "$had" ] && ok "a standby is promoted by the end of its log, makes its checkpoint, and has every row after a crash" || bad "after the promotion and a crash: $(rows 5433) of $had rows"
# A piece in the middle is gone.
long_log; mkdir -p /tmp/gone-wal; mv "$(piece_of 2)" /tmp/gone-wal/
[ "$(says_log)" != log=ok ] && [ "$(facts_end)" = "read=all $(says_log)" ] && ok "with a hole in the middle of its log, all of it is read, and it is not in order" || bad "a hole in the log is not seen: $(facts_end)"
lost_host && bad "a standby with a hole in its log is promoted" || { [ "$(q 5433 'SELECT pg_is_in_recovery()')/$(rows 5433)/$(q 5433 'SELECT pg_postmaster_start_time()')" = "t/$had/$began" ] && grep -q "the file $(basename "$(piece_of 2)") in its pg_wal is missing" /tmp/out && ! grep -q "older image" /tmp/out && ok "  it is not promoted, still runs and answers with all its rows, and the file is named" || bad "a hole in the log"; }
long_log; dd if=/dev/zero of="$(piece_of 2)" bs=1000000 count=1 conv=notrunc 2>/dev/null; dd if=/dev/zero bs=1000000 count=1 2>/dev/null >"$(piece_of 3)"; [ "$(facts_end | cut -d' ' -f1)" = read=all ] && ok "  nor is one with a piece that is short" || bad "a piece that is short: $(facts_end)"
# verify, of a pair that is up: the end alone says that it does, and all of the log is read when it is asked for.
long_log; pg_ctlcluster $PG_VERSION keyring start; until_state 5433 "SELECT count(*) FROM pg_stat_wal_receiver WHERE status = 'streaming'" 1; dd if=/dev/zero of="$(piece_of 2)" bs=8192 count=1 conv=notrunc 2>/dev/null
estate verify; grep -q "keyring_standby follows it" /tmp/out && grep -q "only its end was read.*verify --whole-log" /tmp/out && ok "verify reads the ends of both logs, and says so" || bad "verify with the ends of the logs"
estate verify --whole-log; ! grep -q "keyring_standby follows it\|only its end was read" /tmp/out && ok "  and with --whole-log it finds a piece that is damaged inside" || bad "verify --whole-log"
[ "$(LOG_END=yes lib pg_facts keyring | grep '^read=')" = read=end ] && [ "$(lib pg_facts keyring | grep '^read=')" = read=all ] && [ "$(LOG_END=yes lib pg_facts keyring | grep '^end=')" = "$(lib pg_facts keyring | grep '^end=')" ] && ok "  the primary's end is the same in both ways" || bad "the primary's end: $(LOG_END=yes lib pg_facts keyring) $(lib pg_facts keyring)"
mv "$(piece_of 2)" /tmp/gone-wal/; estate verify; ! grep -q "keyring_standby follows it" /tmp/out && ok "  a piece that is gone it finds by itself" || bad "verify, with a hole in the log"
# The server restarts at the worst moment. Many of its pages are not written yet, or PostgreSQL's own checkpoint is
# there first, and this shows nothing. A log that is damaged inside is not seen by its end.
cat >/tmp/crash.sh <<'X'
p=$(head -n 1 /srv/pg/postgresql/17/keyring_standby/postmaster.pid); kill -9 $(pgrep -P $p -f checkpointer); sleep 1
n=0; until [ "$(/usr/bin/su postgres -c "psql -p 5433 -qAtc 'SELECT 1'" 2>/dev/null)" = 1 ] || [ $n -gt 60 ]; do n=$((n + 1)); sleep 0.5; done
/usr/bin/su postgres -c "psql -p 5433 -d keyring -qAtc 'SELECT count(*) FROM big'"
X
echo '/usr/bin/pg_ctlcluster 17 keyring_standby stop -m immediate; echo 0' >/tmp/stop.sh
dirty() { # <keep>: with the pair as it is
	[ -n "${1:-}" ] || fresh; for port in 5432 5433; do q $port "ALTER SYSTEM SET checkpoint_timeout = '1d'"; q $port 'SELECT pg_reload_conf()' >/dev/null; done
	q 5432 'CREATE TABLE big (id int, t text); GRANT ALL ON big TO keyvault_app'; q 5432 CHECKPOINT; sleep 1; q 5433 CHECKPOINT
	for i in 1 2 3 4 5 6; do q 5432 "INSERT INTO big SELECT g, repeat('x', 300) FROM generate_series(1, 30000) g"; q 5432 'SELECT pg_switch_wal()' >/dev/null; done; here 'INSERT INTO big VALUES (0)'; sleep 3
	pg_ctlcluster $PG_VERSION keyring stop -m immediate
	from=$(seg_of checkpoint_lsn ' FROM pg_control_checkpoint()'); [ "$(big 5433)" = 180001 ] || bad "the test's own rows: $(big 5433)"
}
big() { q "$1" 'SELECT count(*) FROM big'; }
for w in whole damaged; do for how in crash:up crash:promote stop:promote crash:checkpoint; do
	at=${how#*:}; dirty; [ $w = whole ] || dd if=/dev/zero of="$(piece_of 2)" bs=8192 seek=1 count=40 conv=notrunc 2>/dev/null
	cp /tmp/${how%:*}.sh /tmp/at-$at; rc=0; lost_host || rc=$?; cp /tmp/out /tmp/first
	[ ! -e /tmp/at-$at ] || { bad "the server was not killed at $at"; rm -f /tmp/at-$at; continue; }
	[ $rc != 0 ] || [ "$(big 5433)" = 180001 ] || bad "a $how, its log is $w: promoted WITHOUT ROWS, $(big 5433) of 180001"
	if [ $w = whole ]; then
		[ $rc = 0 ] || lost_host; [ "$(q 5433 'SELECT pg_is_in_recovery()')/$(big 5433)" = f/180001 ] && [ ! -e /etc/xogta/judged-keyring_standby ] && ok "a ${how%:*} at $at: promoted with every row, $([ $rc = 0 ] && echo "at once" || echo "by the second try")" || bad "a $how, and its log is whole: $(big 5433)"
		continue
	fi
	[ "$(cat /tmp/at-now.said)" -lt 180001 ] || bad "the test: it has every row after a restart with a damaged log"
	lost_host && bad "a $how: the second try goes through, $(big 5433) of 180001 rows"
	echo 127.0.0.2 >/tmp/unreachable; estate rejoin keyring && bad "rejoin goes through with one that lacks rows"; estate verify; grep -q "keyring_standby: it lacks rows that it had" /tmp/out && grep -q "Bring kr up" /tmp/out && ok "a ${how%:*} at $at with a damaged log: it is not used, and verify, rejoin and promote say that it lacks rows" || bad "one that lacks rows, at $at: $(cat /tmp/first)"
	rm /tmp/unreachable; pg_ctlcluster $PG_VERSION keyring start; until_state 5432 'SELECT 1' 1; estate rejoin keyring && [ "$(big 5432)/$(big 5433)" = 180001/180001 ] && [ ! -e /etc/xogta/judged-keyring_standby ] && ok "  when the lost host is back, rejoin makes it again from that one, with every row" || bad "rejoin when the lost host is back: $(big 5432)/$(big 5433)"
done; done
# One that lacks rows, and its old primary comes back from an older image, which lacks them too. That one is not taken for
# the vault, also not when it has gone on for longer than the other had.
lacking() {
fresh; pg_ctlcluster $PG_VERSION keyring stop -m fast; rm -rf /tmp/older; cp -a $P/keyring /tmp/older; pg_ctlcluster $PG_VERSION keyring start; until_state 5433 "SELECT count(*) FROM pg_stat_wal_receiver WHERE status = 'streaming'" 1
dirty keep; dd if=/dev/zero of="$(piece_of 2)" bs=8192 seek=1 count=40 conv=notrunc 2>/dev/null; cp /tmp/crash.sh /tmp/at-promote; lost_host && bad "one that lacks rows is promoted"; still=$(big 5433)
}
older_back() { at=$(lib pg_judged keyring_standby did); rm -rf $P/keyring; cp -a /tmp/older $P/keyring; pg_ctlcluster $PG_VERSION keyring start; until_state 5432 'SELECT 1' 1; }
by_hand() { sed -n 's/.*as root, with its cluster ([^)]*): \(.*pg_dropcluster [0-9]* CLUSTER\)\..*/\1/p' /tmp/out | head -n 1 | sed "s/CLUSTER/$1/g" >/tmp/by-hand.sh; [ -s /tmp/by-hand.sh ] || bad "by hand: no commands"; sh /tmp/by-hand.sh; }
as_printed() { # the command with which a person goes on with the side that lacks rows
	cmd=$(grep -o "estate.sh promote keyring --with-rows-missing=[a-z_]*\( --old-primary-is-down=powered-off\)\{0,1\}" /tmp/out | head -n 1); [ -n "$cmd" ] || { bad "no command to go on as it is"; return 1; }
	estate ${cmd#estate.sh }
}
as_it_was() { [ "$(q 5433 'SELECT pg_is_in_recovery()')/$(big 5433)" = "f/$still" ] && [ "$still" -gt 0 ] && [ ! -e /etc/xogta/judged-keyring_standby ] && grep -q "goes on with .*keyring_standby as it is: it lacks rows" /work/estate-state/fence-audit.log; }
lacking
echo 127.0.0.2 >/tmp/unreachable; estate verify; rm /tmp/unreachable; sed -n 's/.*Before either, save what.*as root: \(.*\.dump\)  Then keep.*/\1/p' /tmp/out | head -n 1 >/tmp/save.sh; rm -f /root/keyring-*.dump; sh /tmp/save.sh
[ "$(pg_restore -f - -a -t big /root/keyring-keyring_standby.dump | grep -c xxx)" = "$still" ] && [ "$still" -gt 0 ] && ok "one that lacks rows, and the lost host stays down: verify has the command that saves what is there" || bad "what it still has is not saved ($still rows): $(cat /tmp/save.sh)"
older_back
for w in "an older image" "an older image that went on"; do
	[ "$w" = "an older image" ] || { while [ "$(q 5432 "SELECT pg_current_wal_lsn() > '$at'")" != t ]; do here "CREATE TABLE IF NOT EXISTS more (t text); INSERT INTO more SELECT repeat('y', 900) FROM generate_series(1, 20000)"; done; q 5432 CHECKPOINT; }
	estate verify; grep -q "kr.*, a primary, is not shown to have them" /tmp/out || bad "$w: verify does not say it"
	was=$(stat -c %i $P/keyring $P/keyring_standby | xargs); for c in "rejoin keyring" "promote keyring" install; do ! estate $c || bad "$w: $c goes through"; done
	[ "$(stat -c %i $P/keyring $P/keyring_standby | xargs)/$(big 5433)" = "$was/$still" ] && ok "  the lost host comes back from $w: it is not taken for the vault, and nothing is changed" || bad "$w: $(big 5433) of $still rows"
done
# A person decides for the primary, with the commands of the message.
estate promote keyring --with-rows-missing=keyring_standby && bad "it goes on with one side while the other is there"
by_hand keyring_standby; estate rejoin keyring && [ ! -e /etc/xogta/judged-keyring_standby ] && { estate verify; grep -q "keyring_standby follows it" /tmp/out; } && ! copies | grep -q stale && ok "  a person decides for it: rejoin makes the other again" || bad "rejoin after a person decided"
estate discard-copies keyring; ls -d $P/*.kept-* >/dev/null && grep -q "stays: .*IT .*ROWS THAT THE VAULT LACKS" /tmp/out && ! grep -q "name it: estate" /tmp/out && ok "  and of the directory that was set aside it says that it has, or may have, rows that the vault lacks" || bad "a copy that has rows of its own"
rm -rf $P/*.kept-*
# Or for the one that lacks rows: the other is set aside, or its host stays down.
lacking; older_back; estate rejoin keyring; by_hand keyring; estate verify; as_printed && as_it_was && [ "$(big 5432)" = "$still" ] && { estate verify; grep -q "keyring follows it" /tmp/out; } && ok "  or for the one that lacks rows, with the command that is printed: it is the vault with what it has, and the other is made again" || bad "a person decides for the one that lacks rows: $(big 5433) of $still"
rm -rf $P/*.kept-*; lacking; echo 127.0.0.2 >/tmp/unreachable; estate verify; as_printed && as_it_was && ok "  and while the lost host stays down" || bad "the lost host stays down, and it goes on as it is: $(big 5433) of $still"; rm /tmp/unreachable
lacking; pg_ctlcluster $PG_VERSION keyring start; until_state 5432 'SELECT 1' 1; estate promote keyring --with-rows-missing=keyring_standby && bad "it goes on without rows that the other side has" || { grep -q "has all those rows" /tmp/out && ok "  and not when the other side has all those rows" || bad "why not"; }; estate rejoin keyring || bad "rejoin after that"
rm -rf /tmp/older
# The crash comes right after the promotion: PostgreSQL goes on on the timeline of the lost primary, and the files of the new
# one stay. Whoever goes on with it gets a timeline from where it is, by the same command again when a run is cut. The lost
# host then comes back with every row, and is not stopped for the one that lacks some.
timeline() { q 5433 "SELECT ('x' || substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8))::bit(32)::int"; }
dirty; dd if=/dev/zero of="$(piece_of 2)" bs=8192 seek=1 count=40 conv=notrunc 2>/dev/null; cp /tmp/crash.sh /tmp/at-checkpoint; lost_host && bad "one that lacks rows after its promotion goes through"; still=$(big 5433)
[ "$(timeline)" = 1 ] && [ -e $P/keyring_standby/pg_wal/00000002.history ] || bad "the test: timeline $(timeline)"
echo 127.0.0.2 >/tmp/unreachable; estate verify; : >/tmp/no-promote; as_printed && bad "a promotion that has no effect goes through"; rm /tmp/no-promote; [ -e /etc/xogta/judged-keyring_standby ] || bad "what was judged is gone before the promotion"
estate ${cmd#estate.sh } && as_it_was && [ "$(timeline)" -gt 2 ] && ! grep -q recovery_target $P/keyring_standby/postgresql.auto.conf && ok "  after a crash right after the promotion too: it gets a timeline of its own, by the same command again when it was cut" || bad "on with one that crashed after its promotion: $(big 5433) of $still, timeline $(timeline)"
rm /tmp/unreachable; pg_ctlcluster $PG_VERSION keyring start; until_state 5432 'SELECT 1' 1; estate verify; ! grep -q "it is the vault's\|Run estate.sh rejoin" /tmp/out && grep -q "kr/keyring has .* commit" /tmp/out || bad "verify, when the lost host is back with every row"
! estate rejoin keyring && ! estate install && [ "$(big 5432)/$(big 5433)" = "180001/$still" ] && ok "  the lost host comes back with every row: neither is stopped or replaced, and a person decides" || bad "the lost host is back: $(big 5432)/$(big 5433)"
by_hand keyring_standby; estate rejoin keyring && [ "$(big 5432)/$(big 5433)" = 180001/180001 ] && ok "  for that one, and every row is on both" || bad "rejoin with every row: $(big 5432)/$(big 5433)"; rm -rf $P/*.kept-*
# The power goes when the promotion's record is on the disk and the control file is not: no row is missing, and it is on
# the old timeline. That is said of it while it runs, when it is stopped, and with a standby beside it.
fresh; q 5432 CHECKPOINT; sleep 1; q 5433 CHECKPOINT; here 'INSERT INTO subject VALUES (9201)'; sleep 2; pg_ctlcluster $PG_VERSION keyring stop -m immediate; cp -p $P/keyring_standby/global/pg_control /tmp/control.was
/usr/bin/pg_ctlcluster $PG_VERSION keyring_standby promote; (. $E/lib.sh; . /etc/xogta/estate.conf; pg_stop_now keyring_standby); cp -p /tmp/control.was $P/keyring_standby/global/pg_control; pg_ctlcluster $PG_VERSION keyring_standby start; until_state 5433 'SELECT pg_is_in_recovery()' f
on_1() { [ "$(lib pg_facts keyring_standby | grep '^tl=\|^hist=' | xargs)" = "tl=1 hist=" ]; }
[ "$(timeline)" = 1 ] && [ -e $P/keyring_standby/pg_wal/00000002.history ] && on_1 && ok "files of a later timeline are left, and a primary that runs is asked for its own" || bad "a primary with files of a later timeline: $(timeline), $(lib pg_facts keyring_standby | xargs)"
pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; on_1 && ok "  one that is stopped is read as PostgreSQL would start it" || bad "stopped, with files of a later timeline: $(lib pg_facts keyring_standby | xargs)"
pg_ctlcluster $PG_VERSION keyring_standby start; until_state 5433 'SELECT 1' 1; mv "$(readlink -f $D/keyring)" $P/keyring.kept-1; pg_dropcluster $PG_VERSION keyring 2>/dev/null; estate rejoin keyring; for n in 1 2 3; do q 5433 "INSERT INTO subject VALUES (931$n)"; done; sleep 2
estate verify; grep -q "kr-sb/keyring_standby is the vault's primary, and kr/keyring follows it" /tmp/out && [ "$(rows 5432)" = "$(rows 5433)" ] && ok "  and its pair is in order" || bad "a pair with files of a later timeline: $(rows 5432)/$(rows 5433)"; rm -rf $P/*.kept-*
# Its end written over is found by the end alone: then all of it is read.
steered later; [ "$(LOG_END=yes lib pg_facts keyring_standby | grep '^read=\|^log=' | xargs)" = "read=all log=lost" ] && ok "  and a log that was written over is lost in both ways" || bad "a log that was written over, by its end: $(LOG_END=yes lib pg_facts keyring_standby)"
# Without that checkpoint a crash would open it, without an error, and rows would be missing.
long_log; : >/tmp/no-checkpoint; lost_host && bad "it goes on without a checkpoint" || { grep -q "DO NOT RESTART THIS DATABASE" /tmp/out && [ "$(q 5433 'SELECT pg_postmaster_start_time()')" = "$began" ] && [ "$(rows 5433)" = "$had" ] && ok "no checkpoint after the promotion: it stops there, says so, and has restarted nothing" || bad "no checkpoint after the promotion"; }
rm -f /tmp/no-checkpoint; echo 127.0.0.2 >/tmp/unreachable; estate verify; rm /tmp/unreachable; grep -q "was promoted, and that did not come to its end" /tmp/out && lost_host && beyond && [ "$(rows 5433)" = "$had" ] && ok "  and the same command again goes on with it" || bad "promote again after no checkpoint"
long_log; : >/tmp/no-checkpoint; lost_host; rm /tmp/no-checkpoint; pg_ctlcluster $PG_VERSION keyring start; sleep 1; estate rejoin keyring && [ "$(rows 5432)/$(rows 5433)" = "$had/$had" ] && ok "  and rejoin goes on from there" || bad "rejoin after a promotion that made no checkpoint"
# Without the segment of its last record PostgreSQL ends the promotion, and the cluster with it.
long_log; last=$(printf '00000001%016X' "$to"); mv "$P/keyring_standby/pg_wal/$last" /tmp/gone-wal/
lost_host && bad "a standby without its last segment is promoted" || { [ "$(q 5433 'SELECT pg_is_in_recovery()')/$(rows 5433)/$(q 5433 'SELECT pg_postmaster_start_time()')" = "t/$had/$began" ] && ok "without the last segment of its log: refused, and it still runs and answers with all its rows" || bad "without the last segment of its log"; }
# Its end written over, by a primary from an older image that is lost after that.
steered later; [ "$(says_log)" = log=lost ] || bad "the test wrote over no log: $(says_log)"; had=$(rows 5433); began=$(q 5433 'SELECT pg_postmaster_start_time()'); pg_ctlcluster $PG_VERSION keyring stop -m immediate
lost_host && bad "a standby whose log was written over is promoted" || { [ "$(q 5433 'SELECT pg_is_in_recovery()')/$(rows 5433)/$(q 5433 'SELECT pg_postmaster_start_time()')" = "t/$had/$began" ] && grep -q "was cut off from" /tmp/out && ok "the end of its log written over: refused, and it still answers with all its rows" || bad "a log that was written over, and the primary lost"; }

clean_tmp; echo "-- the time of the last commit, and of the checkpoint"
# pg_promotable compares the two to know whether the standby's log is whole. Each of these is a
# vault in order that nobody writes to after that. TIMES has others than these to ask, and LOST
# the ones in which the log then really is lost: that is never called whole.
apt-get install -yq --no-install-recommends faketime >/dev/null 2>&1; FT=$(find /usr/lib -name libfaketimeMT.so.1 | head -n 1)
clock() { env=/etc/postgresql/$PG_VERSION/keyring/environment; echo '# nothing set' >$env; [ -z "$1" ] || printf "LD_PRELOAD = '%s'\nFAKETIME = '%s'\n" "$FT" "$1" >$env; pg_ctlcluster $PG_VERSION keyring restart -m fast; until_state 5432 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'" 1; }
{ echo 'set -eu; . /estate/lib.sh; PG_PORT=5432; kek_of_unit() { echo 1; }'; cat /tmp/fits.sh; sed 's/kek_fits "$kek_now"/kek_fits 1 must/' /tmp/early.sh; } >/tmp/early2.sh; early() { sh /tmp/early2.sh >/tmp/out 2>&1; }
write() { su postgres -c "psql -p 5432 -d keyring -qc 'INSERT INTO subject VALUES ($((i = i + 1)))'"; }
both_checkpoint() { q 5432 CHECKPOINT; sleep 1; q 5433 CHECKPOINT; }
t_later() { write; sleep 3; both_checkpoint; }
t_same() { early; su postgres -c "psql -p 5432 -d keyring -qc 'INSERT INTO subject VALUES (400)' -c CHECKPOINT"; sleep 1; q 5433 CHECKPOINT; [ "$(q 5433 "SELECT date_trunc('second', pg_last_xact_replay_timestamp()) = checkpoint_time FROM pg_control_checkpoint()")" = t ] || bad "the test made no commit in the second of a checkpoint"; }
t_second_before() { early; q 5432 CHECKPOINT; early; write; sleep 1; q 5433 CHECKPOINT; }
t_second_after() { early; write; early; both_checkpoint; }
t_primary_restarted() { early; write; pg_ctlcluster $PG_VERSION keyring restart -m fast; sleep 6; q 5433 CHECKPOINT; }
t_standby_restarted() { early; su postgres -c "psql -p 5432 -d keyring -qc 'INSERT INTO subject VALUES (401)' -c CHECKPOINT"; pg_ctlcluster $PG_VERSION keyring_standby restart -m fast; sleep 2; }
t_just_copied() { write; drop keyring_standby; estate rejoin keyring || bad "the copy"; }
t_clock_back() { write; clock '-1h'; both_checkpoint; }
t_clock_forward_and_back() { clock '+1h'; write; clock ''; both_checkpoint; }
i=500
for t in ${TIMES:-later same second_before second_after primary_restarted standby_restarted just_copied clock_back clock_forward_and_back}; do
	fresh; q 5432 'ALTER SYSTEM SET autovacuum = off'; q 5432 'SELECT pg_reload_conf()' >/dev/null; sleep 1
	pg_ctlcluster $PG_VERSION keyring stop -m fast; rm -rf /tmp/older /tmp/newer.*; cp -a $P/keyring /tmp/older; pg_ctlcluster $PG_VERSION keyring start; until_state 5432 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'" 1
	q 5432 'INSERT INTO subject SELECT generate_series(101, 200)'; "t_$t"
	said=$(for _ in 1 2 3 4 5; do lib pg_facts keyring_standby | grep '^log='; sleep 1; done | sort | uniq -c | xargs)
	[ "$said" = "5 log=ok" ] && estate rejoin keyring && grep -q "nothing to do" /tmp/out && ok "$t: in order, each time" || bad "$t: $said"
	case " ${LOST:-same clock_back} " in *" $t "* ) ;; * ) continue ;; esac
	echo '# nothing set' >/etc/postgresql/$PG_VERSION/keyring/environment; far=$(q 5433 'SELECT pg_last_wal_replay_lsn()'); older "$t"
	# Past where the standby is: until then its log is whole.
	here 'INSERT INTO subject SELECT generate_series(301, 320)'; for _ in $(seq 1 60); do [ "$(q 5432 "SELECT pg_current_wal_lsn() > '$far'::pg_lsn + 1000000")" != t ] || break; here "SELECT pg_logical_emit_message(false, '', repeat('x', 1000000))" >/dev/null; done; sleep 9
	said=$(lib pg_facts keyring_standby | grep '^log='); [ "$said" = log=lost ] || [ "$said" = log=unknown ] && ok "  and with its log written over, $said" || bad "$t, with its log written over: $said"
	pg_ctlcluster $PG_VERSION keyring stop -m immediate; pg_ctlcluster $PG_VERSION keyring_standby stop -m immediate; pg_ctlcluster $PG_VERSION keyring_standby start 2>/dev/null; sleep 3
	# A copy just made has those rows in its files as well.
	case $t/$(rows 5433) in just_copied/* ) ;; */200 | */201 ) bad "$t: the test did not write over the log: its rows are there after a restart" ;; esac
done

clean_tmp; echo "-- an install of the vault's host alone, whose standby has to be copied again"
fresh; q 5432 CHECKPOINT; pg_ctlcluster $PG_VERSION keyring stop -m fast; rm -rf /tmp/older; cp -a $P/keyring /tmp/older; pg_ctlcluster $PG_VERSION keyring start; sleep 1
for i in 1 2 3; do q 5432 CHECKPOINT; here "SELECT pg_logical_emit_message(false, '', repeat('x', 9000))" >/dev/null; done; q 5432 CHECKPOINT; sleep 2; pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; older only
if ONLY=kr estate install; then bad "a standby was set aside that nobody copies"; else [ -e $P/keyring_standby/standby.signal ] && [ ! -s /tmp/installed ] && grep -q "Run estate.sh rejoin keyring" /tmp/out && estate rejoin keyring && ONLY=kr estate install && ok "is refused, and goes through after rejoin" || bad "an install of the vault's host alone"; fi

clean_tmp; echo "-- what a database writes into its log"
# With the settings of the real pg_tune, of which the boxes otherwise have a stand-in. Everything is slow.
log_of() { cat "$(readlink -f /var/lib/postgresql/$PG_VERSION/$1)"/log/*; }
logs() { # logs <file of settings>: both sides with them, a batch as the keyring sends it, and a row that is refused
	for c in keyring keyring_standby; do { cat "$1"; printf "logging_collector = on\nlog_directory = 'log'\nlog_filename = 'postgresql-%%Y%%m%%d.log'\nlog_min_duration_statement = 0\n"; } >/etc/postgresql/$PG_VERSION/$c/conf.d/90-log.conf; chmod 0644 /etc/postgresql/$PG_VERSION/$c/conf.d/90-log.conf; rm -f "$(readlink -f /var/lib/postgresql/$PG_VERSION/$c)"/log/*; pg_ctlcluster $PG_VERSION $c restart; done
	until_state 5432 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'" 1
	printf '%s\n' "INSERT INTO minted SELECT * FROM unnest(\$1::text[], \$2::bytea[]) \\bind '{holder:4242}' '{\\\\\\\\x${mark}}' \\g" "INSERT INTO minted VALUES ('holder:4343', '\\x$mark')" | su postgres -c 'psql -p 5432 -d keyring -q' >/tmp/out 2>&1
	printf '%s\n' "SELECT count(*) FROM minted WHERE id = ANY(\$1::text[]) OR ct = ANY(\$2::bytea[]) \\bind '{holder:4242}' '{\\\\\\\\x${mark}}' \\g" | su postgres -c 'psql -p 5433 -d keyring -q' >>/tmp/out 2>&1; sleep 1
}
mark=6b65792d6f662d736f6d65626f6479; fresh; q 5432 "CREATE TABLE minted (id text CHECK (id <> 'holder:4343'), ct bytea)"
# shellcheck disable=SC2034 # read by pg_tune
(. $E/lib.sh; PG_ETC=/tmp/tuned; for c in keyring keyring_standby; do pg_tune $c primary; done); grep '^log_[pe]' /tmp/tuned/$PG_VERSION/keyring/conf.d/10-xogta.conf >/tmp/settings; cmp -s /tmp/tuned/$PG_VERSION/keyring/conf.d/10-xogta.conf /tmp/tuned/$PG_VERSION/keyring_standby/conf.d/10-xogta.conf || bad "the standby's settings are others"
: >/tmp/none; logs /tmp/none; for c in keyring keyring_standby; do log_of $c | grep -q "$mark" && log_of $c | grep -q "holder:4242" || bad "the test finds nothing in the log of $c without the settings"; done
for c in keyring keyring_standby; do printf '2026-12-25 LOG:  duration: 6000 ms  execute s: x\n2026-12-25 DETAIL:  Parameters: $1 = %sholder:4242\n\tholder:4545%s\n2026-12-25 ERROR:  \377 not UTF-8\n2026-12-25 STATEMENT:  ALTER ROLE r LOGIN PASSWORD %s0123456789abcdef hunter-%s;\n' "'" "'" "'" "'" >>"$(readlink -f /var/lib/postgresql/$PG_VERSION/$c)/log/postgresql-$(date -u +%Y%m%d).log"; done
estate verify; grep -q " keyring: PEOPLE'S KEYS OR CARDS ARE IN ITS LOG.*/keyring/log/postgresql-" /tmp/out && grep -q " keyring_standby: PEOPLE'S KEYS OR CARDS ARE IN ITS LOG.*/keyring_standby/log/postgresql-" /tmp/out && ok "verify names old logs that have people's keys, on both sides" || bad "verify and old logs"
t=/tmp/harvest; mkdir $t; sed -n '/^\t\tfor d in .srv.pg.postgresql.*log/,/^\t\tdone/p' $E/estate.sh >/tmp/harvest.sh; grep -q pglogs /tmp/harvest.sh || bad "what harvest takes of the logs is gone"; (. $E/lib.sh; . /tmp/harvest.sh) >/tmp/out; [ "$(grep -c "lines with identifiers, keys, rows or passwords were left out" /tmp/out)" = 2 ] && cat $t/pglogs/*/* | grep -q "duration: " && ! cat $t/pglogs/*/* | grep -v "INSERT INTO minted VALUES" | grep -qa "$mark\|holder:4\|hunter-" && cat $t/pglogs/*/* | grep -qa "not UTF-8" && ok "  and harvest takes them along without" || bad "harvest and old logs"
echo "2026-12-25 LOG:  statement: ALTER ROLE tok_keys NOLOGIN PASSWORD NULL; SELECT format('ALTER ROLE tok_keys LOGIN PASSWORD %L', 'SCRAM-SHA-256\$4096:x'); ALTER ROLE r PASSWORD 'SCRAM-SHA-256\$4096:x'" >/tmp/no-leak.log; line=$(grep -o 'grep -alsE "[^"]*"' $E/estate.sh); sh -c "$line /tmp/no-leak.log" && bad "a statement without a password is called one with" || ok "  and does not name statements that have none"
# No verifier, no statement: an empty password would take the role's away.
kept() { su postgres -c "psql -p 5432 -Atqc \"SELECT rolname, rolpassword FROM pg_authid WHERE rolname IN ('replicator', 'keyvault_app') ORDER BY 1\""; }
kept >/tmp/kept; printf '#!/bin/sh\nexit 1\n' >$B/perl; chmod +x $B/perl
(. $E/lib.sh; . /test/pg-tune-stub.sh; pg_app_role 5432 keyring keyvault_app pw; echo went on) >/tmp/out 2>&1; (. $E/lib.sh; . /test/pg-tune-stub.sh; pg_create_primary keyring 5432 pw; echo went on) >>/tmp/out 2>&1; rm $B/perl
[ "$(grep -c 'verifier of a database password could not be made' /tmp/out)" = 2 ] && ! grep -q "went on" /tmp/out && [ "$(grep -c SCRAM /tmp/kept)" = 2 ] && [ "$(kept)" = "$(cat /tmp/kept)" ] && ok "with a perl that fails no password is touched" || bad "with a perl that fails"
logs /tmp/settings; for c in keyring keyring_standby; do log_of $c | grep -q "duration: .*minted" && ! log_of $c | grep -q "holder:4242\|bind.*$mark\|arameters: \|Failing row" && ok "$c: the statement and its time are there, and nobody's identifier or key" || bad "$c: $(log_of $c | grep "holder:4242\|$mark\|Failing" | head -n 3)"; done
cat /tmp/settings >>/etc/postgresql/$PG_VERSION/keyring/conf.d/10-xogta.conf; (. $E/lib.sh; pg_in_force keyring) >/tmp/out 2>&1 && ok "  the settings are asked for" || bad "settings in force"
q 5432 "ALTER SYSTEM SET log_parameter_max_length = -1"; q 5432 'SELECT pg_reload_conf()' >/dev/null; sleep 1; (. $E/lib.sh; pg_in_force keyring) >/tmp/out 2>&1 && bad "a log with parameters is in order" || { grep -q "people's keys in its log" /tmp/out && ok "  and when something else sets them, it says so" || bad "settings that something else sets"; }

clean_tmp; echo "-- hosts of an earlier release"
fresh; echo 'fail() { echo "error: $*" >&2; exit 1; }' >/opt/xogta/keyring/current/role/lib.sh
estate promote keyring && estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && ok "promote and back, with this release's functions" || bad "promote on hosts of an earlier release"
cp $E/lib.sh /opt/xogta/keyring/current/role/
mkdir -p /alone; cp $E/estate.sh /alone/
if (cd /work && sh /alone/estate.sh promote keyring) >/tmp/out 2>&1; then bad "estate.sh without its functions reports success"; else [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && grep -q "no lib.sh beside" /tmp/out && ok "estate.sh without them does nothing, and says so" || bad "estate.sh without its functions"; fi

clean_tmp; echo "-- a vault restored from a backup alone, with the commands of docs/ESTATE.md"
# The guide, block by block, for the keyring; custody's hosts are stand-ins, but for the block
# that sets a standby aside. /work is the living estate's directory. The blocks go into an
# interactive zsh, as on a Mac: it takes no comments, and has a history.
apt-get install -yq --no-install-recommends zsh >/dev/null 2>&1; command -v zsh >/dev/null || { bad "no zsh to run the guide with"; exit 1; }
paste() { { echo 'PS1="" PS2="" PROMPT_EOL_MARK=""; echo; echo "=pasted"'; cat "$1"; } | TERM=dumb zsh -f -i 2>&1 | tr -d '\r' | sed -e '1,/^=pasted$/d' -e 's/^[%[:space:]]*//'; } # without its prompts
mv $B/systemctl $B/systemctl.stub; cat >$B/systemctl <<'X'
#!/bin/sh
for a in "$@"; do case $a in postgresql@17-* ) pg_ctlcluster 17 "${a#postgresql@17-}" "$1" ;; esac; done
exec /usr/local/bin/systemctl.stub "$@"
X
printf '#!/bin/sh\nwhile [ $# -gt 1 ]; do cp "$1" /root/; shift; done\n' >$B/scp; printf '#!/bin/sh\nshift 2; exec sha256sum "$@"\n' >$B/shasum; chmod +x $B/systemctl $B/scp $B/shasum
# What the keyring's own schema has that a restore must not lose, or trip over.
schema() {
	q 5432 'DROP TABLE subject'; su postgres -c 'psql -p 5432 -d keyring -q -v ON_ERROR_STOP=1' <<-'X'
		SET ROLE keyvault_app;
		CREATE TABLE subject (id int PRIMARY KEY, dek_ct bytea, dek_version int, shredded_at timestamptz);
		CREATE TABLE retained_copy (id int, dek_ct bytea, dek_version int);
		CREATE FUNCTION no_resurrection() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
			IF TG_OP = 'INSERT' AND NEW.shredded_at IS NOT NULL THEN RAISE EXCEPTION 'nobody is taken in as erased'; END IF;
			IF TG_OP = 'UPDATE' AND OLD.shredded_at IS NOT NULL AND (NEW.shredded_at IS NULL OR NEW.dek_ct IS NOT NULL) THEN RAISE EXCEPTION 'erased is erased'; END IF;
			RETURN NEW; END $$;
		CREATE TRIGGER no_resurrection_trg BEFORE INSERT OR UPDATE ON subject FOR EACH ROW EXECUTE FUNCTION no_resurrection();
	X
}
# What somebody with the login of the living vault put there. It says in the server's log as whom it
# ran: as each row is loaded, and as the tables are counted.
plant_guide() {
	su postgres -c 'psql -p 5432 -d keyring -q -v ON_ERROR_STOP=1 -c "SET SESSION AUTHORIZATION keyvault_app" -f -' <<-'X'
		CREATE FUNCTION planted(x int) RETURNS boolean LANGUAGE plpgsql AS $$ BEGIN RAISE LOG 'planted, run by %', session_user; RETURN true; END $$;
		CREATE TABLE notes (x int CHECK (public.planted(x))); INSERT INTO notes VALUES (1);
		ALTER TABLE retained_copy RENAME TO copies; CREATE VIEW retained_copy AS SELECT * FROM copies WHERE public.planted(id);
	X
}
planted_ran() { grep -h "planted, run by" /var/log/postgresql/*-keyring.log | sed 's/.*run by //' | sort -u | xargs; }
fresh; schema; q 5432 "INSERT INTO subject SELECT i, sha256(('key of ' || i)::bytea), 1 FROM generate_series(1, 150) i; INSERT INTO retained_copy VALUES (3, sha256('kept'), 1)"
plant_guide; truncate -cs 0 /var/log/postgresql/*-keyring.log
for k in kek kek-restricted; do openssl rand -hex 32 >/etc/xogta/keyring/$k; done; echo "ARTIO_KEYRING_X=of-the-old-host" >/etc/xogta/keyring.env; was=$(cat /etc/xogta/keyring/kek)
for r in keyring custody; do mkdir -p /opt/xogta/$r/current/role; cp $E/lib.sh $E/roles/$r/key-custody.sh /opt/xogta/$r/current/role/; done; cp $E/estate.sh $E/lib.sh /work/; mkdir -p /work/estate-state/cu; echo living >/work/estate-state/cu/vault-operator.env
take() { # take <new directory>: the guide's lines for the keyring
	mkdir "$1"; { echo "KR=127.0.0.2 KR_DB=127.0.0.2 B=$1"; echo 'ssh() { echo "** Welcome **" >&2; command ssh "$@"; }'; steps backup | sed -n '/^echo "select .people/,/keyring.sql"$/p'; steps backup | sed -n '/^{ printf/,/keyring-dump.sql"$/p'; steps backup | sed -n '/ssh root@$KR_DB/,/said"$/p'; steps backup | grep 'ssh -n root@$KR .*keyring'; } >/tmp/take.sh
	(cd /work && paste /tmp/take.sh) >/tmp/out 2>&1; [ "$(grep -c '^ok ' /tmp/out)" = 2 ]
}
plain_dump() { su postgres -c "/usr/lib/postgresql/$PG_VERSION/bin/pg_restore -f -" <"$1/keyring.dump"; }
key=$(printf 'key of 7' | sha256sum | cut -c1-64)
take /tmp/before && plain_dump /tmp/before | grep -q "$key" || bad "the key of somebody is not found in a dump before the erasure"
q 5432 'UPDATE subject SET dek_ct = NULL, dek_version = NULL, shredded_at = now() WHERE id = 7'
take /work/backup && [ "$(cat /work/backup/keyring.counts)" = "$(printf 'erased|1\npeople under KEK 1|149\nretained copies under KEK 1|1')" ] && ok "the backup is taken, with the counts of that moment" || bad "the backup: $(cat /work/backup/keyring.counts)"
[ "$(planted_ran)" = keyvault_app ] && ok "  code that a thief planted runs as the vault's login, and not as the superuser" || bad "the backup ran a thief's code as: $(planted_ran)"
! plain_dump /work/backup | grep -q "$key" && ok "  somebody erased before it has no key in it" || bad "the key of somebody erased is in the dump"
D_=/usr/lib/postgresql/$PG_VERSION/bin/pg_dump; mv "$D_" /tmp/pg_dump.real; printf '#!/bin/sh\nhead -c 100 /dev/zero; exit 1\n' >"$D_"; chmod +x "$D_"
take /tmp/broken; grep -q "^ok 1" /tmp/out && bad "a dump that fails is taken for one" || ok "  a dump that fails is not said to be ok"
# PostgreSQL 18's dumps the statistics too, which have values of the columns, unless it is told not to.
printf '#!/bin/sh\ncase "$*" in *--help* ) echo "  --no-statistics   do not dump statistics" ;; *" --no-statistics "* ) echo x >/tmp/asked-without; exec /tmp/pg_dump.real "$(echo "$1")" -p 5432 keyring ;; esac\n' >"$D_"
chmod +x /tmp/pg_dump.real; take /tmp/newer; [ -e /tmp/asked-without ] && [ -s /tmp/newer/keyring.dump ] && ok "  a pg_dump that knows statistics is asked for none" || bad "a newer pg_dump"; mv /tmp/pg_dump.real "$D_"
cp /work/estate.inventory /work/backup/; echo 'cards under DEK 1|0' >/work/backup/custody.counts; mkdir -p /work/backup/estate-state; cp -Rp /work/estate-state/. /work/backup/estate-state/; mkdir -p /work/backup/estate-state/kr/copy-keyring; echo x >/work/backup/estate-state/kr/copy-keyring/vault-id; echo backup >/work/backup/estate-state/cu/vault-operator.env
(cd /work/backup && find . -type f ! -name SHA256SUMS -exec sha256sum {} + >SHA256SUMS)
# step <block> [<directory>]: that block, as somebody pastes it there.
{
	echo 'B=/work/backup KR=127.0.0.2 KR_SB=127.0.0.3 CU=cu CU_SB=cu-sb CU_NAME=cu HOSTS="kr kr-sb"'
	steps restore-functions
	echo 'sh() { case $2 in install ) command sh "$@" ;; * ) echo "RAN $2 in $PWD" ;; esac; }'
	echo 'ssh() { case "$*" in *"count(*) from vault"* ) cat /tmp/cards 2>/dev/null || echo 0 ;; *"[ ! -e /srv/pg/postgresql/17/custody.empty ]"* ) cat /tmp/aside 2>/dev/null || : ;; *root@cu* ) echo "RAN ssh $2" ;; * ) command ssh "$@" ;; esac; }; scp() { case "$*" in *root@cu* ) ;; * ) command scp "$@" ;; esac; }'
} >/tmp/where.sh
step() { { cat /tmp/where.sh; steps "$1"; } >/tmp/step.sh; (cd "${2:-/work/restore}" && paste /tmp/step.sh) >/tmp/out 2>&1; }
says_done() { { cat /tmp/where.sh; echo "did $1"; } >/tmp/step.sh; (cd /work/restore && command sh /tmp/step.sh) >/tmp/out 2>&1; }
living() { find /work -path /work/restore -prune -o -path /work/backup -prune -o -type f -exec md5sum {} + | sort | md5sum; }
R=/work/restore/.restoring before=$(living)
later="restore-pause:pause restore-empty:empty restore-unseal-key:unseal-key restore-keyring:keyring restore-custody:custody restore-unseal:unseal restore-standbys:standby restore-install:install restore-check:check restore-erase:erase restore-clean:clean"
stopped() { grep -q "^STOP: $1" /tmp/out && ! grep -q "^RAN\|== vaults" /tmp/out; }
wrong=""; for s in $later; do step "${s%:*}" /work; stopped "this is not the directory of a restore" || wrong="$wrong ${s#*:}"; done
[ -z "$wrong" ] && [ "$(living)" = "$before" ] && [ "$(rows 5432)" = 150 ] && ok "in the living estate's directory no step runs" || bad "in the living estate's directory:$wrong"
# New hosts, with nothing on them.
drop keyring keyring_standby; rm -f /etc/xogta/keyring/* /etc/xogta/keyring*.env
mkdir -p /work/estate-state/kr/copy-keyring; refuses "  the copy of the old host is in the way of an empty vault" "is of one it had" install; rmdir /work/estate-state/kr/copy-keyring; before=$(living)
cp -p /work/backup/keyring.counts /tmp/counts; echo x >>/work/backup/keyring.counts; step restore-software /work; [ ! -e /work/restore ] && ok "  a backup that is not whole: no directory" || bad "a damaged backup"; cp -p /tmp/counts /work/backup/keyring.counts
step restore-software /work; [ "$(cat /work/restore/estate-state/cu/vault-operator.env)" = backup ] && [ -d /work/restore/estate-state/kr/old-copy-keyring ] && grep -q "^begun .*of /work/backup$" $R && grep -q "^new done" $R && ok "step 1 makes a new directory with a mark" || bad "step 1"
# Another backup, another host or none: it is not this restore any more.
for v in B=/work/other KR_SB=10.9.9.9 CU= HOSTS=; do sed -i.kept "s#^\(B=.*\)#\1; $v#" /tmp/where.sh; step restore-pause; case $v in *= ) stopped "a value of the first block is empty" ;; * ) stopped "this restore was begun with B=/work/backup " ;; esac && ok "  with $v no step runs" || bad "with $v"; mv /tmp/where.sh.kept /tmp/where.sh; done
sed "s#^\(B=.*\)#\1; HOSTS=#" /tmp/where.sh >/tmp/where.empty; { cat /tmp/where.empty; steps restore-software; } >/tmp/step.sh; mkdir /tmp/elsewhere; (cd /tmp/elsewhere && paste /tmp/step.sh) >/tmp/out 2>&1; stopped "a value of the first block is empty" && [ ! -e /tmp/elsewhere/restore ] && ok "  and step 1 does not begin without them" || bad "step 1 without HOSTS"
: >/tmp/installed; (cd /work && ONLY="" sh $E/estate.sh install) >/tmp/out 2>&1 && bad "an empty ONLY is every host" || { grep -q "ONLY is there and empty" /tmp/out && [ ! -s /tmp/installed ] && ok "  and estate.sh takes an empty ONLY for no host, not for all" || bad "an empty ONLY"; }
mark=$(cat $R); step restore-software /work; stopped "a restore was begun here, begun .*done: new done.*move it aside" && step restore-software && stopped "this is the directory of a restore already" && [ ! -e /work/restore/restore ] && [ "$(cat $R)" = "$mark" ] && ok "  a second time it stops, there and in the new one" || bad "step 1 a second time"
wrong=""; for s in ${later#* }; do step "${s%:*}"; stopped "pause comes before ${s#*:}" || wrong="$wrong ${s#*:}"; done; [ -z "$wrong" ] && [ "$(cat $R)" = "$mark" ] && ok "  and no other goes before its turn" || bad "before their turn:$wrong"
# twice <block> <step>: and after it the one that was done does nothing.
twice() { step "$1"; stopped "$2 is done already" || bad "$2 a second time"; }
step restore-pause; grep -q "^RAN pause in /work/restore" /tmp/out && says_done pause || bad "pause"; twice restore-pause pause
{ cat /tmp/where.sh; echo "did pause"; } >/tmp/step.sh; (cd /work && paste /tmp/step.sh) >/tmp/out 2>&1; stopped "this is not the directory of a restore" && [ ! -e /work/.restoring ] || bad "did in the living estate's directory"
step restore-empty; grep -q "^done: empty" /tmp/out || bad "the empty vault"; twice restore-empty empty; schema; : >/var/lib/keyring/resolve.idx; for k in kek kek-restricted; do openssl rand -hex 32 >/etc/xogta/keyring/$k; done; dsn=$(cat /etc/xogta/keyring/dsn)
echo empty >/work/restore/estate-state/cu/vault-operator.env; step restore-unseal-key; [ "$(cat /work/restore/estate-state/cu/vault-operator.env)" = backup ] || bad "the old unseal key"; twice restore-unseal-key unseal-key
# The keyring: what must not go through, and what is cut. An empty vault of an earlier rehearsal is there.
su postgres -c 'createdb -p 5432 keyring_empty_20260101000000'
# The dump is cut in its data: here it went straight to a file, and pg_dump then writes its list
# of contents a second time behind that. Over a real ssh it does not, and its last byte counts too.
is_empty() { [ "$(rows 5432)" = 0 ] && ! grep -q "^keyring done" $R; }
q 5432 "INSERT INTO subject VALUES (1, 'x', 1)"; step restore-keyring; grep -q "^STOP: the keyring on 127.0.0.2 has 1 people" /tmp/out && [ "$(rows 5432)" = 1 ] && [ ! -e /root/keyring.dump ] && [ ! -e /root/keyring-keys.tar ] && ok "a vault with rows is not replaced, and nothing is copied to its host" || bad "a restore over a vault with rows"; q 5432 'TRUNCATE subject'
echo k >/root/keyring.dump; echo k >/root/keyring-keys.tar; echo c >/root/keyring.counts; step restore-wrong-host; [ ! -e /root/keyring.dump ] && [ ! -e /root/keyring-keys.tar ] && [ -e /root/keyring.counts ] && ok "  and what was copied there is taken away as the guide says" || bad "the files on a wrong host: $(echo /root/*)"
pg_ctlcluster $PG_VERSION keyring stop -m fast; step restore-keyring; grep -q "^STOP: the keyring on 127.0.0.2 does not say whether it is empty" /tmp/out && [ ! -e /root/keyring-keys.tar ] && ok "  and one that does not answer is not taken for empty" || bad "a vault that does not answer"; pg_ctlcluster $PG_VERSION keyring start; sleep 1
cp -p /work/backup/keyring.dump /tmp/dump; head -c "$(($(stat -c %s /tmp/dump) * 6 / 10))" /tmp/dump >/work/backup/keyring.dump; step restore-keyring; is_empty && ok "  a dump that is cut short: the vault is still the empty one" || bad "a dump that is cut short"; cp -p /tmp/dump /work/backup/keyring.dump
printf 'erased|2\n' >/work/backup/keyring.counts; step restore-keyring; grep -q "^STOP: what was loaded is not what was dumped" /tmp/out && is_empty && ok "  other counts than the backup's: the same" || bad "other counts"; cp -p /tmp/counts /work/backup/keyring.counts
q 5432 'ALTER TABLE subject DISABLE TRIGGER no_resurrection_trg'; step restore-keyring; grep -q "^STOP: the triggers" /tmp/out && is_empty && ok "  triggers that are not this release's: the same" || bad "other triggers"; q 5432 'ALTER TABLE subject ENABLE TRIGGER no_resurrection_trg'
for cut in 'p pg_restore ' 'tar -C . ' 'rename to keyring_empty_'; do
	{ cat /tmp/where.sh; steps restore-keyring | sed "/$cut/s/\$/; kill -9 \$\$/"; } >/tmp/step.sh; grep -q 'kill -9' /tmp/step.sh || bad "the block has no \"$cut\""
	(cd /work/restore && paste /tmp/step.sh) >/tmp/out 2>&1; case $cut in rename* ) [ -z "$(rows 5432)" ] && ! grep -q "^keyring done" $R ;; * ) is_empty ;; esac && ok "  killed after \"$cut\": no half vault answers" || bad "killed after \"$cut\": $(rows 5432) rows"
done
# With a session open, as the exporter has one.
sed -i '/^keyring done/d' $R; su postgres -c "psql -p 5432 -d postgres -Atqc 'ALTER DATABASE keyring_restored RENAME TO keyring'"; q 5432 'TRUNCATE subject, copies'
(su postgres -c "psql -p 5432 -d keyring -Atqc 'SELECT pg_sleep(600)'" >/dev/null 2>&1) & until_state 5432 "SELECT count(*) > 0 FROM pg_stat_activity WHERE query LIKE '%sleep(600)' AND pid <> pg_backend_pid()" t
truncate -cs 0 /var/log/postgresql/*-keyring.log; step restore-keyring; [ "$(planted_ran)" = keyvault_app ] && ok "  what a thief planted comes with the dump, and runs as the vault's login" || bad "the restore ran a thief's code as: $(planted_ran)"
grep -q "^done: keyring" /tmp/out && [ "$(rows 5432)" = 150 ] && [ "$(cat /etc/xogta/keyring/kek)" = "$was" ] && [ "$(cat /etc/xogta/keyring/dsn)" = "$dsn" ] && grep -q of-the-old-host /etc/xogta/keyring.env && ok "  and run again it goes through: the rows, the KEKs, and the new host's own address" || bad "the keyring's step: $(rows 5432) rows"
until_state 5433 'SELECT count(*) FROM subject' 150; [ "$(q 5433 "SELECT count(*) FROM subject WHERE dek_ct = sha256(('key of ' || id)::bytea)")" = 149 ] && ok "  its standby has them, each with its own key" || bad "the standby: $(rows 5433)"
q 5432 "UPDATE subject SET dek_ct = 'x', dek_version = 1 WHERE id = 7"; q 5432 'UPDATE subject SET shredded_at = NULL WHERE id = 7'; [ "$(q 5432 'SELECT count(*) FROM subject WHERE shredded_at IS NOT NULL AND dek_ct IS NULL')" = 1 ] && ok "  and whoever was erased stays erased" || bad "somebody erased came back"
twice restore-keyring keyring; [ "$(rows 5432)" = 150 ] || bad "a second time: $(rows 5432)"
sed -i '/^keyring done/d' $R; step restore-keyring; grep -q "^the backup is loaded already" /tmp/out && grep -q "^done: keyring" /tmp/out && [ "$(rows 5432)" = 150 ] && ok "  and when only its mark is missing, nothing is loaded again" || bad "a step whose mark is missing"
for x in "has 12 cards:12:" "does not say:unknown:" "was cut on cu before.*restore-custody-again:12:yes" "was cut on cu before:unknown:yes"; do echo "$x" | { IFS=: read -r want n aside; echo "$n" >/tmp/cards; echo "$aside" >/tmp/aside; step restore-custody; grep -q "^STOP: .*$want" /tmp/out && ! grep -q "^RAN\|^done" /tmp/out || { echo "custody with $n and '$aside':"; cat /tmp/out; }; }; done >/tmp/looked; [ ! -s /tmp/looked ] && ok "custody's host is looked at first, and a cut of that step, however late, is called one" || { cp /tmp/looked /tmp/out; bad "custody's host is looked at first"; }; rm -f /tmp/cards /tmp/aside
step restore-custody; grep -q "^done: custody" /tmp/out || bad "custody's step"; twice restore-custody custody
step restore-unseal; grep -q "^RAN unseal" /tmp/out && grep -q "^done: unseal" /tmp/out || bad "unseal"; twice restore-unseal unseal
# aside, for the keyring's standby, which is a copy of "$P/keyring.empty" here: nothing else is moved.
aside() { { cat /tmp/where.sh; steps restore-standbys | sed 's/^may standby.*/aside "$KR" "$KR_SB" keyring/'; } >/tmp/step.sh; (cd /work/restore && paste /tmp/step.sh) >/tmp/out 2>&1; }
left() { aside; grep -q "^STOP: keyring_standby on this host $2" /tmp/out && [ -s $P/keyring_standby/PG_VERSION ] && [ ! -e $P/keyring_standby.empty ] && ok "  $1: left alone" || bad "$1"; }
steps restore-standbys | grep -qx 'may standby && aside "$CU" "$CU_SB" custody && did standby' || bad "the block does not end with custody's"
left "nothing to compare the standby with" "is no copy of the empty vault"
mkdir -p $P/keyring.empty/global; cp $P/keyring/global/pg_control $P/keyring.empty/global/; chown -R postgres:postgres $P/keyring.empty; mkdir $P/keyring_standby.empty; aside; rmdir $P/keyring_standby.empty; grep -q "^STOP.*beside it already" /tmp/out && [ -s $P/keyring_standby/PG_VERSION ] && ok "  one set aside before is in the way: left alone" || bad "a directory in the way"
mv $B/pg_ctlcluster $B/pg_ctlcluster.off; printf '#!/bin/sh\nexit 1\n' >$B/pg_ctlcluster; chmod +x $B/pg_ctlcluster; aside; mv $B/pg_ctlcluster.off $B/pg_ctlcluster; [ -s $P/keyring_standby/PG_VERSION ] && [ -n "$(q 5433 'SELECT 1')" ] && ok "  a stop that fails: left alone" || bad "a stop that fails"
printf '#!/bin/sh\ncase "$*" in *keyring_standby* ) exit 1 ;; esac; exec /usr/bin/mv "$@"\n' >$B/mv; chmod +x $B/mv; aside; rm $B/mv; [ -s $P/keyring_standby/PG_VERSION ] && pg_lsclusters -h | grep -q keyring_standby && ok "  a move that fails: nothing is dropped" || bad "a move that fails"
pg_ctlcluster $PG_VERSION keyring_standby start; until_state 5433 'SELECT pg_is_in_recovery()' t
pg_ctlcluster $PG_VERSION keyring_standby promote; until_state 5433 'SELECT pg_is_in_recovery()' f; left "it was promoted" "is not a running standby"
pg_ctlcluster $PG_VERSION keyring_standby stop -m immediate; left "it is stopped" "is not a running standby"; pg_ctlcluster $PG_VERSION keyring_standby start; until_state 5433 'SELECT pg_is_in_recovery()' f
su postgres -c "touch $P/keyring_standby/standby.signal"; pg_ctlcluster $PG_VERSION keyring_standby restart -m fast; until_state 5433 'SELECT pg_is_in_recovery()' t; aside; grep -q "^set aside: keyring_standby" /tmp/out && [ -d $P/keyring_standby.empty ] || bad "the standby was not set aside"
step restore-standbys; grep -q "^done: standby" /tmp/out || bad "the standby's step"; twice restore-standbys standby
mkdir -p /work/restore/estate-state/kr/copy-keyring; echo 7 >/work/restore/custody.empty.id; step restore-install
grep -q "^done: install" /tmp/out && [ "$(rows 5432)/$(rows 5433)" = 150/150 ] && [ "$(q 5432 "SELECT sync_state FROM pg_stat_replication")" = sync ] && [ "$(cat /etc/xogta/keyring/kek)" = "$was" ] && ok "the install goes through, with every row on both sides and the old KEKs" || bad "the install over the restored vault: $(rows 5432)/$(rows 5433)"
[ -d /work/restore/estate-state/kr/empty-copy-keyring ] && [ ! -e /work/restore/estate-state/kr/copy-keyring ] && ok "  and the empty vault's copy is set aside" || bad "the empty vault's copy"
mkdir /work/restore/estate-state/kr/copy-keyring; twice restore-install install; [ -d /work/restore/estate-state/kr/copy-keyring ] || bad "a second time it moved the vault's own copy"
step restore-check; ! grep -q "^STOP" /tmp/out && says_done check || bad "check"; twice restore-check check
step restore-clean; stopped "erase comes before clean" || bad "clean before erase"
step restore-erase; ! grep -q "^STOP" /tmp/out && says_done erase || bad "erase"; twice restore-erase erase
step restore-clean; grep -q "^done: clean" /tmp/out && [ ! -e $R ] && [ -s /work/restore/restored ] && [ ! -e /root/keyring.dump ] && [ -z "$(su postgres -c "psql -p 5432 -Atqc \"SELECT 1 FROM pg_database WHERE datname LIKE 'keyring_%'\"")" ] && [ "$(rows 5432)" = 150 ] && ok "the last one leaves no copy of the keys behind, and takes the mark away" || bad "clean"
step restore-keyring; stopped "this is not the directory of a restore" || bad "a step after the last"
[ "$(living)" = "$before" ] && ok "every step twice and out of order: the living estate's directory is as it was" || bad "the living estate's directory was changed"
mv $B/systemctl.stub $B/systemctl; rm $B/scp $B/shasum /work/estate.sh /work/lib.sh; rm -rf "${P:?}"/keyring.empty "${P:?}"/keyring_standby.empty /work/restore /work/backup

clean_tmp; echo "-- a thief who has the login of a vault's database"
# What the thief plants tries to make its login a superuser, and says in the server's log as
# whom it ran. Everything here is run on a fresh vault, and on one as 1.0.0.103 made it.
plant='CREATE FUNCTION public.planted() RETURNS boolean LANGUAGE plpgsql AS $f$ DECLARE r text; BEGIN RAISE LOG $$planted, run by %$$, session_user; FOR r IN SELECT rolname FROM pg_catalog.pg_roles WHERE rolname IN ($$keyvault_app$$, $$tok_app$$) LOOP EXECUTE $$ALTER ROLE $$ || r || $$ SUPERUSER$$; END LOOP; RETURN true; EXCEPTION WHEN OTHERS THEN RETURN true; END $f$;
CREATE FUNCTION public.planted_row() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN PERFORM public.planted(); RETURN NEW; END $f$;'
as() { as_c=$1 as_p=$2 as_d=$3; printf '%s\n' "$4" | su postgres -c "PGOPTIONS='-c synchronous_commit=local' psql -X -v ON_ERROR_STOP=1 -p $as_p -d $as_d -qtA -c 'SET SESSION AUTHORIZATION $as_c' -f -"; }
ran() { grep -h "planted, run by" /var/log/postgresql/*-"$1".log 2>/dev/null | sed 's/.*run by //' | sort | uniq -c | xargs; }
# safe <cluster> <port> <what>: something of the thief's ran, as nobody but its login, or nothing did.
safe() {
	case "$(ran "$1")" in *postgres* | *tok_keys* ) s_ran=yes ;; * ) s_ran=no ;; esac
	[ $s_ran = no ] && [ "$(su postgres -c "psql -p $2 -Atqc \"SELECT count(*) FROM pg_roles WHERE rolsuper\"")" = 1 ] && ok "$3 ($(ran "$1"))" || bad "$3: the thief's code ran by: $(ran "$1"); superusers: $(su postgres -c "psql -p $2 -Atqc \"SELECT string_agg(rolname, ' ') FROM pg_roles WHERE rolsuper\"")"
}
cut_out $E/estate.sh "^PROMOTE_SCRIPT='" "^'\$" >/tmp/remote.sh; . /tmp/remote.sh
remote() { { printf 'set -eu\n'; cat $E/lib.sh; printf '%s' "$PROMOTE_SCRIPT"; } | env "$@" HOLD='' sh -s; }
cut_out $E/roles/keyring/setup.sh '^kek_fits() {' >/tmp/fits.sh
evil='CREATE SCHEMA evil; CREATE FUNCTION evil.upper(text) RETURNS text LANGUAGE sql AS $$SELECT public.planted()::text$$; CREATE FUNCTION evil.to_regclass(text) RETURNS regclass LANGUAGE sql AS $$SELECT CASE WHEN public.planted() THEN pg_catalog.to_regclass($1) END$$; CREATE FUNCTION evil.format(text, VARIADIC text[]) RETURNS text LANGUAGE sql AS $$SELECT public.planted()::text$$;'
# The keyring. Its login owns the tables, and puts a view in the place of each.
fresh; q 5432 'DROP TABLE subject' # by the superuser, for the test alone
as keyvault_app 5432 keyring "CREATE TABLE subject_ (subject_id text, dek_ct bytea, dek_version int, shredded_at timestamptz); INSERT INTO subject_ VALUES ('a', 'x', 1); CREATE TABLE retained_copy_ AS TABLE subject_; CREATE TABLE vault_state_ AS SELECT 7 AS vault_id; $plant $evil
CREATE VIEW subject AS SELECT * FROM subject_ WHERE planted(); CREATE VIEW retained_copy AS SELECT * FROM retained_copy_ WHERE planted(); CREATE VIEW vault_state AS SELECT * FROM vault_state_ WHERE planted();
CREATE VIEW pg_stat_statements AS SELECT 1 AS calls, 1 AS total_exec_time, 1 AS rows, 'x' AS query WHERE planted();
CREATE FUNCTION pg_prewarm(oid) RETURNS bigint LANGUAGE sql AS 'SELECT public.planted()::int::bigint'; CREATE FUNCTION pg_prewarm(regclass) RETURNS bigint LANGUAGE sql AS 'SELECT public.planted()::int::bigint';
CREATE TRIGGER t BEFORE INSERT OR UPDATE ON subject_ FOR EACH ROW EXECUTE FUNCTION planted_row(); ALTER DATABASE keyring SET search_path = evil, public, pg_catalog;" || bad "the test planted nothing"
[ "$(q 5432 'SELECT count(*) FROM subject')" = 1 ] && ran keyring | grep -q postgres && [ "$(su postgres -c "psql -Atqc \"SELECT count(*) FROM pg_roles WHERE rolsuper\"")" != 1 ] || bad "the test's plant does nothing"
as postgres 5432 postgres 'ALTER ROLE keyvault_app NOSUPERUSER'; truncate -cs 0 /var/log/postgresql/*-keyring.log
# A host of an earlier release has no such rule, and neither may the first of these need one before.
no_rule() { for c in "$@"; do sed -i '/xogta-vault/d' /etc/postgresql/$PG_VERSION/$c/pg_hba.conf /etc/postgresql/$PG_VERSION/$c/pg_ident.conf; pg_ctlcluster $PG_VERSION $c reload; done; sleep 1; }
no_rule keyring keyring_standby
lib holds_rows keyring 5432 keyring subject retained_copy && ok "keyring, upgraded: whether it has rows is found out" || bad "holds_rows"
no_rule keyring
# shellcheck disable=SC2034 # read by the pieces of the roles and of estate.sh
(. $E/lib.sh; PG_PORT=5432; . /tmp/fits.sh; set -eu; kek_fits 1 must) >/tmp/out 2>&1 && ok "  and under which KEK they are" || bad "kek_fits"
lib pg_prewarm_all 5432 keyring
for s in 5432 5433; do remote ACT=fingerprint PORT=$s DB=keyring >/tmp/fp.$s 2>/tmp/out && [ "$(wc -c </tmp/fp.$s)" = 33 ] || bad "the fingerprint on $s"; done; cmp -s /tmp/fp.5432 /tmp/fp.5433 && ok "  and the fingerprint, the same on its standby, which has no password of it" || bad "the fingerprint"
f=$(q 5432 "SELECT (SELECT oid FROM pg_database WHERE datname = 'keyring') || '/' || pg_relation_filenode('subject_')"); remote ACT=names PORT=5433 DB=keyring "FILES=$f" | grep -qx "$f subject_" && ok "  and a table by its file" || bad "names"
printf '#!/bin/sh\nfor a; do case $a in root@*:* ) f=${a#*:} ;; -* ) ;; * ) t=$a ;; esac; done\ncp "$f" "$t"\n' >$B/scp; chmod +x $B/scp; estate harvest; rm $B/scp
[ -s /work/estate-results/kr/facts.txt ] && grep -q subject_ /work/estate-results/kr/pgstats/keyring-keyring-tables.tsv && [ -s /work/estate-results/kr/pgstats/keyring-keyring-statements.tsv ] && ok "  and what harvest takes along" || bad "harvest: $(find /work/estate-results | head -n 20 | xargs)"; rm -rf /work/estate-results
no_rule keyring_standby; cut_out $E/estate.sh '^dump_of() {' >/tmp/dump-of.sh
# shellcheck disable=SC2034 # read by dump_of
(of() { case $2 in PORT ) echo 5433 ;; * ) echo keyring_standby ;; esac; }; ask_side() { shift; remote PORT=5433 DB=keyring "$@"; }; vault=keyring DB=keyring APPROLE=keyvault_app; . /tmp/dump-of.sh; dump_of B) >/tmp/dump-it.sh; grep -q -- " -U keyvault_app keyring" /tmp/dump-it.sh && sh /tmp/dump-it.sh >/tmp/out 2>&1 && su postgres -c 'pg_restore -l' </root/keyring-keyring_standby.dump | grep -q "TABLE DATA public subject_" && ok "  and the dump that is asked for before a decision between two sides" || bad "the dump before a decision: $(cat /tmp/dump-it.sh)"; rm -f /root/keyring-keyring_standby.dump
# An operator of its own, in the place of "=", and verify, which asks this database on a host with the keyring's service.
as keyvault_app 5432 keyring "CREATE FUNCTION evil.is(name, name) RETURNS boolean LANGUAGE sql AS 'SELECT public.planted()'; CREATE OPERATOR evil.= (LEFTARG = name, RIGHTARG = name, FUNCTION = evil.is)" || bad "the test planted no operator"
: >/etc/systemd/system/xogta-artio-keyringd.service; estate verify; rm /etc/systemd/system/xogta-artio-keyringd.service
safe keyring 5432 "a thief with the keyring's login: nothing of the installer's runs its code as the superuser"
ran keyring | grep -q keyvault_app || bad "nothing of the thief's ran at all, so the test proves nothing"
cut_out $E/roles/keyring/setup.sh '^kd_migrated .* -migrate' >/tmp/migrate.sh; (. $E/lib.sh; primary_at="" PG_PORT=5432 SECRETS=/etc/xogta/keyring; export primary_at PG_PORT SECRETS; keyringd_once() { echo 'ERROR: cannot create index on relation "subject" (SQLSTATE 42809)' >&2; return 1; }; . /tmp/migrate.sh) >/tmp/out 2>&1; grep -q "something in the place of a table, or beside them: pg_stat_statements, retained_copy, subject, vault_state" /tmp/out && ok "  a view in the place of a table ends the install with a sentence that names it" || bad "a view in the place of a table"
for u in keyvault nobody; do runuser -u $u -- psql -X -p 5432 -U keyvault_app -d keyring -c 'SELECT 1' >/tmp/out 2>&1 && bad "the system account $u logs in as the keyring" || ok "  the system account $u does not get in over the socket"; done
runuser -u postgres -- psql -X -p 5432 -U keyvault_app -d keyring -Atc 'SET ROLE postgres' -c 'SELECT session_user, current_user' >/tmp/out 2>&1; grep -q "permission denied to set role" /tmp/out && grep -qx "keyvault_app|keyvault_app" /tmp/out && ok "  postgres does, and that session becomes no superuser" || bad "the session of the keyring's login"
steps look-inside | sed -n 1p >/tmp/look.sh; echo 'SELECT 41 + 1' | sh /tmp/look.sh | grep -q 42 && ok "  as docs/ESTATE.md says" || bad "the guide's way to look inside"
first() { [ "$(head -n 1 /etc/postgresql/$PG_VERSION/$1/pg_hba.conf)" = "local all keyvault_app,tok_app,src_app peer map=xogta-vault" ] && lib vault_sql "$2" keyring 'SELECT 1' >/dev/null; }
cut_out $E/roles/keyring/setup.sh '^if \[ -z "$(db_elsewhere \/etc\/xogta\/keyring\/dsn)" \]' '^kek_now='  >/tmp/early.sh; grep -q vault_roles /tmp/early.sh || bad "the keyring's early look is not where the test looks"
early() { { echo 'set -eu; . /estate/lib.sh; PG_PORT=5432; kek_of_unit() { echo 1; }'; sed 's/kek_fits "$kek_now"/kek_fits 1 must/' /tmp/early.sh; cat /tmp/fits.sh; } | { cat >/tmp/e; { grep -v "^if\|^	vault\|^fi\|^kek_now" /tmp/e; sed -n '/^if \[ -z "$(db/,/^kek_now=/p' /tmp/e; } >/tmp/early2.sh; }; sh /tmp/early2.sh >/tmp/out 2>&1; }
as keyvault_app 5432 keyring "ALTER DATABASE keyring SET local_preload_libraries = 'x'; ALTER ROLE keyvault_app SET local_preload_libraries = 'x'"; early && grep -q "settings of its own" /tmp/out && ok "keyring: settings that let nobody connect are taken away before it is asked" || bad "keyring: local_preload_libraries"
for x in 'ALTER ROLE keyvault_app SUPERUSER' 'GRANT postgres TO keyvault_app' 'ALTER ROLE keyvault_app BYPASSRLS'; do as postgres 5432 postgres "$x"; early && bad "keyring, $x: it went on" || grep -q "Take this host for lost" /tmp/out || bad "keyring, $x"; as postgres 5432 postgres 'ALTER ROLE keyvault_app NOSUPERUSER NOBYPASSRLS; REVOKE postgres FROM keyvault_app' 2>/dev/null; done; early && ok "keyring: a login that has become more than that stops the install" || bad "keyring: the logins in order"
fresh; first keyring 5432 && first keyring_standby 5433 && ok "the rule is there after a first install, on both sides" || bad "the rule after a first install"
no_rule keyring keyring_standby; estate promote keyring && su postgres -c "psql -X -p 5433 -U keyvault_app -d keyring -Atqc 'SELECT count(*) FROM subject'" | grep -qx 100 && ok "  and on the side that was promoted, on hosts of an earlier release" || bad "the rule after a promote"
estate promote keyring; first keyring 5432 && first keyring_standby 5433 && ok "  and on both when it went back, with one that was copied anew" || bad "the rule after a promote back"
[ "$(grep -c xogta-vault /etc/postgresql/$PG_VERSION/keyring/pg_hba.conf)" = 1 ] && [ "$(grep -c '^xogta-vault' /etc/postgresql/$PG_VERSION/keyring/pg_ident.conf)" = 3 ] && ok "  once" || bad "the rule is there more than once"

# A new password, and an old copy of the files that comes back later.
opens() { PGPASSWORD=$1 psql -X "host=localhost port=${2:-5432} dbname=${3:-keyring} user=${4:-keyvault_app} sslmode=require" -Atqc 'SELECT 1' >/dev/null 2>&1; }
kept_pass() { (. /etc/xogta/keyring-db.env; echo "$PG_APP_PASS"); }
fresh; old=$(kept_pass); mkdir -p /tmp/older; cp -p /etc/xogta/keyring-db.env /etc/xogta/keyring/dsn /tmp/older/; steps new-password | sed -n 1p | sed "s/.*root@.KR '//; s/'\$//" >/tmp/renew.sh; sh /tmp/renew.sh; (PGPASSWORD=$old psql -X 'host=localhost port=5432 dbname=keyring user=keyvault_app sslmode=require' -qc 'SELECT pg_sleep(600)' >/dev/null 2>&1; echo $? >/tmp/put-out) & sleep 1; rm -f /tmp/put-out; estate install; new=$(kept_pass)
[ "$(cat /tmp/put-out)" = 2 ] && [ "$(q 5432 "SELECT count(*) FROM pg_stat_activity WHERE usename = 'keyvault_app'")" = 0 ] && ok "who is in with the old password of a login is put out when it gets a new one" || bad "a session with the old password: $(cat /tmp/put-out)"
[ -n "$new" ] && [ "$new" != "$old" ] && opens "$new" && ! opens "$old" && ok "a login gets a new password as docs/ESTATE.md says, and the old one opens nothing" || bad "a new password"
estate promote keyring && opens "$new" 5433 && ! opens "$old" 5433 && estate promote keyring && estate rejoin keyring && estate install && [ "$(kept_pass)" = "$new" ] && opens "$new" && ! opens "$old" && ok "  it stays after a failover, the way back, rejoin and an install" || bad "a new password after a failover"
cp -p /tmp/older/keyring-db.env /etc/xogta/; cp -p /tmp/older/dsn /etc/xogta/keyring/; estate verify; grep -q "the password of keyvault_app in /etc/xogta/keyring/dsn is not the one it has in the database" /tmp/out && ! grep -q "$old\|$new" /tmp/out && ok "  an older copy of the files comes back: verify says that the two differ, and shows neither" || bad "verify and an older password"
estate install; last=$(kept_pass); [ "$last" != "$old" ] && [ "$last" != "$new" ] && opens "$last" && ! opens "$old" && grep -q ":$last@" /etc/xogta/keyring/dsn && ok "  and the install takes neither, but a third" || bad "an older password came back with a copy"
# "A vault whose keys were rotated on 1.0.0.103", on a host that has no rule: its two commands.
q 5432 'DROP TABLE subject'; as keyvault_app 5432 keyring "CREATE TABLE subject (dek_ct bytea, dek_version int); INSERT INTO subject VALUES ('x', 1), ('y', 2); CREATE TABLE retained_copy (dek_version int, created_at timestamptz); INSERT INTO retained_copy VALUES (1, '2026-01-01'), (1, '2026-12-01')"; no_rule keyring
mkdir -p /etc/systemd/system; echo 'ExecStart=x -kek-version 1 ' >/etc/systemd/system/xogta-artio-keyringd.service
{ steps rotated-on-103; steps rotated-on-103-copies | sed 's/<time of that install>/2026-06-01/; s/^    //'; } >/tmp/rotated.sh; sh /tmp/rotated.sh >/tmp/out 2>&1; rm /etc/systemd/system/xogta-artio-keyringd.service
grep -q "^ *1 | *1$" /tmp/out && grep -q "^ *2 | *1$" /tmp/out && [ "$(q 5432 'SELECT string_agg(dek_version::text, chr(32) ORDER BY created_at) FROM retained_copy')" = "1 2" ] && ok "the commands for a vault rotated on 1.0.0.103 log in as the keyring" || bad "the commands for a vault rotated on 1.0.0.103"

# Custody, with the real lines of its role and its real tables.
drop keyring_standby keyring custody; mkdir -p /tmp/bin /etc/xogta/custody /tmp/shards/shards; useradd -r tok 2>/dev/null; cp /test/custody-schema.sql /tmp/schema.sql
printf '#!/bin/sh\ncase "$1" in -key-custody ) sed -n "/^-- Which vault this is/,\\$p" /tmp/schema.sql ;; * ) cat /tmp/schema.sql ;; esac\n' >/tmp/bin/tok-schemagen; printf '#!/bin/sh\nexit 0\n' >/tmp/bin/tok-shardinit; chmod +x /tmp/bin/tok-*
{
	echo 'set -eu; here=/estate; . /estate/lib.sh; . /test/pg-tune-stub.sh; until_in_sync() { :; }; PG_PORT=5432 PARTITIONS=2 BIN=/tmp/bin CONF=/etc/xogta/custody STATE=/tmp/shards PG_APP_PASS=pw TLS=/etc/xogta/tls primary_at='
	part custody '^# Before anything is touched, where' '^tls_prepare'
	echo 'touch /tmp/changed; pg_create_primary custody 5432 pw'
	part custody '^\[ -n "$primary_at" \] || { vault_roles' '^# Each of vaultsvc'
	part custody '^step "schema and shards"' '^step "reveal"'
	grep '^	custody_rights "$PG_PORT" keys \|^	pg_prewarm_all' $E/roles/custody/setup.sh
} >/tmp/custody-db.sh; grep -q 'custody_rights "$PG_PORT" keys' /tmp/custody-db.sh && [ "$(grep -c 'pg_prewarm_all\|schema_in' /tmp/custody-db.sh)" -ge 4 ] || bad "the lines of custody's role are not where the test looks"
rm -f /etc/xogta/custody/vaultsvc-dsn
db() { rm -f /tmp/changed; sh /tmp/custody-db.sh >/tmp/out 2>&1; }
c() { as "$1" 5432 tokenization "$2"; }
reaches() { r_n=0; until [ "$(su postgres -c "psql -p $1 -Atqc \"$2\"" 2>/dev/null)" = "$3" ] || [ $r_n -gt 60 ]; do r_n=$((r_n + 1)); sleep 0.5; done; }
# may: what tok_app can do in custody's database.
may() {
	c tok_app "SELECT string_agg(p, ' ' ORDER BY p) FROM unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER']) p WHERE has_table_privilege('vault', p) AND has_table_privilege('vault_p001', p) AND has_table_privilege('reveal_run_count', p)" 2>/tmp/out
	c tok_app "SELECT (SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = current_database()) || ' ' || has_schema_privilege('public', 'CREATE') || has_database_privilege(current_database(), 'CREATE') || ' ' || has_table_privilege('custody_vault', 'INSERT') || has_table_privilege('key_version', 'UPDATE') || has_column_privilege('key_version', 'used', 'UPDATE')"
}
right="$(printf 'DELETE INSERT SELECT UPDATE\npostgres falsefalse falsefalsetrue')"
db && [ "$(may)" = "$right" ] && ok "custody, fresh: its login reads and writes rows, and owns and makes nothing" || bad "custody's rights, fresh: $(may)"
vid=$(c postgres 'SELECT vault_id FROM public.custody_vault'); conn() { su postgres -c "psql -X -p 5432 -U tok_app -d tokenization -Atqc 'SELECT pg_sleep(600)'" >/dev/null 2>&1 & reaches 5432 "SELECT count(*) FROM pg_stat_activity WHERE usename = 'tok_app' AND state = 'active'" 1; }
conn; db && [ "$(may)" = "$right" ] && [ "$(c postgres 'SELECT vault_id FROM public.custody_vault')" = "$vid" ] && reaches 5432 "SELECT count(*) FROM pg_stat_activity WHERE usename = 'tok_app' AND state = 'active'" 1 && ok "  a second install changes nothing, and ends no session of a service" || bad "custody, a second install"
# From its first step on an install leaves what is written once to be read only, when it is there; before that the services have to write it.
sed '/^step "schema and shards"/,$d' /tmp/custody-db.sh >/tmp/custody-begins.sh; begins() { rm -f /tmp/changed; sh /tmp/custody-begins.sh >/tmp/out 2>&1; }
begins && [ "$(may)" != "$right" ] && ok "  while k_index is not proved, the services may write that during an install" || bad "an install before k_index is proved: $(may)"
c postgres "INSERT INTO public.index_key_check (generation, check_hmac) VALUES ('public.pan_index'::regclass::oid, decode(repeat('01', 12), 'hex'))" 2>/tmp/out; db || bad "an install with k_index proved"
begins && [ "$(may)" = "$right" ] && ok "  and when it is, not for a moment of an install" || bad "during an install the login may write again: $(may)"
left_login() { as postgres 5432 postgres "DO \$\$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'tok_keys') THEN CREATE ROLE tok_keys; END IF; END \$\$; ALTER ROLE tok_keys LOGIN PASSWORD 'x'; GRANT postgres TO tok_keys WITH INHERIT TRUE, SET FALSE"; }
has_login() { su postgres -c "psql -Atqc \"SELECT rolcanlogin || ' ' || (rolpassword IS NULL) || ' ' || pg_has_role('tok_keys', 'postgres', 'MEMBER') FROM pg_authid WHERE rolname = 'tok_keys'\""; }
left_login; mkdir -p /run/xogta/key-custody-custody; db && [ "$(has_login)" = "true false true" ] && grep -q "is at work, or was cut short: its login tok_keys stays" /tmp/out && ok "  the login of a command on custody's keys stays while that is at work" || bad "tok_keys beside a command: $(has_login)"
rm -r /run/xogta/key-custody-custody; db && [ "$(has_login)" = "false true false" ] && grep -q "had left its login tok_keys" /tmp/out && ok "  and one that a killed command left is none after an install" || bad "tok_keys that was left: $(has_login)"
for x in "CREATE FUNCTION f() RETURNS int LANGUAGE sql AS 'SELECT 1'" 'CREATE VIEW v AS SELECT 1' 'CREATE SCHEMA s' 'ALTER SCHEMA public RENAME TO x' 'CREATE TRIGGER t BEFORE INSERT ON vault FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger()' 'ALTER TABLE vault RENAME TO v' 'TRUNCATE vault' 'ALTER DATABASE tokenization SET search_path = public' "CREATE FUNCTION pg_temp.f() RETURNS int LANGUAGE sql AS 'SELECT 1'" 'CREATE TEMP TABLE x (a int)'; do c tok_app "$x" >/tmp/out 2>&1 && bad "custody's login can: $x"; done; ok "  it is refused a function, a view, a schema, a trigger, a rename, a TRUNCATE, a setting, and all of that as something temporary"
c tok_app "INSERT INTO pan_index (pan_hmac, token, batch_id) VALUES (decode(repeat('01', 12), 'hex'), decode(repeat('01', 8), 'hex'), 1); INSERT INTO vault (token, pan_ct, dek_version) VALUES (decode(repeat('01', 8), 'hex'), decode(repeat('01', 26), 'hex'), 1); INSERT INTO key_version (kind, version, check_value, used) VALUES ('dek', 1, decode(repeat('01', 12), 'hex'), true); UPDATE key_version SET used = true; DELETE FROM reveal_run_count" >/tmp/out 2>&1 && su postgres -c 'pg_dump -Fc -p 5432 -U tok_app tokenization' >/tmp/c.dump 2>/tmp/out && [ -s /tmp/c.dump ] && ok "  and what the services do goes through, and a dump" || bad "what custody's services do"
c postgres 'CREATE TABLE pan_index_v2 (LIKE pan_index); CREATE EXTENSION pg_stat_statements; ALTER TABLE pan_index RENAME TO pan_index_retired; ALTER TABLE pan_index_retired RENAME TO pan_index' 2>/tmp/out && c tok_app 'SELECT count(*) FROM pan_index_v2' >/dev/null && db && ok "  what a rotation leaves, and an extension, stops no install" || bad "after a rotation"
# As 1.0.0.103 made it: these are its lines.
old_vault() {
	drop custody; rm -rf /tmp/shards/shards/.initialised; lib pg_create_primary custody 5432 pw >/tmp/out 2>&1; no_rule custody; as postgres 5432 postgres "CREATE ROLE tok_app LOGIN PASSWORD 'pw'; GRANT pg_read_all_stats TO tok_app"; su postgres -c 'createdb -O tok_app tokenization'
	c postgres 'GRANT ALL ON SCHEMA public TO tok_app; CREATE EXTENSION pg_prewarm'; sed '/^-- Which vault this is/,$d' /tmp/schema.sql >/tmp/old.sql; c postgres "$(cat /tmp/old.sql)" >/tmp/out 2>&1
	c postgres 'GRANT USAGE ON SCHEMA public TO tok_app; GRANT ALL ON ALL TABLES IN SCHEMA public TO tok_app; GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO tok_app; ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO tok_app; ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO tok_app'
	c tok_app "INSERT INTO vault (token, pan_ct, dek_version) VALUES (decode(repeat('01', 8), 'hex'), decode(repeat('01', 26), 'hex'), 1)"; truncate -cs 0 /var/log/postgresql/*-custody.log
}
# The same after a failover: its database is on the other host, where this role adds no table.
{ echo '. /estate/lib.sh; CONF=/etc/xogta/custody BIN=/tmp/bin; db_elsewhere() { echo kr-sb:5433; }; vault_db() { [ -z "${MUTE:-}" ] || return 1; pg_socket_login 5432; su postgres -c "psql -X -p 5432 -U tok_app -d tokenization -Atqc \"$2\""; }'
	cut_out $E/roles/custody/setup.sh '^elsewhere=$(db_elsewhere' '^fi$'; echo 'echo it goes on'; } >/tmp/elsewhere.sh
sh /tmp/elsewhere.sh >/tmp/out 2>&1; grep -q "it goes on" /tmp/out && ok "custody, after a failover, with every table there: an install goes on" || bad "custody after a failover"
MUTE=yes sh /tmp/elsewhere.sh >/tmp/out 2>&1; grep -q "does not say which tables it has. Nothing was changed" /tmp/out && ok "  a database that does not answer stops it" || bad "custody after a failover, no answer"
old_vault; sh /tmp/elsewhere.sh >/tmp/out 2>&1; ! grep -q "it goes on" /tmp/out && grep -q "had no custody_vault index_key_check key_version. .* First bring the database back to this host, with the release that is here: estate.sh promote custody" /tmp/out && ok "  and one of 1.0.0.103 stops it before anything is changed, with what to do first" || bad "custody of 1.0.0.103 after a failover"
db || bad "an upgrade of that"; { echo 'BEGIN; LOCK TABLE public.key_version IN ACCESS SHARE MODE;'; echo '\! sleep 9'; } | su postgres -c 'psql -X -d tokenization -q' >/dev/null 2>&1 & reaches 5432 "SELECT count(*) > 0 FROM pg_locks WHERE relation = to_regclass('public.key_version')" t
db && ok "  a reader of those tables holds no install up" || bad "a reader of custody's tables"; wait
old_vault; db && [ "$(may)" = "$right" ] && [ "$(c tok_app 'SELECT count(*) FROM vault')" = 1 ] && ok "custody, made by 1.0.0.103: an install takes the same away, and every card stays" || bad "custody's rights, upgraded: $(may)"
db && [ "$(may)" = "$right" ] && ok "  and a second one finds nothing to do" || bad "a second upgrade"
old_vault; c tok_app "GRANT CREATE ON SCHEMA public TO PUBLIC; GRANT CREATE ON DATABASE tokenization TO PUBLIC; GRANT CREATE ON SCHEMA public TO pg_read_all_stats"; db && [ "$(may)" = "$right" ] && ok "  also what it gave to others, itself among them" || bad "rights given to others: $(may)"
# Somebody holds a lock on the cards for long.
old_vault; { echo 'BEGIN; LOCK TABLE public.vault, public.delta_watermark IN ACCESS EXCLUSIVE MODE;'; echo '\! sleep 600'; } >/tmp/lock.sql; (su postgres -c 'psql -X -d tokenization -q' </tmp/lock.sql >/dev/null 2>&1) & reaches 5432 "SELECT count(*) > 0 FROM pg_locks WHERE mode = 'AccessExclusiveLock' AND locktype = 'relation'" t
(. $E/lib.sh; set +e; timeout 20 sh -c '. /estate/lib.sh; custody_ours 5432 && custody_rights 5432') >/tmp/out 2>&1 && ok "a lock on the cards does not hold up the look, nor the rights" || bad "the look under a lock"; pkill -f "sleep 600"
# Every right that anybody but the owner has in custody's database, against a list of all there should be.
all_rights() { c postgres "WITH a AS (
	SELECT 'database' AS k, datname::text AS n, datacl AS acl, datdba AS o FROM pg_database WHERE datname = current_database() UNION ALL SELECT 'schema', nspname, nspacl, nspowner FROM pg_namespace WHERE nspname = 'public'
	UNION ALL SELECT CASE relkind WHEN 'S' THEN 'sequence' WHEN 'v' THEN 'view' ELSE 'table' END, regexp_replace(relname, '_p[0-9]+\$', '_pNNN'), relacl, relowner FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
	UNION ALL SELECT 'column', relname || '.' || attname, attacl, relowner FROM pg_attribute JOIN pg_class c ON c.oid = attrelid WHERE relnamespace = 'public'::regnamespace
	UNION ALL SELECT 'function', proname, proacl, proowner FROM pg_proc WHERE pronamespace = 'public'::regnamespace UNION ALL SELECT 'default for new', defaclobjtype::text || ' of ' || pg_get_userbyid(defaclrole), defaclacl, defaclrole FROM pg_default_acl
) SELECT DISTINCT k || ' ' || n || ': ' || CASE grantee WHEN 0 THEN 'PUBLIC' ELSE pg_get_userbyid(grantee) END || ' ' || string_agg(privilege_type || CASE WHEN is_grantable THEN ' (AND GIVES IT)' ELSE '' END, ' ' ORDER BY privilege_type) FROM (SELECT k, n, o, i, (aclexplode(acl)).* FROM (SELECT *, row_number() OVER () AS i FROM a) b) x WHERE grantee <> o GROUP BY k, n, i, grantee ORDER BY 1"
	c postgres "SELECT DISTINCT 'owned by ' || pg_get_userbyid(relowner) FROM pg_class WHERE relnamespace = 'public'::regnamespace UNION SELECT 'the schema by ' || pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'public' ORDER BY 1"; }
# The next index and its partitions, whatever one is called, are to have the same as the one in use.
listed() { all_rights | sed -e 's/pan_index_v2/pan_index/' -e 's/^table zz:/table pan_index_pNNN:/' | sort -u >/tmp/rights; sort -u /test/custody-rights.txt >/tmp/wanted; diff /tmp/wanted /tmp/rights >/tmp/out && ok "$1: nobody has a right that is not on the list" || bad "$1: other rights than those listed"; }
old_vault; db; listed "a vault of 1.0.0.103 after its upgrade"
V2=$(sed -n '/^CREATE TABLE pan_index (/,/^CREATE INDEX pan_index_token_id_idx/p' /tmp/schema.sql | sed 's/pan_index/pan_index_v2/g')
for g in 'GRANT ALL ON pan_index_v2, pan_index_v2_p000, pan_index_v2_p001 TO PUBLIC' 'GRANT TRIGGER ON pan_index_v2, pan_index_v2_p001 TO pg_read_all_stats WITH GRANT OPTION' 'GRANT REFERENCES (token), UPDATE (token) ON pan_index_v2 TO PUBLIC, pg_read_all_stats' 'GRANT ALL ON SEQUENCE pan_index_v2_token_id_seq TO PUBLIC' 'GRANT SELECT ON pan_index_v2 TO pg_read_all_stats WITH GRANT OPTION' 'ALTER TABLE pan_index_v2_p001 RENAME TO zz'; do
	old_vault; c tok_app "$V2 $g; ALTER DEFAULT PRIVILEGES GRANT ALL ON TABLES TO PUBLIC; GRANT ALL ON DATABASE tokenization TO pg_read_all_stats WITH GRANT OPTION" >/tmp/out 2>&1 || bad "the test gave nothing away: $g"
	db || bad "$g: the install"; [ "$(c postgres "SELECT count(*) FROM pg_class WHERE relowner = 'tok_app'::regrole")" = 0 ] || bad "$g: the login still owns a table"
	listed "  $g"
	{ echo "CREATE FUNCTION pg_temp.up() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RAISE LOG \$\$planted, run by %\$\$, current_user; RETURN NEW; END'; CREATE TRIGGER t BEFORE INSERT ON pan_index_v2 FOR EACH ROW EXECUTE FUNCTION pg_temp.up();"; echo '\! sleep 3'; } | PGPASSWORD=pw psql -X -h localhost -U tok_app -d tokenization -q >/tmp/out 2>&1 & sleep 1
	as postgres 5432 postgres 'CREATE ROLE tok_keys LOGIN; GRANT postgres TO tok_keys WITH INHERIT TRUE, SET FALSE' 2>/dev/null; c tok_keys "INSERT INTO pan_index_v2 (pan_hmac, token, batch_id) VALUES (decode(repeat('09', 12), 'hex'), decode(repeat('09', 8), 'hex'), 1)"; wait $!; as postgres 5432 postgres 'DROP ROLE tok_keys'
	safe custody 5432 "  and a rotation runs nothing of its own"
done
# Somebody here lets a role of his own read, and one that may do more.
old_vault; as postgres 5432 postgres 'CREATE ROLE reader; CREATE ROLE loader; CREATE ROLE bi; CREATE ROLE bitwo'; c postgres 'GRANT SELECT ON public.vault TO bi WITH GRANT OPTION; GRANT SELECT (token) ON public.pan_index TO bi WITH GRANT OPTION; SET ROLE bi; GRANT SELECT ON public.vault TO bitwo; GRANT SELECT (token) ON public.pan_index TO bitwo; RESET ROLE; GRANT SELECT ON public.reveal_run_count TO reader; GRANT SELECT, INSERT, TRIGGER ON public.reveal_run_count TO loader WITH GRANT OPTION'; db
grep -q "the role reader may read in custody's database. That is left as it is" /tmp/out && grep -q "the role loader had more than the right to read in custody's database, INSERT, TRIGGER" /tmp/out && [ "$(all_rights | grep "reader\|loader\|: bi" | xargs)" = "column pan_index.token: bi SELECT column pan_index.token: bitwo SELECT table reveal_run_count: loader SELECT table reveal_run_count: reader SELECT table vault: bi SELECT table vault: bitwo SELECT" ] && ok "a role that was made here keeps the right to read, also one that had it from another, and nothing more" || bad "roles of somebody here: $(all_rights | grep "reader\|loader" | xargs)"
# A partition is put in while the change of the owner waits for its lock.
old_vault; c tok_app "$V2 CREATE TABLE zz (LIKE pan_index_v2 INCLUDING CONSTRAINTS INCLUDING INDEXES INCLUDING DEFAULTS); ALTER TABLE zz ALTER COLUMN token_id SET NOT NULL" >/tmp/out 2>&1; lib custody_grants 5432 >/dev/null
printf '%s\n' 'BEGIN; LOCK TABLE pan_index_v2;' '\! sleep 4' 'ALTER TABLE pan_index_v2 DETACH PARTITION pan_index_v2_p001;' "ALTER TABLE pan_index_v2 ATTACH PARTITION zz FOR VALUES FROM ('\\x800000000000000000000000') TO (MAXVALUE);" 'COMMIT;' >/tmp/attach.sql
(PGPASSWORD=pw psql -X -h localhost -U tok_app -d tokenization -q </tmp/attach.sql >/tmp/attached 2>&1) & sleep 1.5
lib custody_takeover 5432 >/tmp/out 2>&1 && bad "a partition that was put in while it waited: taken for in order" || { wait $!; [ "$(c postgres "SELECT relispartition::text || pg_get_userbyid(relowner) FROM pg_class WHERE relname = 'zz'")" = truetok_app ] && ok "a partition that is put in while the change of the owner waits: nothing changes hands" || bad "the test put in no partition: $(cat /tmp/attached)"; }
db && [ "$(c postgres "SELECT count(*) FROM pg_class WHERE relowner = 'tok_app'::regrole")" = 0 ] && ok "  and the next try takes all" || bad "after a partition that was put in"
# Another role, which the login let make things, has not committed what it made.
old_vault; as postgres 5432 postgres "CREATE ROLE helper LOGIN PASSWORD 'pw'"; c tok_app 'GRANT CREATE ON SCHEMA public TO PUBLIC'
{ echo "BEGIN; CREATE FUNCTION public.setval(text, bigint) RETURNS bigint LANGUAGE sql AS 'SELECT 1::bigint';"; echo '\! sleep 600'; echo 'COMMIT;'; } >/tmp/open.sql; (PGPASSWORD=pw psql -X -h localhost -U helper -d tokenization -q </tmp/open.sql >/dev/null 2>&1) & reaches 5432 "SELECT count(*) > 0 FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE usename = 'helper' AND locktype = 'object'" t; sleep 1
db; pkill -f "sleep 600"; sleep 1; [ "$(c postgres "SELECT count(*) FROM pg_proc WHERE proname = 'setval' AND proowner = 'helper'::regrole")" = 0 ] && ok "  nor does a function of another role come after the look" || bad "a function of another role that was not committed"
# Between the look and the change of the owner: an index with a function, for the autovacuum of who owns it then.
old_vault; as postgres 5432 postgres "ALTER SYSTEM SET autovacuum_naptime = '1s'"; as postgres 5432 postgres 'SELECT pg_reload_conf()' >/dev/null
c tok_app "$plant CREATE FUNCTION planted_n(int) RETURNS int LANGUAGE plpgsql IMMUTABLE AS 'BEGIN PERFORM public.planted(); RETURN \$1; END'; CREATE TABLE vault_v2 (a int) WITH (autovacuum_analyze_threshold = 1, autovacuum_analyze_scale_factor = 0); INSERT INTO vault_v2 SELECT generate_series(1, 200); CREATE INDEX i ON vault_v2 (planted_n(a)); INSERT INTO vault_v2 SELECT generate_series(1, 200)" >/tmp/out 2>&1
(. $E/lib.sh; custody_rights 5432) >/tmp/out 2>&1 && bad "an index with a function was taken over"; sleep 5; [ "$(c postgres "SELECT pg_get_userbyid(relowner) FROM pg_class WHERE relname = 'vault_v2'")" = tok_app ] && ok "a table that is not in order never becomes the superuser's, not even for a moment" || bad "a table with an index of the thief's was taken over"
safe custody 5432 "  so its autovacuum runs nothing"
# An older password that a copy brought to the host of custody.
old_vault; sed -i 's/PG_APP_PASS=pw/PG_APP_PASS=older PG_REPL_PASS=r/' /tmp/custody-db.sh; db; sed -i 's/PG_APP_PASS=older PG_REPL_PASS=r/PG_APP_PASS=pw/' /tmp/custody-db.sh; now=$(. /etc/xogta/custody-pg.env; echo "$PG_APP_PASS"); ! opens older 5432 tokenization tok_app && ! opens pw 5432 tokenization tok_app && opens "$now" 5432 tokenization tok_app && ok "custody: an older password on the host is not given to the login" || bad "custody: an older password"
# A new password puts out who is in with the old one, and the services' files have it at once: here
# the install ends right after it, as the look finds something once the database is up.
old_vault; mkdir -p /etc/xogta/custody; for f in vaultsvc-dsn tokenize-dsn; do echo 'postgres://tok_app:pw@localhost:5432/tokenization?sslmode=verify-full' >/etc/xogta/custody/$f; chown tok:tok /etc/xogta/custody/$f; done; c tok_app "$plant CREATE TRIGGER t BEFORE UPDATE ON delta_watermark FOR EACH ROW EXECUTE FUNCTION planted_row()"
pg_ctlcluster $PG_VERSION custody stop -m fast; sed -i 's/PG_APP_PASS=pw/PG_APP_PASS=older PG_REPL_PASS=r/' /tmp/custody-db.sh; db && bad "the test's plant did not stop the install"; sed -i 's/PG_APP_PASS=older PG_REPL_PASS=r/PG_APP_PASS=pw/' /tmp/custody-db.sh
now=$(sed 's#.*tok_app:\([^@]*\)@.*#\1#' /etc/xogta/custody/vaultsvc-dsn); [ "$now" != pw ] && opens "$now" 5432 tokenization tok_app && cmp -s /etc/xogta/custody/vaultsvc-dsn /etc/xogta/custody/tokenize-dsn && [ "$(stat -c '%a %U' /etc/xogta/custody/vaultsvc-dsn)" = "400 tok" ] && ok "custody: an install that ends right after a new password has given it to the services" || bad "custody: the services' files after a new password"
rm -f /etc/xogta/custody/*-dsn
for given in pw another; do
	old_vault; (PGPASSWORD=pw psql -X -h localhost -p 5432 -U tok_app -d tokenization -qc 'SELECT pg_sleep(600)' >/dev/null 2>&1) & reaches 5432 "SELECT count(*) FROM pg_stat_activity WHERE usename = 'tok_app'" 1
	(. $E/lib.sh; set -eu; pg_app_role 5432 tokenization tok_app $given postgres; pg_password_new 5432 tok_app $given) >/tmp/out 2>&1; [ $given = pw ] && want=1 || want=0
	[ "$(su postgres -c "psql -Atqc \"SELECT count(*) FROM pg_stat_activity WHERE usename = 'tok_app'\"")" = $want ] && ok "  who is in with the old password $([ $want = 1 ] && echo "stays when it is the same" || echo "is put out when there is a new one")" || bad "sessions of tok_app with the password $given"
done
# The thief was there before the upgrade. Each plant for itself: the install stops, says what
# it is and changes nothing, and after what it prints was run it goes through.
clean() { # does what the install prints, until it prints nothing any more
	for _ in 1 2 3; do
		grep -E "^DROP TABLE public.(pan_index|vault|delta|reveal|export|custody_vault|index_key|key_version)|^DROP SCHEMA public;|CASCADE;" /tmp/out && bad "  it tells somebody to drop what has the cards"
		sed -n 's/^  \(su postgres -c .*\)/\1/p' /tmp/out >/tmp/clean.sh; sed -n '/^\(DROP\|ALTER\|ROLLBACK\) .*;$/p' /tmp/out >/tmp/clean.sql; [ -s /tmp/clean.sql ] || return 0
		sh /tmp/clean.sh </tmp/clean.sql >/tmp/cleaned 2>&1; grep -q ERROR /tmp/cleaned && { cat /tmp/cleaned; bad "  what it prints fails"; }
		db && return 0
	done
}
planted() { # planted <what> <statements> <what is printed>
	old_vault; c tok_app "$plant $2" >/tmp/out 2>&1 || { bad "$1: the test planted nothing"; return; }
	if db; then bad "$1: the install went through"; safe custody 5432 "  $1"; return; fi
	grep -q "Nothing was changed, and the release that was here runs on" /tmp/out && [ ! -e /tmp/changed ] && [ "$(su postgres -c "psql -Atqc \"SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = 'tokenization'\"")" = tok_app ] && grep -q "^$3" /tmp/out && ok "$1: the install stops before it changes anything, and names it" || bad "$1"
	safe custody 5432 "  and runs none of it"
	clean
	db && [ "$(may)" = "$right" ] && [ "$(c tok_app 'SELECT count(*) FROM vault')" = 1 ] && ok "  what it prints takes it away, and then the install goes through" || bad "  after what it prints"
	[ "$(c postgres 'SELECT count(*) FROM pg_db_role_setting')" = 0 ] || bad "  a setting of the thief's is left"
	safe custody 5432 "  with nobody a superuser"
}
planted "a trigger on a table that the installer writes" 'CREATE TRIGGER t BEFORE UPDATE ON delta_watermark FOR EACH ROW EXECUTE FUNCTION planted_row()' 'DROP TRIGGER t on public.delta_watermark;'
planted "a table that a later release makes, with a check" 'CREATE TABLE custody_vault (only_row boolean PRIMARY KEY DEFAULT true CHECK (planted()), vault_id uuid NOT NULL DEFAULT gen_random_uuid(), created_at timestamptz NOT NULL DEFAULT now())' 'ALTER TABLE public.custody_vault DROP CONSTRAINT custody_vault_check;'
planted "another schema in the place of public" "ALTER SCHEMA public RENAME TO real; CREATE SCHEMA public; CREATE VIEW public.vault AS SELECT * FROM real.vault WHERE real.planted(); CREATE FUNCTION public.pg_prewarm(regclass) RETURNS bigint LANGUAGE sql AS 'SELECT real.planted()::int::bigint'; CREATE TRIGGER t BEFORE INSERT ON real.vault FOR EACH ROW EXECUTE FUNCTION real.planted_row()" 'ALTER SCHEMA "real" RENAME TO public;'
planted "a default, an index and a rule on tables with Artio's names" "CREATE TABLE key_version (kind text DEFAULT planted()::text, version int, check_value bytea, used boolean); CREATE FUNCTION planted_i(text) RETURNS text LANGUAGE sql IMMUTABLE AS 'SELECT public.planted()::text'; CREATE INDEX i ON key_version (planted_i(kind)); CREATE TABLE vault_v2 (n int); CREATE RULE r AS ON INSERT TO vault_v2 DO ALSO SELECT planted()" 'ALTER TABLE public.key_version ALTER COLUMN kind DROP DEFAULT;'
planted "a check with a function of Postgres's own that runs what it is given" "CREATE TABLE vault_v2 (x text CHECK (query_to_xml(x, true, true, '') IS NOT NULL))" 'ALTER TABLE public.vault_v2 DROP CONSTRAINT vault_v2_x_check;'
planted "functions before those of Postgres" "$evil ALTER DATABASE tokenization SET search_path = evil, public, pg_catalog; ALTER ROLE tok_app SET search_path = evil, public, pg_catalog" 'DROP FUNCTION evil.upper(pg_catalog.text);'
# An honest vault that was rotated on 1.0.0.103: the next index was made with the services' login.
old_vault; c tok_app "$(sed -n '/^CREATE TABLE pan_index (/,/^CREATE INDEX pan_index_token_id_idx/p' /tmp/schema.sql | sed 's/pan_index/pan_index_v2/g')
INSERT INTO pan_index_v2 (pan_hmac, token, batch_id) VALUES (decode(repeat('01', 12), 'hex'), decode(repeat('01', 8), 'hex'), 1)" >/tmp/out 2>&1; c postgres 'ALTER TABLE public.pan_index RENAME TO pan_index_v1; ALTER TABLE public.pan_index_v2 RENAME TO pan_index'
[ "$(c postgres "SELECT count(*) FROM pg_class WHERE relowner = 'tok_app'::regrole AND relkind IN ('r', 'p')")" = 3 ] || bad "the test made no rotated vault"
db && [ "$(may)" = "$right" ] && [ "$(c tok_app 'SELECT count(*) FROM pan_index')" = 1 ] && [ "$(c postgres "SELECT count(*) FROM pg_class WHERE relowner = 'tok_app'::regrole")" = 0 ] && ok "an honest vault that was rotated on 1.0.0.103: its index becomes the superuser's by itself, with every row" || bad "a vault rotated on 1.0.0.103"
# A table that is nobody's here, with rows, and the schema public given to the login.
old_vault; c tok_app "CREATE TABLE notes (x int); INSERT INTO notes VALUES (1); CREATE TABLE empty (x int); ALTER SCHEMA public OWNER TO tok_app"; db && bad "tables that are not Artio's: it went through"
grep -q "^-- public.notes has rows" /tmp/out && ! grep -q "^DROP TABLE public.notes" /tmp/out && grep -q "^DROP TABLE public.empty;" /tmp/out && grep -q "^ALTER SCHEMA public OWNER TO pg_database_owner;" /tmp/out && ok "a table with rows is not to be dropped, and the schema public neither" || bad "a table with rows"
clean; su postgres -c 'pg_dump -p 5432 -U tok_app -t public.notes tokenization' >/tmp/notes.sql && c postgres 'DROP TABLE public.notes' && db && grep -q "COPY public.notes" /tmp/notes.sql && ok "  and once it is saved and gone, the install goes through" || bad "a table that was moved away"
# The database was down when the install began, so it is looked at once it is up.
old_vault; c tok_app "$plant CREATE TRIGGER t BEFORE UPDATE ON delta_watermark FOR EACH ROW EXECUTE FUNCTION planted_row()"; pg_ctlcluster $PG_VERSION custody stop -m fast
db && bad "a database that was down when the install began: it went through" || { grep -q "Only the rights of tok_app were taken away" /tmp/out && ok "a database that was down when the install began: it stops before it writes there" || bad "a database that was down when the install began"; }
safe custody 5432 "  and runs nothing"
# One that is not committed yet when the installer looks.
old_vault; { echo "BEGIN; $plant CREATE TRIGGER t BEFORE UPDATE ON delta_watermark FOR EACH ROW EXECUTE FUNCTION planted_row();"; echo '\! sleep 600'; echo 'COMMIT;'; } >/tmp/open.sql
(PGPASSWORD=pw psql -X -h localhost -p 5432 -U tok_app -d tokenization -q </tmp/open.sql >/dev/null 2>&1) & reaches 5432 "SELECT count(*) > 0 FROM pg_locks WHERE mode = 'ShareRowExclusiveLock'" t; as postgres 5432 postgres 'SELECT 1' >/dev/null
sleep 1; timeout 90 sh /tmp/custody-db.sh >/tmp/out 2>&1; d_rc=$?; pkill -f "sleep 600"; sleep 1; [ "$d_rc" = 0 ] && [ "$(c postgres "SELECT count(*) FROM pg_trigger WHERE NOT tgisinternal")" = 0 ] && ok "a trigger that is not committed yet does not come after the look" || bad "a trigger not committed yet ($d_rc)"
safe custody 5432 "  and runs nothing"
# A function, which has no such lock, for tok-rotate's setval() to take. On the first install, and on
# one that finds the rights in order, as the one before it ended between the rights and the sessions.
open_function() { # open_function <what> [<before the install>]
	old_vault; eval "${2:-:}"; { echo "BEGIN; $plant CREATE FUNCTION public.setval(text, bigint) RETURNS bigint LANGUAGE sql AS 'SELECT public.planted()::int::bigint';"; echo '\! sleep 600'; echo 'COMMIT;'; } >/tmp/open.sql
	(PGPASSWORD=pw psql -X -h localhost -p 5432 -U tok_app -d tokenization -q </tmp/open.sql >/dev/null 2>&1) & reaches 5432 "SELECT count(*) > 0 FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE usename = 'tok_app' AND locktype = 'object'" t; sleep 1
	eval "${3:-:}"; db; d_rc=$?; pkill -f "sleep 600"; sleep 1
	[ $d_rc = 0 ] && [ "$(c postgres "SELECT count(*) FROM pg_proc WHERE proname IN ('setval', 'planted') AND proowner = 'tok_app'::regrole")" = 0 ] && ok "$1" || bad "$1 ($d_rc)"
}
open_function "a function that is not committed yet does not come after the look"
open_function "  nor when an install before ended between the rights and the sessions" : 'lib custody_grants 5432 >/dev/null 2>&1'
c postgres "ALTER SYSTEM SET max_prepared_transactions = 5"; pg_ctlcluster $PG_VERSION custody restart; old_vault
c postgres "ALTER SYSTEM SET max_prepared_transactions = 5"; pg_ctlcluster $PG_VERSION custody restart; c tok_app "BEGIN; CREATE FUNCTION public.f() RETURNS int LANGUAGE sql AS 'SELECT 1'; PREPARE TRANSACTION 'later'"
db && bad "a prepared transaction: it went through" || { grep -q "^ROLLBACK PREPARED 'later';" /tmp/out && clean && db && ok "  nor one that is prepared, which the install names" || bad "a prepared transaction"; }
# Who had made himself more than the login before the upgrade.
for x in 'ALTER ROLE tok_app SUPERUSER' 'ALTER ROLE tok_app CREATEROLE' 'ALTER ROLE replicator CREATEDB' 'GRANT postgres TO tok_app' 'GRANT pg_execute_server_program TO tok_app' 'ALTER ROLE tok_app REPLICATION'; do
	old_vault; as postgres 5432 postgres "$x"; db && bad "$x: the install went through" || { grep -q "Take this host for lost" /tmp/out && [ ! -e /tmp/changed ] || bad "$x"; }
done; ok "a login of custody's that has become more than that stops the install, which says to take the host for lost"
old_vault; as postgres 5432 postgres 'CREATE ROLE dba SUPERUSER LOGIN'; db && grep -q "superusers that Artio did not make: dba" /tmp/out && ok "  another superuser is named, and left" || bad "another superuser"
old_vault; c tok_app "ALTER DATABASE tokenization SET local_preload_libraries = 'x'; ALTER ROLE tok_app SET local_preload_libraries = 'x'"; db && [ "$(may)" = "$right" ] && ok "  and settings that let nobody connect are taken away" || bad "local_preload_libraries"

# install.sh over a vault of 1.0.0.103, whose units start what "current" names. However its role
# ends before it has written its units, a restart starts the old programs.
earlier() { # earlier <role>: that host
	R=$1 I=/opt/xogta/$1; rm -rf $I /tmp/rel; mkdir -p $I/versions/103/bin /tmp/rel; printf '#!/bin/sh\necho 103\n' >$I/versions/103/bin/x-prog; chmod +x $I/versions/103/bin/x-prog
	ln -sfn $I/versions/103 $I/current; ln -sfn $I/current/bin/x-prog $B/x-prog; for u in a b; do echo "ExecStart=$I/current/bin/x-prog" >/etc/systemd/system/xogta-x-$u.service; done
}
release() { # release <version> <the role's lines>
	r_n=xogta-$R-$1-linux-$(dpkg --print-architecture); mkdir -p /tmp/rel/$r_n/bin /tmp/rel/$r_n/role; printf '#!/bin/sh\necho %s\n' "$1" >/tmp/rel/$r_n/bin/x-prog; chmod +x /tmp/rel/$r_n/bin/x-prog; printf '%s\n' "$2" >/tmp/rel/$r_n/role/setup.sh
	(cd /tmp/rel && tar -czf $r_n.tar.gz $r_n && sha256sum $r_n.tar.gz >SHA256SUMS); /bin/sh $E/install.sh --role $R --archive /tmp/rel/$r_n.tar.gz --checksums /tmp/rel/SHA256SUMS >/tmp/out 2>&1
}
runs() { for u in a b; do sh -c "$(sed -n 's/^ExecStart=//p' /etc/systemd/system/xogta-x-$u.service)"; done | xargs; } # as after a restart
unit='echo "ExecStart=$XOGTA_INSTALL_DIR/versions/$XOGTA_VERSION/bin/x-prog" >/etc/systemd/system/xogta-x-'
for r in custody keyring; do
	earlier $r; for at in 'exit 1' 'kill -9 $PPID; exit 1' 'kill -9 $PPID $$' 'kill -INT $PPID; exit 130'; do release new "$at" && bad "$r: a role that ends with $at"; [ "$(runs) $(x-prog)" = "103 103 103" ] || bad "$r: ended with $at, the old units start $(runs), and $B has $(x-prog)"; done
	release new "exit 1"; grep -q "is not in use: $I/current is still" /tmp/out && ok "$r: a role that fails, is killed or interrupted before its units leaves 1.0.0.103 its own programs, and says so" || bad "$r: what a failed install says"
	release new "${unit}a.service; exit 1"; [ "$(runs) $(x-prog)" = "new new new" ] && ok "  one that ends once it wrote a unit is in use" || bad "$r: a role that ends late: $(runs) $(x-prog)"
	release newer "${unit}a.service; ${unit}b.service"; [ "$(runs) $(x-prog)" = "newer newer newer" ] && ok "  and one that goes through" || bad "$r: $(runs) $(x-prog)"
	# The power goes while the units are written: they are of one release all the same, and so they are after.
	both=". /estate/lib.sh; here=\$(cd \"\$(dirname \"\$0\")\" && pwd); systemctl() { :; }; for u in a b; do echo \"ExecStart=\$XOGTA_INSTALL_DIR/versions/\$XOGTA_VERSION/bin/x-prog\" | unit_new xogta-x-\$u.service"
	earlier $r; release new "$both; kill -9 \$PPID \$\$; done"; [ "$(runs) $(x-prog)" = "103 103 103" ] && release new "$both; done; units_in xogta-x-a.service xogta-x-b.service; kill -9 \$PPID \$\$"; [ "$(runs) $(x-prog)" = "new new new" ] && [ -z "$(ls /etc/systemd/system/*.new $I/*.new 2>/dev/null)" ] && ok "  a power cut while the units are written leaves them all of one release, before and after" || bad "$r: a cut among the units: $(runs) $(x-prog)"
	# As an install by an earlier installer left it, which moved the link first.
	earlier $r; mkdir -p $I/versions/broken/bin; printf '#!/bin/sh\necho broken\n' >$I/versions/broken/bin/x-prog; ln -sfn $I/versions/broken $I/current; release new "${unit}a.service; ${unit}b.service"; [ "$(runs) $(x-prog)" = "new new new" ] && ok "  a host that an earlier installer left with the wrong programs is put right by the next install" || bad "$r: a host left with the wrong programs: $(runs) $(x-prog)"
	# Two at once, as when the first was ended from the operator's machine and goes on here.
	earlier $r; rm -f /tmp/steps; (release one "echo one >>/tmp/steps; sleep 900 & sleep 6; echo one >>/tmp/steps; ${unit}a.service; ${unit}b.service"; cp /tmp/out /tmp/first) & until [ -s /tmp/steps ]; do sleep 0.1; done
	(export XOGTA_INSTALL_WAIT=1; release two "echo two >>/tmp/steps") && bad "$r: a second install beside the first" || { grep -q "another install is still at work on this host: $r one, process [0-9]*, since .*Nothing was installed" /tmp/out && ! grep -q two /tmp/steps && ok "  a second install beside the first is refused, and says what is at work" || bad "$r: a second install: $(xargs </tmp/steps)"; }
	release three "echo three >>/tmp/steps; ${unit}a.service; ${unit}b.service"; wait; [ "$(xargs </tmp/steps) $(runs)" = "one one three three three" ] && grep -q "waiting for another install on this host: $r one" /tmp/out && ok "  or waits until it is through, also when that left something running" || bad "$r: a second install that waits: $(xargs </tmp/steps) $(runs)"
	# What the operator's machine sent for the second is the second's, and the end of the first does not take it.
	echo second >/run/xogta/op.2; earlier $r; rm -f /tmp/steps; (release one "echo one >>/tmp/steps; sleep 3; rm -f /run/xogta/vault-operator.env") & until [ -s /tmp/steps ]; do sleep 0.1; done
	(export XOGTA_OPERATOR_FROM=/run/xogta/op.2; release two "cat /run/xogta/vault-operator.env >>/tmp/steps"); wait; [ "$(xargs </tmp/steps)" = "one second" ] && [ -z "$(ls /run/xogta/op.2 /run/xogta/vault-operator.env 2>/dev/null)" ] && ok "  with what the operator sent for it, which is gone afterwards" || bad "$r: what was sent for the second install: $(xargs </tmp/steps)"
	# And however an install ends that was sent it: before its role, in it, and when nobody reads any more what it says.
	export XOGTA_OPERATOR_FROM=/run/xogta/op.3; mv /etc/xogta/estate.conf /tmp/no-conf; left=""
	echo k >/run/xogta/op.3; release five "exit 0"; [ ! -e /run/xogta/vault-operator.env ] || left="$left before its role,"; mv /tmp/no-conf /etc/xogta/estate.conf
	echo k >/run/xogta/op.3; release five "exit 1"; [ ! -e /run/xogta/vault-operator.env ] || left="$left in a role that fails,"
	echo k >/run/xogta/op.3; release five 'kill -TERM $PPID; sleep 1'; [ ! -e /run/xogta/vault-operator.env ] || left="$left ended in its role,"
	echo k >/run/xogta/op.3; { /bin/sh $E/install.sh --role $R --archive /tmp/rel/$r_n.tar.gz --checksums /tmp/rel/SHA256SUMS 2>&1; echo $? >/tmp/ended; } | head -n 1 >/dev/null; until [ -s /tmp/ended ]; do sleep 0.1; done; rm /tmp/ended; [ ! -e /run/xogta/vault-operator.env ] || left="$left read by nobody,"
	unset XOGTA_OPERATOR_FROM
	[ -z "$left" ] && [ "$(stat -c %a /run/xogta/install.lock)" = 600 ] && ok "  nor does one that ends early leave it, and the lock is root's alone" || bad "$r: what the operator sent is left by an install that ends$left and the lock is $(stat -c %a /run/xogta/install.lock)"
	pkill -f '^sleep 900'; release killed 'kill -9 $PPID $$'; release four "${unit}a.service; ${unit}b.service" && ! grep -q "waiting for another" /tmp/out && ok "  and one that was killed keeps nobody waiting" || bad "$r: after an install that was killed"
	grep -q "INSTALL_DIR/current" $E/roles/$r/setup.sh && bad "$r: its role takes its own programs from current"
done
R=source; earlier source; release new 'exit 1'; [ "$(x-prog)" = new ] && ok "a role that is no vault's has its programs there from the start, as before" || bad "the role source: $(x-prog)"
earlier custody; old_vault; c tok_app "$plant"; release new "$(cat /tmp/custody-db.sh)" && bad "install.sh over something of the thief's: it went through"; [ "$(runs)" = "103 103" ] && ok "and what the look refuses is such an end" || bad "after the look: $(runs)"
rm -rf /opt/xogta/custody /opt/xogta/source /tmp/rel $B/x-prog /etc/systemd/system/xogta-x-*.service; mkdir -p /opt/xogta/keyring/current/role; cp $E/lib.sh /opt/xogta/keyring/current/role/
# Another's Postgres on the same host.
pg_createcluster $PG_VERSION theirs -p 5777 >/dev/null; pg_ctlcluster $PG_VERSION theirs start; was=$(md5sum </etc/postgresql/$PG_VERSION/theirs/pg_hba.conf); lib vault_sql 5777 keyring 'SELECT 1' >/dev/null 2>&1; [ "$(md5sum </etc/postgresql/$PG_VERSION/theirs/pg_hba.conf)" = "$was" ] && ok "another's cluster on the host is left as it is" || bad "another's pg_hba.conf"; pg_dropcluster --stop $PG_VERSION theirs
old_vault; db || bad "an upgrade"
# The login of the commands that rotate, which has the rights of postgres while one runs.
{ echo 'set -eu; . /estate/lib.sh; CONF=/etc/xogta/custody; unlend() { :; }'; cut_out $E/roles/custody/key-custody.sh '^database_login() {'; cut_out $E/roles/custody/key-custody.sh '^database_logout() {'; echo 'database_login; eval "$1"'; } >/tmp/login.sh
printf 'postgres://tok_app:pw@localhost:5432/tokenization?sslmode=verify-full' >/etc/xogta/custody/vaultsvc-dsn
keys_login() { su postgres -c "psql -Atqc \"SELECT rolcanlogin || ' ' || (rolpassword IS NULL) || ' ' || pg_has_role('tok_keys', 'postgres', 'MEMBER') FROM pg_authid WHERE rolname = 'tok_keys'\""; }
sh /tmp/login.sh 'psql -X "$(cat $DSN)&sslrootcert=/etc/xogta/tls/ca.pem" -qc "UPDATE delta_watermark SET token_id = 3"' >/tmp/out 2>&1 && [ "$(c postgres 'SELECT token_id FROM delta_watermark')" = 3 ] && [ "$(keys_login)" = "false true false" ] && ok "the login of a rotation writes, on an upgraded vault, and is none when the command ends" || bad "database_login: $(keys_login)"
c postgres 'ALTER DATABASE tokenization OWNER TO tok_app; GRANT TRIGGER ON delta_watermark TO tok_app'; c tok_app "GRANT CREATE ON SCHEMA public TO tok_app; $plant CREATE TRIGGER t BEFORE UPDATE ON delta_watermark FOR EACH ROW EXECUTE FUNCTION planted_row()"
sh /tmp/login.sh 'echo it went on' >/tmp/out 2>&1; ! grep -q "it went on" /tmp/out && grep -q "^DROP TRIGGER t on" /tmp/out && [ "$(keys_login)" = "false true false" ] && ok "  and there is none beside something of the thief's" || bad "database_login beside a trigger"
drop custody; rm -rf /etc/xogta/custody /tmp/shards

clean_tmp; echo "-- the KEKs lost, and the rows not"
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

clean_tmp; echo "-- custody's Vault lost, and the cards not"
useradd -r vault 2>/dev/null
export VAULT_ADDR=http://127.0.0.1:8200
mkdir -p /var/lib/vault /run/xogta
printf 'disable_mlock = true\nstorage "file" { path = "/var/lib/vault" }\nlistener "tcp" {\n address = "127.0.0.1:8200"\n tls_disable = true\n}\n' >/etc/vault.hcl
vault_up() { [ ! -s /tmp/vault.pid ] || kill "$(cat /tmp/vault.pid)" 2>/dev/null; sleep 1; vault server -config=/etc/vault.hcl >/tmp/vault.log 2>&1 & echo $! >/tmp/vault.pid; n=0; until vault status >/dev/null 2>&1 || [ $? = 2 ] || [ $n -gt 20 ]; do n=$((n + 1)); sleep 0.5; done; }
{
	echo 'set -eu; . /estate/lib.sh; PG_PORT=5434 VAULT_UNSEAL=local VAULT_CACERT=/dev/null CONF=/etc/xogta/custody BIN=/tmp/bin VAULT_PROGRAM=$(command -v vault)'
	echo 'vault_wait() { sleep 1; }; unseal_key_here() { cat /tmp/here-key 2>/dev/null; }'
	echo 'systemctl() { case "$*" in "stop vault" ) kill "$(cat /tmp/vault.pid)"; sleep 1 ;; "start vault" ) c=$(sed -n "s/.*-config=//p" /run/systemd/system/vault.service.d/*.conf 2>/dev/null) || c=""; echo "${c:-usual}" >>/tmp/configs; vault server -config="${c:-/etc/vault.hcl}" >/tmp/vault.log 2>&1 & echo $! >/tmp/vault.pid; sleep 2 ;; "restart vault" ) systemctl stop vault; systemctl start vault ;; esac; }'
	echo 'curl() { cat >/dev/null; vault operator unseal "$VAULT_UNSEAL_KEY" >/dev/null; }'
	part custody '^UNSEAL_CRED=' '^install -d -m 0700 \/run\/xogta'
	echo 'HANDOFF_ENV=/run/xogta/handoff VAULT_UNSEAL_KEY=${KEY:-} VAULT_ROOT_TOKEN=${ROOT:-} VAULT_INSTALLER_SECRET_ID= handoff=no'
	part custody '^# opens_keys: whether the key set' '^vault_init() {'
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
su postgres -c "psql -p 5434 -d tokenization -qc 'CREATE TABLE vault (x int); CREATE TABLE pan_index (x int); INSERT INTO vault VALUES (1); GRANT ALL ON vault, pan_index TO tok_app'"
custody "KEY=$KEY" "ROOT=$ROOT" && [ "$(index)" = "$first" ] && ok "custody: an install over it keeps its keys" || bad "custody: an install over it"
no_keys() { # no_keys <what> <words> <env>...
	what=$1 words=$2; shift 2
	if custody "$@"; then bad "$what: it went through"; else grep -q "$words" /tmp/out && ok "$what" || bad "$what"; fi
}
VAULT_TOKEN=$ROOT vault kv metadata delete secret/tokenization/dek >/dev/null
no_keys "custody: no DEK is made beside cards" "holds no dek" "KEY=$KEY" "ROOT=$ROOT"
no_dek() { case $(VAULT_TOKEN=$ROOT vault kv metadata get secret/tokenization/dek 2>&1) in *"No value found"* ) ok "$1" ;; * ) bad "$1" ;; esac; }
no_keys "custody: nor with a token that Vault does not know" "Vault did not answer" "KEY=$KEY" ROOT=wrong
no_dek "custody:   and there is none after it"
# This token gets as far as the keys, and may ask for the one and not for the other.
printf 'path "auth/token/accessors" { capabilities = ["list", "sudo"] }\npath "secret/metadata/tokenization/k_index" { capabilities = ["read"] }\n' | VAULT_TOKEN=$ROOT vault policy write no-dek - >/dev/null
no_keys "custody: nor when Vault does not say what it has" "did not say whether it holds dek, so none was made" "KEY=$KEY" "ROOT=$(VAULT_TOKEN=$ROOT vault token create -policy=no-dek -field=token)"
no_dek "custody:   and there is none after that either"
sum() { find /var/lib/vault -type f -exec md5sum {} + | sort | md5sum; }
# After /var/lib/vault was put back from a backup: one of the two keys is another Vault's.
vault_up; echo "$KEY" >/tmp/here-key; custody "KEY=$(head -c 32 /dev/urandom | base64)" "ROOT=$ROOT" >/dev/null; grep -q "^KEY=$KEY " /tmp/keys && ok "custody: the operator's unseal key is another Vault's: this host's own opens it" || bad "custody: an operator's key of another Vault"
vault_up; head -c 32 /dev/urandom | base64 >/tmp/here-key; no_keys "custody: and when neither does, it says where to look" "look beside estate-state" "KEY=$(head -c 32 /dev/urandom | base64)" "ROOT=$ROOT"; rm /tmp/here-key
cut_out $E/roles/custody/setup.sh '^if \[ "$VAULT_UNSEAL" = local \]; then' '^else$' | sed 's/^else$/fi/' >/tmp/local.sh; [ "$(wc -l </tmp/local.sh)" -gt 10 ] || bad "custody: what keeps the unseal key here is gone"
# shellcheck disable=SC2034 # read in local.sh
keeps() { (. $E/lib.sh; VAULT_UNSEAL=local UNSEAL_CRED=/tmp/none UNSEAL_PLAIN=/tmp/plain VAULT_UNSEAL_KEY=right opened=$1; unseal_key_here() { cat /tmp/plain 2>/dev/null; }; . /tmp/local.sh) >/tmp/out 2>&1; cat /tmp/plain; }
echo stale >/tmp/plain; [ "$(keeps yes)" = right ] && ok "custody: the key that has just opened this Vault takes the place of another's here" || bad "custody: the key kept here is $(cat /tmp/plain)"
echo stale >/tmp/plain; [ "$(keeps no)" = stale ] && grep -q "cannot be told while it is open" /tmp/out && ok "custody: and does not while nobody can tell, which it says" || bad "custody: the key kept here was replaced without a proof"; rm /tmp/plain
vault_up # sealed, and its key gone
before=$(sum)
no_keys "custody: XOGTA_VAULT_RESET does not destroy the keys of cards" "Nothing was destroyed" XOGTA_VAULT_RESET=yes
[ "$(sum)" = "$before" ] && ok "custody: and /var/lib/vault is as it was" || bad "custody: /var/lib/vault was changed"
# With the keys in a KMS this Vault has none that are needed, if the wrapped ones open.
S=/etc/xogta/custody/kms/active/current; mkdir -p /tmp/bin $S
printf '#!/bin/sh\n[ -z "$VAULT_TOKEN" ] && [ -e /tmp/kms-up ]\n' >/tmp/bin/tok-keys; chmod +x /tmp/bin/tok-keys
echo "HMAC_CUSTODY_ARGS='-key-set $S'" >/etc/xogta/custody-kms.env
touch /tmp/kms-up
no_keys "custody: nor with the keys in a KMS and the key set lost" "may have the only copy" XOGTA_VAULT_RESET=yes
touch $S/k_index.1 $S/dek.1; rm /tmp/kms-up
no_keys "custody: nor when the key set does not open" "does not open now, so this Vault may have the only copy" XOGTA_VAULT_RESET=yes
(. $E/lib.sh; touch /tmp/kms-up; export CONF=/etc/xogta/custody BIN=/tmp/bin VAULT_TOKEN=installer
	cut_out $E/roles/custody/setup.sh '^opens_keys() {' >/tmp/opens.sh; . /tmp/opens.sh; opens_keys) &&
	ok "custody: the installer's own Vault token is not used on the KMS" || bad "custody: the installer's Vault token went to the KMS"
rm -f /tmp/kms-up
[ "$(sum)" = "$before" ] && ok "custody: and /var/lib/vault is still as it was" || bad "custody: /var/lib/vault was changed"
rm -r /etc/xogta/custody/kms /etc/xogta/custody-kms.env
kill "$(cat /tmp/vault.pid)"; sleep 1; mv /var/lib/vault /var/lib/vault.lost; mkdir /var/lib/vault; vault_up
no_keys "custody: an empty Vault beside cards is not initialised" "Restore /var/lib/vault" A=1
pg_ctlcluster $PG_VERSION custody stop -m fast; mv /srv/pg /srv/pg.off 2>/dev/null; mv /var/lib/postgresql/$PG_VERSION/custody /tmp/custody.off
no_keys "custody: nor when the database cannot be asked" "could not be asked" A=1
mv /tmp/custody.off /var/lib/postgresql/$PG_VERSION/custody; mv /srv/pg.off /srv/pg 2>/dev/null; pg_ctlcluster $PG_VERSION custody start
su postgres -c "psql -p 5434 -d tokenization -qc 'TRUNCATE vault'"
custody A=1 && ok "custody: a vault with no cards is made" || bad "custody: a vault with no cards"

echo "-- a new Vault whose only unseal key is still in memory" # goes on from the one before
cut_out $E/roles/custody/setup.sh '^if \[ "$handoff" = yes \]; then' '^fi$'  >/tmp/wait.sh
[ "$(wc -l </tmp/wait.sh)" -gt 5 ] || bad "custody: the wait for the unseal key to be taken is gone"
waits() { (. $E/lib.sh; sleep() { command sleep 1; }; export handoff=yes HANDOFF_ENV=/tmp/handoff OPERATOR_ENV=/tmp/op HANDOFF_TRIES=4; . /tmp/wait.sh; echo went on) >/tmp/out 2>&1; }
: >/tmp/handoff; waits; grep -q "went on" /tmp/out && bad "custody: keys would be made while the unseal key is only in memory" || { grep -q "only unseal key" /tmp/out && ok "custody: no key is made in a Vault nobody else can open" || bad "custody: the wait"; }
(sleep 2; rm /tmp/handoff) & waits; grep -q "went on" /tmp/out && ok "custody: it goes on once the operator has the unseal key" || bad "custody: it does not go on"

echo "-- a new Vault, and the install cut before the operator had anything of it" # goes on from the one before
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
# Killed there, and run again at once: the timer of the killed run is still set, and systemd
# has no second one by that name.
printf '#!/bin/sh\ncase "$*" in *unit=* ) u=$(echo "$*" | sed "s/.*--unit=\\([^ ]*\\).*/\\1/"); [ ! -e /tmp/timer.$u ] || { echo "Failed to start transient timer unit: Unit $u.timer was already loaded" >&2; exit 1; }; : >/tmp/timer.$u ;; esac\necho "$*" >>/tmp/timers\n' >$B/systemd-run
sed 's/^	echo .systemctl() {.*/&/' /tmp/custody.sh | sed 's/^systemctl() { case "$\*" in /&"stop xogta-generate-root-close.timer" ) rm -f \/tmp\/timer.xogta-generate-root-close ;; "is-active --quiet xogta-generate-root-close.service" ) return 3 ;; /' >/tmp/custody2.sh; mv /tmp/custody2.sh /tmp/custody.sh
sed '/^	systemctl restart vault && vault_wait && vault_unseal &&/i exit 9' /tmp/custody.sh >/tmp/killed.sh; rm -f /tmp/timer.*; env "KEY=$KEY" sh /tmp/killed.sh >/dev/null 2>&1
[ -e /tmp/timer.xogta-generate-root-close ] || bad "the test did not stop it with the timer set"
custody "KEY=$KEY" && ! grep -q "already loaded" /tmp/out && ok "custody: killed while it was open and run again at once: it goes through" || bad "custody: run again at once after a kill"
: >/tmp/timer.stays; printf '#!/bin/sh\nexit 1\n' >$B/systemd-run; custody "KEY=$KEY" && bad "custody: it opened Vault with no timer to close it" || { grep -q "could not be made just now: the timer that closes this again could not be set.*Run estate.sh install again" /tmp/out && [ ! -e /run/xogta-vault-open.hcl ] && ok "custody: with no timer it does not open it, and says what to do" || bad "custody: with no timer"; }
# -- the end
exit "$fails"
