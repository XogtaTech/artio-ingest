#!/bin/sh
# The inside of vault-data-test.sh.
# shellcheck disable=SC2154 # what it sets
. /test/vault-box.sh
D=/var/lib/postgresql/$PG_VERSION P=/srv/pg/postgresql/$PG_VERSION
here() { su postgres -c "PGOPTIONS='-c synchronous_commit=local' psql -p ${2:-5432} -d keyring -qtAc \"$1\"" 2>/dev/null; }
lib() { (. $E/lib.sh; . /etc/xogta/estate.conf; set +e; "$@"); }
copies() { find $P $D -maxdepth 1 \( -name '*.stale-*' -o -name '*.removing-*' -o -name '*.cloning' \) | sort | xargs; }

fresh; ok "a first install, with no cluster on either host"
[ ! -e /etc/xogta/opening-keyring ] && grep -q "is on its disk" /tmp/out && ok "everything was on the disk before the vault opened, and it says how long that took" || bad "a first install ended without opening the vault"
was=$(stat -c %i $P/keyring_standby); again 100/100 "an install over a healthy pair"
: >/tmp/no-greeting; estate rejoin keyring && grep -q "nothing to do" /tmp/out && ok "  and no host that greets at a login: the pair is in order" || bad "without a greeting"; rm /tmp/no-greeting
[ "$(stat -c %i $P/keyring_standby)" = "$was" ] && ok "  its standby follows, and is not copied again" || bad "a standby in order was copied again"

echo "-- what a replaced side leaves"
minting() { for w in 1 2 3 4; do (i=0; while su postgres -c "psql -p 5432 -d keyring -qc 'INSERT INTO subject VALUES ($w$i)'" 2>/dev/null; do i=$((i + 1)); done) & done; }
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

echo "-- cut in the first install"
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
# Both at once, on a vault in use: a package half installed, and the primary's directory torn.
fresh; mkdir -p /tmp/deb2/DEBIAN; sed 's/half-done/half-too/' /tmp/deb/DEBIAN/control >/tmp/deb2/DEBIAN/control; dpkg-deb -b /tmp/deb2 /tmp/half2.deb >/dev/null; dpkg --unpack /tmp/half2.deb >/dev/null 2>&1
pg_ctlcluster $PG_VERSION keyring stop -m immediate; find $P/keyring/ -type f \( -name PG_VERSION -o -name '1*' \) -exec truncate -s 0 {} +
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

echo "-- a commit that waits for a standby"
fresh; pg_ctlcluster $PG_VERSION keyring_standby stop
(su postgres -c "psql -p 5432 -d keyring -qc 'INSERT INTO subject VALUES (9001)'" >/dev/null 2>&1; echo $? >/tmp/waited) & sleep 1
(. $E/lib.sh; . /etc/xogta/estate.conf; . /test/pg-tune-stub.sh; pg_create_primary keyring 5432 pw 127.0.0.3/32; pg_tls keyring; pg_app_role 5432 keyring keyvault_app pw2) >/tmp/out 2>&1 || bad "the installer's own statements"
sleep 1; [ ! -e /tmp/waited ] && ok "an install does not let it report success, and its own statements do not wait" || bad "a commit that waited returned $(cat /tmp/waited)"
pkill -f 'INSERT INTO subject VALUES .9001' 2>/dev/null; pg_ctlcluster $PG_VERSION keyring_standby start; wait; rm -f /tmp/waited

echo "-- below estate.sh: the clone itself"
fresh
clone() { (. $E/lib.sh; . /etc/xogta/estate.conf; . /test/pg-tune-stub.sh; sleep() { :; }; pg_create_standby keyring_standby 5433 127.0.0.1 "$1" pw) >/tmp/out 2>&1; }
drop keyring
clone 5432 && bad "cloned from nothing" || { [ "$(rows 5433)" = 100 ] && grep -q "does not answer" /tmp/out && ok "a standby is kept while its primary does not answer" || bad "a standby whose primary does not answer"; }
(. $E/lib.sh; . /etc/xogta/estate.conf; . /test/pg-tune-stub.sh; pg_create_primary keyring 5432 pw; pg_tls keyring; pg_ctlcluster $PG_VERSION keyring restart) >/dev/null 2>&1
clone 5432; [ "$(rows 5433)" = 100 ] && grep -q "is another" /tmp/out && ok "a standby is kept beside another database" || bad "a standby beside another, empty database"
fresh; must estate promote keyring; clone 5432; [ "$(q 5433 'SELECT pg_is_in_recovery()')" = f ] && grep -q "failed over to it" /tmp/out && ok "and a promoted one is not made a standby again" || bad "a promoted one was replaced"

echo "-- a primary from an older image, and the log of its standby"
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
steered; (. $E/lib.sh; . /etc/xogta/estate.conf; pg_facts keyring_standby) >/tmp/out 2>&1
grep -qx log=lost /tmp/out && ok "a log that was written over is known, also where a record of the other history begins at the same place" || bad "a log that was written over"
steered later; lib pg_facts keyring_standby >/tmp/out
# shellcheck disable=SC2034 # read by pg_wal_read
(. $E/lib.sh; lg_did=$at lg_cp=0/0 lg_redo=0/0 lg_time=""; pg_wal_read $P/keyring_standby 1 "$(printf '0/%X000000' $((0x${at#*/} / 16777216)))" && [ "$lg_leads" = yes ]) || bad "the test: no record of the other history ends where the standby is ($at)"
grep -qx log=lost /tmp/out && ok "  and on a vault that was idle after its last checkpoint" || bad "a log written over after an idle standby's checkpoint: $(grep '^log=' /tmp/out)"

echo "-- a promotion that fails, and a log lost at the wrong moment"
until_state() { n=0; until [ "$(q $1 "$2")" = "$3" ] || [ $n -gt 60 ]; do n=$((n + 1)); sleep 0.5; done; }
PROMOTE_TRIES=3; export PROMOTE_TRIES
fresh; : >/tmp/no-promote
if estate promote keyring; then bad "a promotion without effect"; else [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && [ "$(q 5432 'SELECT pg_is_in_recovery()')" = f ] && grep -q "is the primary as before" /tmp/out && ok "of a pair in order: the old primary and the services are back" || bad "a promotion without effect: rows $(rows 5432)/$(rows 5433)"; fi
rm /tmp/no-promote
# image: A is from an older one, and only B has 100 of the 200 rows.
image() {
	# Autovacuum commits by itself, and that primary would then have something of its own.
	fresh; q 5432 'ALTER SYSTEM SET autovacuum = off'; q 5432 'SELECT pg_reload_conf()' >/dev/null; rm -rf /tmp/older; pg_ctlcluster $PG_VERSION keyring stop -m fast; cp -a $P/keyring /tmp/older; pg_ctlcluster $PG_VERSION keyring start; until_state 5432 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'" 1
	q 5432 'INSERT INTO subject SELECT generate_series(101, 200)'; until_state 5433 'SELECT count(*) FROM subject' 200
	[ "${1:-}" != stopped ] || pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; older "image$(date +%s%N)"
}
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

echo "-- a question that fails is no answer"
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
: >/tmp/no-psql; [ "$(lib pg_facts keyring_standby | grep '^log=')" = log=unknown ] && ok "whether a standby that takes no connection has its log is unknown" || bad "a standby that takes no connection: $(lib pg_facts keyring_standby)"; rm /tmp/no-psql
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

echo "-- an older image, and the network between the two hosts is cut"
image stopped; : >/tmp/cut
for w in "promote keyring" verify; do
	if estate $w; then bad "$w with the network cut"; else [ "$(rows 5432)/$(rows 5433)" = 100/ ] && grep -q "kr and kr-sb do not reach each other" /tmp/out && ok "$w says so, and changes nothing" || bad "$w with the network cut: rows $(rows 5432)/$(rows 5433)"; fi
done
stops=$(sed -n 's/.*First stop the older side, on kr as root: \(systemctl stop .* -m immediate\)\. Then give the network back.*/\1/p' /tmp/out | head -n 1)
[ -n "$stops" ] && sh -c "$stops" >>/tmp/out 2>&1; rm /tmp/cut
estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 200/200 ] && ok "  and after what it says to do, promote has every row" || bad "promote after the network is back: rows $(rows 5432)/$(rows 5433)"

echo "-- an ordinary week"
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

echo "-- an install cut after the vault opened, before its services were there"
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
young; find "$P/keyring/" -type f \( -name PG_VERSION -o -name '1*' \) -exec truncate -s 0 {} +; : >"$P/keyring/postgresql.auto.conf"; walk "the primary torn"
# A cluster minutes old, right after both were killed.
for i in 1 2 3; do
	fresh; (. $E/lib.sh; pg_stop_now keyring; pg_stop_now keyring_standby); pg_ctlcluster $PG_VERSION keyring start; [ $i = 1 ] || sleep $i; estate rejoin keyring; e_rc=$?; sleep 1; estate verify
	[ "$e_rc" = 0 ] && ! grep -q "cannot be compared\|Decide which" /tmp/out && [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && ok "a pair minutes old, both sides killed: rejoin puts it in order ($i)" || bad "a pair minutes old, both sides killed ($i), exit $e_rc"
done

echo "-- where the standby's own checkpoint is"
says_log() { lib pg_facts "${1:-keyring_standby}" | grep '^log='; }
fresh; [ "$(says_log)" = log=ok ] && ok "a standby just copied, with no checkpoint of its own yet" || bad "just copied: $(says_log)"
# One that is starting up: said every half minute, and a standby is given up on, a primary not.
# shellcheck disable=SC2034 # read by pg_in_force
up_after() { (. $E/lib.sh; sleep() { echo x >>/tmp/tried; }; su() { [ "$(wc -l </tmp/tried)" -lt 100 ] || { echo "9 on"; return 0; }; echo "FATAL:  the database system is starting up" >&2; return 2; }; STANDBY_UP_TRIES=70; pg_in_force "$1") >/tmp/out 2>&1; }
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

echo "-- the primary's host is lost"
# The standby has replayed all of its log, and only the end of it is read, however much it is. It
# is cut off first, makes a checkpoint right after its promotion, and is not restarted before.
lost_host() { echo 127.0.0.2 >/tmp/unreachable; estate promote keyring --old-primary-is-down=powered-off; l_rc=$?; rm -f /tmp/unreachable; return $l_rc; }
long_log() { # a pair with some segments since the standby's checkpoint, and its primary gone
	fresh; for port in 5432 5433; do q $port "ALTER SYSTEM SET checkpoint_timeout = '1d'"; q $port 'SELECT pg_reload_conf()' >/dev/null; done; q 5432 CHECKPOINT; sleep 1; q 5433 CHECKPOINT
	for i in 1 2 3 4 5 6 7 8; do q 5432 "INSERT INTO subject VALUES (910$i)"; q 5432 'SELECT pg_switch_wal()' >/dev/null; done; here 'INSERT INTO subject VALUES (9110)'; sleep 2; had=$(rows 5433)
	pg_ctlcluster $PG_VERSION keyring stop -m immediate
	seg_of() { echo $((0x$(q 5433 "SELECT split_part($1::text, '/', 2)${2:-}") / 16777216)); }
	from=$(seg_of checkpoint_lsn ' FROM pg_control_checkpoint()') to=$(seg_of 'pg_last_wal_replay_lsn()'); began=$(q 5433 'SELECT pg_postmaster_start_time()')
}
beyond() { [ "$(q 5433 "SELECT timeline_id = 2 AND redo_lsn >= split_part(trim(E'\\n' FROM pg_read_file('pg_wal/00000002.history')), E'\\t', 2)::pg_lsn FROM pg_control_checkpoint()")" = t ]; }
long_log; rm -rf /tmp/gone-wal; mkdir /tmp/gone-wal; n=$((from + 1)); while [ $n -lt $((to - 1)) ]; do mv "$P/keyring_standby/pg_wal/$(printf '00000001%016X' $n)" /tmp/gone-wal/; n=$((n + 1)); done; [ "$(find /tmp/gone-wal -type f | wc -l)" -ge 4 ] || bad "the test took no log away ($from to $to)"
[ "$(says_log)" != log=ok ] && ok "with a hole in the middle of its log, a standby is not in order for anything else" || bad "a hole in the log is not seen"
lost_host && beyond || bad "a promotion with the end of the log alone"
pg_ctlcluster $PG_VERSION keyring_standby stop -m immediate; pg_ctlcluster $PG_VERSION keyring_standby start; until_state 5433 'SELECT pg_is_in_recovery()' f
[ "$(rows 5433)" = "$had" ] && ok "  it is promoted, makes its checkpoint, and has every row after a crash" || bad "after the promotion and a crash: $(rows 5433) of $had rows"
# Without that checkpoint a crash would open it, without an error, and rows would be missing.
long_log; : >/tmp/no-checkpoint; lost_host && bad "it goes on without a checkpoint" || { grep -q "DO NOT RESTART THIS DATABASE" /tmp/out && [ "$(q 5433 'SELECT pg_postmaster_start_time()')" = "$began" ] && [ "$(rows 5433)" = "$had" ] && ok "no checkpoint after the promotion: it stops there, says so, and has restarted nothing" || bad "no checkpoint after the promotion"; }
rm -f /tmp/no-checkpoint; pg_ctlcluster $PG_VERSION keyring start; sleep 1; estate rejoin keyring && [ "$(rows 5432)/$(rows 5433)" = "$had/$had" ] && ok "  and rejoin goes on from there" || bad "rejoin after a promotion that made no checkpoint"
# Without the segment of its last record PostgreSQL ends the promotion, and the cluster with it.
long_log; last=$(printf '00000001%016X' "$to"); mv "$P/keyring_standby/pg_wal/$last" /tmp/gone-wal/
lost_host && bad "a standby without its last segment is promoted" || { [ "$(q 5433 'SELECT pg_is_in_recovery()')/$(rows 5433)/$(q 5433 'SELECT pg_postmaster_start_time()')" = "t/$had/$began" ] && ok "without the last segment of its log: refused, and it still runs and answers with all its rows" || bad "without the last segment of its log"; }
# Its end written over, by a primary from an older image that is lost after that.
steered later; [ "$(says_log)" = log=lost ] || bad "the test wrote over no log: $(says_log)"; had=$(rows 5433); began=$(q 5433 'SELECT pg_postmaster_start_time()'); pg_ctlcluster $PG_VERSION keyring stop -m immediate
lost_host && bad "a standby whose log was written over is promoted" || { [ "$(q 5433 'SELECT pg_is_in_recovery()')/$(rows 5433)/$(q 5433 'SELECT pg_postmaster_start_time()')" = "t/$had/$began" ] && grep -q "was cut off from" /tmp/out && ok "the end of its log written over: refused, and it still answers with all its rows" || bad "a log that was written over, and the primary lost"; }

echo "-- the time of the last commit, and of the checkpoint"
# pg_promotable compares the two to know whether the standby's log is whole. Each of these is a
# vault in order that nobody writes to after that. TIMES has others than these to ask, and LOST
# the ones in which the log then really is lost: that is never called whole.
apt-get install -yq --no-install-recommends faketime >/dev/null 2>&1; FT=$(find /usr/lib -name libfaketimeMT.so.1 | head -n 1)
clock() { env=/etc/postgresql/$PG_VERSION/keyring/environment; echo '# nothing set' >$env; [ -z "$1" ] || printf "LD_PRELOAD = '%s'\nFAKETIME = '%s'\n" "$FT" "$1" >$env; pg_ctlcluster $PG_VERSION keyring restart -m fast; until_state 5432 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'" 1; }
early() { until [ "$(date +%N | cut -c1)" = 1 ]; do :; done; }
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

echo "-- an install of the vault's host alone, whose standby has to be copied again"
fresh; q 5432 CHECKPOINT; pg_ctlcluster $PG_VERSION keyring stop -m fast; rm -rf /tmp/older; cp -a $P/keyring /tmp/older; pg_ctlcluster $PG_VERSION keyring start; sleep 1
for i in 1 2 3; do q 5432 CHECKPOINT; here "SELECT pg_logical_emit_message(false, '', repeat('x', 9000))" >/dev/null; done; q 5432 CHECKPOINT; sleep 2; pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; older only
if ONLY=kr estate install; then bad "a standby was set aside that nobody copies"; else [ -e $P/keyring_standby/standby.signal ] && [ ! -s /tmp/installed ] && grep -q "Run estate.sh rejoin keyring" /tmp/out && estate rejoin keyring && ONLY=kr estate install && ok "is refused, and goes through after rejoin" || bad "an install of the vault's host alone"; fi

echo "-- hosts of an earlier release"
fresh; echo 'fail() { echo "error: $*" >&2; exit 1; }' >/opt/xogta/keyring/current/role/lib.sh
estate promote keyring && estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && ok "promote and back, with this release's functions" || bad "promote on hosts of an earlier release"
cp $E/lib.sh /opt/xogta/keyring/current/role/
mkdir -p /alone; cp $E/estate.sh /alone/
if (cd /work && sh /alone/estate.sh promote keyring) >/tmp/out 2>&1; then bad "estate.sh without its functions reports success"; else [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && grep -q "no lib.sh beside" /tmp/out && ok "estate.sh without them does nothing, and says so" || bad "estate.sh without its functions"; fi

echo "-- a vault restored from a backup alone, with the commands of docs/ESTATE.md"
# steps <name>: the commands under that mark.
steps() { awk -v m="<!-- steps: $1 -->" '$0 == m { on = 1; next } on && /^    / { print substr($0, 5); had = 1; next } on && had && NF { exit }' /ESTATE.md; }
mv $B/systemctl $B/systemctl.stub; cat >$B/systemctl <<'X'
#!/bin/sh
for a in "$@"; do case $a in postgresql@17-* ) pg_ctlcluster 17 "${a#postgresql@17-}" "$1" ;; esac; done
exec /usr/local/bin/systemctl.stub "$@"
X
printf '#!/bin/sh\nwhile [ $# -gt 1 ]; do cp "$1" /root/; shift; done\n' >$B/scp; chmod +x $B/systemctl $B/scp
fresh; q 5432 'ALTER TABLE subject ADD dek_ct bytea DEFAULT '"''"', ADD dek_version int DEFAULT 1, ADD shredded_at timestamptz; CREATE TABLE retained_copy (dek_version int); INSERT INTO subject SELECT generate_series(101, 150)'
for k in kek kek-restricted; do openssl rand -hex 32 >/etc/xogta/keyring/$k; done; was=$(cat /etc/xogta/keyring/kek)
[ -e /etc/xogta/keyring-pg.env ] || echo 'PG_REPL_PASS=pw' >/etc/xogta/keyring-pg.env
mkdir -p /work/backup; { echo 'KR=127.0.0.2 KR_DB=127.0.0.2 B=/work/backup'; steps backup | sed -n '/^echo "select .people/,/keyring.sql"$/p'; steps backup | grep 'ssh root@$KR.*keyring'; } >/tmp/take.sh
(cd /work && sh /tmp/take.sh) >/tmp/out 2>&1; [ "$(grep -c '^ok ' /tmp/out)" = 2 ] && grep -q "people under KEK 1|150" /work/backup/keyring.counts && ok "the backup is taken" || bad "the backup"
fresh; for k in kek kek-restricted; do openssl rand -hex 32 >/etc/xogta/keyring/$k; done; : >/var/lib/keyring/resolve.idx
{ echo 'KR=127.0.0.2 KR_SB=127.0.0.3 CU_SB=127.0.0.3 B=/work/backup'; steps restore-keyring; } >/tmp/back.sh; (cd /work && sh /tmp/back.sh) >/tmp/out 2>&1
[ "$(rows 5432)/$(rows 5433)" = 100/100 ] && [ ! -e $P/keyring.empty ] && grep -q "^STOP: keyring here is not the empty vault.*rows: 100" /tmp/out && ok "  a vault with rows is not set aside for it" || bad "the restore over a vault with rows"
q 5432 'TRUNCATE subject'
# Cut after a move, and further on: the same block says STOP, and what puts the empty vault back.
{ echo 'KR=127.0.0.2'; steps restore-keyring-again; } >/tmp/again.sh; (cd /work && sh /tmp/again.sh) >/tmp/out 2>&1; grep -q "^STOP: nothing was set aside" /tmp/out && [ "$(rows 5432)" = 0 ] && ok "  nothing is put back where nothing was set aside" || bad "the empty vault put back over itself"
for cut in 'mv keyring keyring.empty' 'tar -C keyring -xf' 'mv .etc.xogta.keyring '; do
	grep -q "$cut" /tmp/back.sh || bad "the block has no \"$cut\""
	sed "s#$cut.*#&; exit 9#" /tmp/back.sh >/tmp/cut.sh; (cd /work && sh /tmp/cut.sh) >/tmp/out 2>&1; (cd /work && sh /tmp/back.sh) >/tmp/out 2>&1
	grep -q "^STOP: keyring here is not the empty vault" /tmp/out && (cd /work && sh /tmp/again.sh) >/tmp/out 2>&1 && [ "$(rows 5432)" = 0 ] && [ ! -e $P/keyring.empty ] && [ -s /etc/xogta/keyring/kek ] && ok "  cut at \"$cut\": STOP, and then the empty vault is back" || bad "cut at \"$cut\""
done
(cd /work && sh /tmp/back.sh) >/tmp/out 2>&1
[ "$(rows 5432)" = 150 ] && [ "$(cat /etc/xogta/keyring/kek)" = "$was" ] && ok "the database and the keys are back" || bad "the restore: $(rows 5432) rows"
estate install && bad "an install replaced the standby of another database" || { grep -q "two different databases" /tmp/out && ok "  an install does not replace the standby, a copy of the empty vault" || bad "an install beside another database"; }
# The block for the keyring alone. left <what> <words>: it has to leave the standby as it is.
aside() { (cd /work && sh -c "KR=$KR_IS KR_SB=127.0.0.3; $(steps restore-standbys | sed 's/ && aside "$CU".*//')") >/tmp/out 2>&1; }
left() { aside; grep -q "^STOP: keyring_standby on this host $2" /tmp/out && [ -s $P/keyring_standby/PG_VERSION ] && [ ! -e $P/keyring_standby.empty ] && ok "  $1: left alone" || bad "$1"; }
steps restore-standbys | grep -q '&& aside "$CU" "$CU_SB" custody$' || bad "the block does not end with custody's"
KR_IS=127.0.0.2; mv $P/keyring.empty $P/keyring.other; left "nothing to compare the standby with" "is no copy of the empty vault"
mv $P/keyring.other $P/keyring.empty; mkdir $P/keyring_standby.empty; aside; rmdir $P/keyring_standby.empty; grep -q "^STOP.*beside it already" /tmp/out && [ -s $P/keyring_standby/PG_VERSION ] && ok "  one set aside before is in the way: left alone" || bad "a directory in the way"
mv $B/pg_ctlcluster $B/pg_ctlcluster.off; printf '#!/bin/sh\nexit 1\n' >$B/pg_ctlcluster; chmod +x $B/pg_ctlcluster; aside; mv $B/pg_ctlcluster.off $B/pg_ctlcluster; [ -s $P/keyring_standby/PG_VERSION ] && [ -n "$(q 5433 'SELECT 1')" ] && ok "  a stop that fails: left alone" || bad "a stop that fails"
printf '#!/bin/sh\ncase "$*" in *keyring_standby* ) exit 1 ;; esac; exec /usr/bin/mv "$@"\n' >$B/mv; chmod +x $B/mv; aside; rm $B/mv; [ -s $P/keyring_standby/PG_VERSION ] && pg_lsclusters -h | grep -q keyring_standby && ok "  a move that fails: nothing is dropped" || bad "a move that fails"
pg_ctlcluster $PG_VERSION keyring_standby start; until_state 5433 'SELECT pg_is_in_recovery()' t
pg_ctlcluster $PG_VERSION keyring_standby promote; until_state 5433 'SELECT pg_is_in_recovery()' f; left "it was promoted" "is not a running standby"
pg_ctlcluster $PG_VERSION keyring_standby stop -m immediate; left "it is stopped" "is not a running standby"; pg_ctlcluster $PG_VERSION keyring_standby start; until_state 5433 'SELECT pg_is_in_recovery()' f
su postgres -c "touch $P/keyring_standby/standby.signal"; pg_ctlcluster $PG_VERSION keyring_standby restart -m fast; until_state 5433 'SELECT pg_is_in_recovery()' t; aside; grep -q "^set aside: keyring_standby" /tmp/out && [ -d $P/keyring_standby.empty ] || bad "the standby was not set aside"
estate install && [ "$(rows 5432)/$(rows 5433)" = 150/150 ] && [ "$(q 5432 "SELECT sync_state FROM pg_stat_replication")" = sync ] && [ "$(cat /etc/xogta/keyring/kek)" = "$was" ] && ok "  and with that set aside it goes through, with every row on both sides" || bad "the install over the restored vault: $(rows 5432)/$(rows 5433)"
mv $B/systemctl.stub $B/systemctl; rm $B/scp; rm -rf $P/*.empty

kek_part() { (echo 'set -eu; . /estate/lib.sh; . /etc/xogta/secrets.env; PG_PORT=5432 ENVFILE=/etc/xogta/keyring.env'; part keyring '^SECRETS=\/etc' '^if \[ ! -s "\$SECRETS\/api-token"') >/tmp/kek.sh; sh /tmp/kek.sh >/tmp/out 2>&1; }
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
	echo 'vault_wait() { sleep 1; }; unseal_key_here() { cat /tmp/here-key 2>/dev/null; }'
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
# After /var/lib/vault was put back from a backup: one of the two keys is another Vault's.
vault_up; echo "$KEY" >/tmp/here-key; custody "KEY=$(head -c 32 /dev/urandom | base64)" "ROOT=$ROOT" >/dev/null; grep -q "^KEY=$KEY " /tmp/keys && ok "custody: the operator's unseal key is another Vault's: this host's own opens it" || bad "custody: an operator's key of another Vault"
vault_up; head -c 32 /dev/urandom | base64 >/tmp/here-key; no_keys "custody: and when neither does, it says where to look" "look beside estate-state" "KEY=$(head -c 32 /dev/urandom | base64)" "ROOT=$ROOT"; rm /tmp/here-key
sed -n '/^if \[ "$VAULT_UNSEAL" = local \]; then/,/^else$/p' $E/roles/custody/setup.sh | sed 's/^else$/fi/' >/tmp/local.sh; [ "$(wc -l </tmp/local.sh)" -gt 10 ] || bad "custody: what keeps the unseal key here is gone"
# shellcheck disable=SC2034 # read in local.sh
keeps() { (. $E/lib.sh; VAULT_UNSEAL=local UNSEAL_CRED=/tmp/none UNSEAL_PLAIN=/tmp/plain VAULT_UNSEAL_KEY=right opened=$1; unseal_key_here() { cat /tmp/plain 2>/dev/null; }; . /tmp/local.sh) >/tmp/out 2>&1; cat /tmp/plain; }
echo stale >/tmp/plain; [ "$(keeps yes)" = right ] && ok "custody: the key that has just opened this Vault takes the place of another's here" || bad "custody: the key kept here is $(cat /tmp/plain)"
echo stale >/tmp/plain; [ "$(keeps no)" = stale ] && grep -q "cannot be told while it is open" /tmp/out && ok "custody: and does not while nobody can tell, which it says" || bad "custody: the key kept here was replaced without a proof"; rm /tmp/plain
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
# Killed there, and run again at once: the timer of the killed run is still set, and systemd
# has no second one by that name.
printf '#!/bin/sh\ncase "$*" in *unit=* ) u=$(echo "$*" | sed "s/.*--unit=\\([^ ]*\\).*/\\1/"); [ ! -e /tmp/timer.$u ] || { echo "Failed to start transient timer unit: Unit $u.timer was already loaded" >&2; exit 1; }; : >/tmp/timer.$u ;; esac\necho "$*" >>/tmp/timers\n' >$B/systemd-run
sed 's/^	echo .systemctl() {.*/&/' /tmp/custody.sh | sed 's/^systemctl() { case "$\*" in /&"stop xogta-generate-root-close.timer" ) rm -f \/tmp\/timer.xogta-generate-root-close ;; "is-active --quiet xogta-generate-root-close.service" ) return 3 ;; /' >/tmp/custody2.sh; mv /tmp/custody2.sh /tmp/custody.sh
sed '/^	systemctl restart vault && vault_wait && vault_unseal &&/i exit 9' /tmp/custody.sh >/tmp/killed.sh; rm -f /tmp/timer.*; env "KEY=$KEY" sh /tmp/killed.sh >/dev/null 2>&1
[ -e /tmp/timer.xogta-generate-root-close ] || bad "the test did not stop it with the timer set"
custody "KEY=$KEY" && ! grep -q "already loaded" /tmp/out && ok "custody: killed while it was open and run again at once: it goes through" || bad "custody: run again at once after a kill"
: >/tmp/timer.stays; printf '#!/bin/sh\nexit 1\n' >$B/systemd-run; custody "KEY=$KEY" && bad "custody: it opened Vault with no timer to close it" || { grep -q "could not be made just now: the timer that closes this again could not be set.*Run estate.sh install again" /tmp/out && [ ! -e /run/xogta-vault-open.hcl ] && ok "custody: with no timer it does not open it, and says what to do" || bad "custody: with no timer"; }
exit "$fails"
