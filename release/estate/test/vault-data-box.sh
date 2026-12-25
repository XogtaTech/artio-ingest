#!/bin/sh
# The inside of vault-data-test.sh.
# shellcheck disable=SC2154 # what it sets
. /test/vault-box.sh
D=/var/lib/postgresql/$PG_VERSION P=/srv/pg/postgresql/$PG_VERSION
here() { su postgres -c "PGOPTIONS='-c synchronous_commit=local' psql -p ${2:-5432} -d keyring -qtAc \"$1\"" 2>/dev/null; }
# refuses <what> <words> <command>...: and no role ran.
refuses() { r_what=$1 r_words=$2; shift 2; if estate "$@"; then bad "$r_what: it went through"; else [ ! -s /tmp/installed ] && grep -q -- "$r_words" /tmp/out && ok "$r_what" || bad "$r_what"; fi; }
copies() { find $P $D -maxdepth 1 \( -name '*.stale-*' -o -name '*.removing-*' -o -name '*.cloning' \) | sort | xargs; }

fresh; ok "a first install, with no cluster on either host"
[ ! -e /etc/xogta/opening-keyring ] && grep -q "is on its disk" /tmp/out && ok "everything was on the disk before the vault opened, and it says how long that took" || bad "a first install ended without opening the vault"
was=$(stat -c %i $P/keyring_standby); again 100/100 "an install over a healthy pair"
[ "$(stat -c %i $P/keyring_standby)" = "$was" ] && ok "  its standby follows, and is not copied again" || bad "a standby in order was copied again"

echo "-- both databases gone, and a copy of the vault's files kept"
fresh; drop keyring keyring_standby; mkdir -p /work/estate-state/kr/copy-keyring
refuses "both databases gone, and a copy of the vault's files kept" "is of one it had" install
mv /work/estate-state/kr/copy-keyring /work/estate-state/kr/copy-keyring.20260101T000000Z
refuses "and a copy that was never put in its place" "is of one it had" install
rm -r /work/estate-state/kr/copy-keyring.*

kek_part() { (echo 'set -eu; . /estate/lib.sh; . /etc/xogta/secrets.env; PG_PORT=5432 ENVFILE=/etc/xogta/keyring.env primary_at='; part keyring '^SECRETS=\/etc' '^if \[ ! -s "\$SECRETS\/api-token"') >/tmp/kek.sh; sh /tmp/kek.sh >/tmp/out 2>&1; }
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
steered() {
	for try in 1 2 3 4 5 6; do
		fresh; rm -rf /tmp/older /tmp/newer.*; pg_ctlcluster $PG_VERSION keyring stop -m fast; cp -a $P/keyring /tmp/older; pg_ctlcluster $PG_VERSION keyring start; sleep 6
		q 5432 'INSERT INTO subject SELECT generate_series(101, 200)'; q 5432 'UPDATE subject SET id = id'; sleep 1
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

echo "-- a promotion that fails, and a log lost at the wrong moment"
until_state() { n=0; until [ "$(q $1 "$2")" = "$3" ] || [ $n -gt 60 ]; do n=$((n + 1)); sleep 0.5; done; }
PROMOTE_TRIES=3; export PROMOTE_TRIES
fresh; : >/tmp/no-promote
if estate promote keyring; then bad "a promotion without effect"; else [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && [ "$(q 5432 'SELECT pg_is_in_recovery()')" = f ] && grep -q "is the primary as before" /tmp/out && ok "of a pair in order: the old primary and the services are back" || bad "a promotion without effect: rows $(rows 5432)/$(rows 5433)"; fi
rm /tmp/no-promote
# image: A is from an older one, and only B has 100 of the 200 rows.
image() {
	fresh; rm -rf /tmp/older; pg_ctlcluster $PG_VERSION keyring stop -m fast; cp -a $P/keyring /tmp/older; pg_ctlcluster $PG_VERSION keyring start; until_state 5432 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'" 1
	q 5432 'INSERT INTO subject SELECT generate_series(101, 200)'; until_state 5433 'SELECT count(*) FROM subject' 200
	[ "${1:-}" != stopped ] || pg_ctlcluster $PG_VERSION keyring_standby stop -m fast; older "image$(date +%s%N)"
}
for b in running stopped; do
	image $b; : >/tmp/no-promote
	if estate promote keyring; then bad "a promotion without effect, B $b"; else
		pg_lsclusters -h | grep -q "keyring  *5432 down" && grep -q "Do not start keyring:" /tmp/out && ok "of a standby that is ahead ($b): the older primary stays stopped, and it says why" || bad "an older primary after a failed promotion, B $b: $(pg_lsclusters -h | awk '{ print $2, $4 }' | xargs)"
	fi
	rm /tmp/no-promote
	estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 200/200 ] && ok "  and promote again, as it says, has every row" || bad "promote again, B $b: rows $(rows 5432)/$(rows 5433)"
done
image running
printf "su postgres -c \"PGOPTIONS='-c synchronous_commit=local' psql -p 5432 -d keyring -qc 'CREATE TABLE more AS SELECT generate_series(1, 20000)'\"; sleep 8\n" >/tmp/at-fence
if estate promote keyring; then bad "a log lost before the fence"; else
	[ "$(rows 5433)" = 200 ] && pg_lsclusters -h | grep -q "keyring  *5432 down" && grep -q "URGENT" /tmp/out && ok "a log that is lost before the primary is stopped: its standby runs on, and how to save its rows is said" || bad "a log lost before the fence: B has $(rows 5433), $(pg_lsclusters -h | awk '{ print $2, $4 }' | xargs)"
fi
unset PROMOTE_TRIES

echo "-- hosts of an earlier release"
fresh; echo 'fail() { echo "error: $*" >&2; exit 1; }' >/opt/xogta/keyring/current/role/lib.sh
estate promote keyring && estate promote keyring && [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && ok "promote and back, with this release's functions" || bad "promote on hosts of an earlier release"
cp $E/lib.sh /opt/xogta/keyring/current/role/
mkdir -p /alone; cp $E/estate.sh /alone/
if (cd /work && sh /alone/estate.sh promote keyring) >/tmp/out 2>&1; then bad "estate.sh without its functions reports success"; else [ "$(rows 5432)/$(rows 5433)" = 100/100 ] && grep -q "no lib.sh beside" /tmp/out && ok "estate.sh without them does nothing, and says so" || bad "estate.sh without its functions"; fi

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
	echo 'set -eu; . /estate/lib.sh; PG_PORT=5434 VAULT_UNSEAL=local VAULT_CACERT=/dev/null CONF=/etc/xogta/custody BIN=/tmp/bin'
	echo 'vault_wait() { sleep 1; }; unseal_key_here() { :; }'
	echo 'systemctl() { case "$*" in "stop vault" ) kill "$(cat /tmp/vault.pid)"; sleep 1 ;; "start vault" ) c=$(sed -n "s/.*-config=//p" /run/systemd/system/vault.service.d/*.conf 2>/dev/null) || c=""; echo "${c:-usual}" >>/tmp/configs; vault server -config="${c:-/etc/vault.hcl}" >/tmp/vault.log 2>&1 & echo $! >/tmp/vault.pid; sleep 2 ;; "restart vault" ) systemctl stop vault; systemctl start vault ;; esac; }'
	echo 'curl() { cat >/dev/null; vault operator unseal "$VAULT_UNSEAL_KEY" >/dev/null; }'
	part custody '^UNSEAL_CRED=' '^install -d -m 0700 \/run\/xogta'
	echo 'HANDOFF_ENV=/run/xogta/handoff VAULT_UNSEAL_KEY=${KEY:-} VAULT_ROOT_TOKEN=${ROOT:-} VAULT_INSTALLER_SECRET_ID= handoff=no'
	part custody '^# opens_keys <identity>' '^vault_init() {'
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
# With the keys in a KMS this Vault has none that are needed, if the wrapped ones open.
mkdir -p /tmp/bin /etc/xogta/custody/keys /etc/xogta/kms/custody-hmac /etc/xogta/kms/custody-vault
printf '#!/bin/sh\n[ -z "$VAULT_TOKEN" ] && [ -e /tmp/kms-up ]\n' >/tmp/bin/tok-keys; chmod +x /tmp/bin/tok-keys
for i in hmac vault; do echo "HMAC_CUSTODY_ARGS='-kms=x -vault-id 1'" >/etc/xogta/custody-kms-$i.env; echo A=b >/etc/xogta/kms/custody-$i/kms.env; done
touch /tmp/kms-up
no_keys "custody: nor with the keys in a KMS and the wrapped ones lost" "may have the only copy" XOGTA_VAULT_RESET=yes
touch /etc/xogta/custody/keys/k_index.1 /etc/xogta/custody/keys/dek.1; rm /tmp/kms-up
no_keys "custody: nor when the wrapped ones do not open" "may have the only copy" XOGTA_VAULT_RESET=yes
(. $E/lib.sh; touch /tmp/kms-up; export CONF=/etc/xogta/custody BIN=/tmp/bin VAULT_TOKEN=installer
	sed -n '/^opens_keys() {/,/^}/p' $E/roles/custody/setup.sh >/tmp/opens.sh; . /tmp/opens.sh; opens_keys /etc/xogta/kms/custody-vault) &&
	ok "custody: the installer's own Vault token is not used on the KMS" || bad "custody: the installer's Vault token went to the KMS"
rm -f /tmp/kms-up
[ "$(sum)" = "$before" ] && ok "custody: and /var/lib/vault is still as it was" || bad "custody: /var/lib/vault was changed"
rm -r /etc/xogta/custody/keys /etc/xogta/custody-kms-*.env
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
exit "$fails"
