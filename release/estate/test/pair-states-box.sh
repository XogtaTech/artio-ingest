#!/bin/sh
# The inside of pair-states-test.sh.
. /test/vault-box.sh
D=/var/lib/postgresql/$PG_VERSION P=/srv/pg/postgresql/$PG_VERSION
KEEP=/saved; mkdir -p $KEEP
stop() { # stop <cluster> [immediate]: a crash, whatever starts and stops Postgres here
	if [ "${2:-}" = immediate ]; then (. $E/lib.sh; pg_stop_now "$1"); else pg_ctlcluster $PG_VERSION "$1" stop >/dev/null 2>&1; fi
}
start() { pg_ctlcluster $PG_VERSION "$1" start >/dev/null 2>&1; }
here() { su postgres -c "PGOPTIONS='-c synchronous_commit=local' psql -p $1 -d keyring -qtAc \"$2\"" 2>/dev/null; }
until_rows() { n=0; until [ "$(rows "$1")" = "$2" ] || [ $n -gt 40 ]; do n=$((n + 1)); sleep 0.25; done; }
up() { [ "$(q "$1" 'SELECT 1')" = 1 ]; }
save() { mkdir -p "$KEEP/$1"; for d in /srv/pg /etc/postgresql /var/lib/postgresql/$PG_VERSION /etc/xogta; do mkdir -p "$KEEP/$1$(dirname "$d")"; cp -a "$d" "$KEEP/$1$d"; done; }
restore() {
	pkill -KILL -u postgres postgres 2>/dev/null; while pgrep -u postgres postgres >/dev/null; do sleep 0.1; done
	[ ! -d /run/systemd/system ] || { systemctl stop 'postgresql@*'; systemctl reset-failed 'postgresql@*'; } 2>/dev/null
	rm -f /tmp/unreachable /var/run/postgresql/.s.PGSQL.*; rm -rf /work/estate-state/.[a-z]*
	for d in /srv/pg /etc/postgresql /var/lib/postgresql/$PG_VERSION /etc/xogta; do rm -rf "$d"; cp -a "$KEEP/$1$d" "$d"; done
}
pair() { restore pair; start keyring; start keyring_standby; until_rows 5433 100; n=0; until [ "$(q 5432 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'")" = 1 ] || [ $n -gt 60 ]; do n=$((n + 1)); sleep 0.25; done; }
over() { restore over; start keyring_standby; start keyring; until_rows 5432 150; n=0; until [ "$(q 5433 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'")" = 1 ] || [ $n -gt 60 ]; do n=$((n + 1)); sleep 0.25; done; }
points() { sed -i "s#@[^/@]*/#@$1/#" /etc/xogta/keyring/dsn; }
tear() { find "$P/$1/" -type f \( -name PG_VERSION -o -name '1*' \) -exec truncate -s 0 {} +; : >"$P/$1/postgresql.auto.conf"; }

m_order() { pair; }
m_standby_stopped() { pair; stop keyring_standby; here 5432 'INSERT INTO subject SELECT generate_series(101, 150)'; }
off_line() { q 5433 "ALTER SYSTEM SET primary_conninfo = 'host=127.0.0.2 port=1'"; q 5433 'SELECT pg_reload_conf()' >/dev/null; sleep 1; }
m_standby_lost_connection() { pair; off_line; here 5432 'INSERT INTO subject SELECT generate_series(101, 150)'; }
m_standby_paused() { pair; q 5433 'SELECT pg_wal_replay_pause()' >/dev/null; here 5432 'INSERT INTO subject SELECT generate_series(101, 150)'; sleep 1; }
m_standby_with_target() { pair; stop keyring_standby; echo "recovery_target_action = 'promote'" >>$P/keyring_standby/postgresql.auto.conf; }
m_standby_gone() { pair; drop keyring_standby; }
m_standby_damaged() { pair; stop keyring_standby; tear keyring_standby; }
m_standby_not_mounted() { pair; stop keyring_standby; mv $P/keyring_standby /tmp/away; }
m_standby_unreachable() { pair; echo 127.0.0.3 >/tmp/unreachable; }
m_primary_stopped() { pair; stop keyring; }
m_primary_crashed() { pair; stop keyring immediate; }
m_primary_crashed_ahead() { pair; off_line; here 5432 'INSERT INTO subject VALUES (101)'; stop keyring immediate; }
m_both_stopped() { pair; stop keyring; stop keyring_standby; }
m_primary_damaged() { pair; stop keyring immediate; tear keyring; }
m_primary_control_damaged() { pair; stop keyring; perl -e 'open(F, "+<:raw", $ARGV[0]); seek(F, 100, 0); read(F, $b, 1); seek(F, 100, 0); print F chr(ord($b) ^ 1)' $P/keyring/global/pg_control; }
m_primary_unreachable() { pair; stop keyring; echo 127.0.0.2 >/tmp/unreachable; }
m_primary_host_replaced() { pair; drop keyring; rm -f /etc/xogta/keyring/* /etc/xogta/keyring*.env; }
m_primary_host_replaced_promoted() { m_primary_host_replaced; pg_ctlcluster $PG_VERSION keyring_standby promote; sleep 1; }
m_primary_not_mounted() { pair; stop keyring; mv $P/keyring /tmp/away; }
m_failed_over() { over; }
m_failed_over_unpointed() { over; points localhost:5432; }
m_fenced() { pair; stop keyring; }
promoted() { pair; stop keyring; pg_ctlcluster $PG_VERSION keyring_standby promote; n=0; until [ "$(q 5433 'SELECT pg_is_in_recovery()')" = f ]; do sleep 0.2; done; here 5433 'INSERT INTO subject SELECT generate_series(101, 150)'; }
m_promoted() { promoted; }
m_clone_cut() { promoted; pg_dropcluster $PG_VERSION keyring 2>/dev/null; rm -rf $D/keyring $P/keyring; mkdir -p $P/keyring.cloning/base; chown -R postgres $P/keyring.cloning; pg_createcluster $PG_VERSION keyring -p 5432 >/dev/null; }
lost_power() { pair; stop keyring immediate; echo 127.0.0.2 >/tmp/unreachable; must estate promote keyring --old-primary-is-down=powered-off; rm /tmp/unreachable; here 5433 'INSERT INTO subject SELECT generate_series(101, 150)'; }
m_old_primary_back() { lost_power; start keyring; sleep 1; }
m_old_primary_back_vault_stopped() { lost_power; stop keyring_standby; start keyring; sleep 1; }
m_old_primary_back_with_rows() { pair; off_line; here 5432 'INSERT INTO subject VALUES (901)'; stop keyring immediate; echo 127.0.0.2 >/tmp/unreachable; must estate promote keyring --old-primary-is-down=powered-off; rm /tmp/unreachable; here 5433 'INSERT INTO subject SELECT generate_series(101, 150)'; start keyring; sleep 1; }
newer() { pair; stop keyring; rm -rf /tmp/older; cp -a $P/keyring /tmp/older; start keyring; sleep 1; n=0; until [ "$(q 5432 "SELECT 1 FROM pg_stat_replication WHERE sync_state = 'sync'")" = 1 ] || [ $n -gt 60 ]; do n=$((n + 1)); sleep 0.25; done; q 5432 'INSERT INTO subject SELECT generate_series(101, 200)'; until_rows 5433 200; }
# newer0: B has more log than the image, and no commit in it.
newer0() { pair; q 5432 CHECKPOINT; stop keyring; rm -rf /tmp/older; cp -a $P/keyring /tmp/older; start keyring; sleep 1; for i in 1 2 3; do q 5432 CHECKPOINT; here 5432 "SELECT pg_logical_emit_message(false, '', repeat('x', 9000))" >/dev/null; done; q 5432 CHECKPOINT; sleep 2; stop keyring_standby; }
older() { stop keyring; rm -rf $P/keyring; mv /tmp/older $P/keyring; start keyring; }
used() { here 5432 'INSERT INTO subject SELECT generate_series(301, 320)'; here 5432 'CREATE TABLE more AS SELECT generate_series(1, 20000)' >/dev/null; }
m_older_image_standby_stopped() { newer; stop keyring_standby; older; }
# Its standby is connected to it, as it is on a host some seconds after the boot.
m_older_image() { newer; older; n=0; until [ "$(q 5432 'SELECT count(*) FROM pg_stat_replication')" = 1 ] || [ $n -gt 40 ]; do n=$((n + 1)); sleep 0.5; done; }
m_older_image_unconnected() { newer; off_line; older; }
m_older_image_cut_off() { newer; stop keyring_standby; older; : >/tmp/no-promote; PROMOTE_TRIES=2 estate promote keyring; rm /tmp/no-promote; start keyring; sleep 7; }
m_older_image_standby_paused() { m_older_image; q 5433 'SELECT pg_wal_replay_pause()' >/dev/null; sleep 1; }
m_older_image_standby_target() { m_older_image; echo "recovery_target_action = 'promote'" >>$P/keyring_standby/postgresql.auto.conf; }
m_older_image_used() { newer; stop keyring_standby; older; used; }
m_older_image_log_lost() { newer; older; used; sleep 7; }
m_older_image_log_lost_stopped() { m_older_image_log_lost; stop keyring_standby; }
m_old_primary_back_vacuumed() { lost_power; start keyring; sleep 1; here 5432 'ANALYZE subject'; }
# A row that was written before the other one took over, and committed after it.
m_old_primary_goes_on() {
	pair; rm -f /tmp/taken-over; (echo 'BEGIN; INSERT INTO subject VALUES (901);'; until [ -e /tmp/taken-over ]; do sleep 0.2; done; echo 'ANALYZE subject; COMMIT;') | su postgres -c "PGOPTIONS='-c synchronous_commit=local' psql -p 5432 -d keyring -q" >/dev/null 2>&1 &
	n=0; until [ "$(q 5432 "SELECT count(*) FROM pg_stat_activity WHERE state = 'idle in transaction'")" = 1 ] || [ $n -gt 40 ]; do n=$((n + 1)); sleep 0.25; done
	pg_ctlcluster $PG_VERSION keyring_standby promote; n=0; until [ "$(q 5433 'SELECT pg_is_in_recovery()')" = f ]; do sleep 0.2; done; here 5433 'INSERT INTO subject SELECT generate_series(101, 150)'; : >/tmp/taken-over; sleep 1
}
m_old_primary_back_new_role() { lost_power; start keyring; sleep 1; here 5432 'ANALYZE subject'; here 5432 'CREATE ROLE somebody'; }
m_damaged_and_used() { pair; stop keyring; pg_ctlcluster $PG_VERSION keyring_standby promote; sleep 1; tear keyring; }
m_set_aside_cut() { pair; stop keyring_standby; mv $P/keyring_standby $P/keyring_standby.stale-20260101T000000Z; }
m_both_used() { promoted; start keyring; sleep 1; here 5432 'INSERT INTO subject SELECT generate_series(301, 320)'; }
m_promotion_cut() { pair; stop keyring; stop keyring_standby; rm $P/keyring_standby/standby.signal; start keyring; }
m_two_standbys() { pair; stop keyring; touch $P/keyring/standby.signal; start keyring; }
m_standby_log_ahead() { newer0; older; }
m_two_databases() { pair; drop keyring_standby; pg_createcluster $PG_VERSION keyring_standby -p 5433 -d $P/keyring_standby >/dev/null; touch $P/keyring_standby/standby.signal; }
m_never_opened() { pair; stop keyring; stop keyring_standby; start keyring; here 5432 'TRUNCATE subject' ; start keyring_standby; sleep 1; stop keyring immediate; tear keyring; : >/etc/xogta/opening-keyring; }

# seen: what runs, and with which rows.
seen() { for p in 5432 5433; do printf '%s ' "$(q $p 'SELECT pg_is_in_recovery()')$(rows $p)"; done; }
# serves: a write and a read as the vault's service makes them, with its own DSN and role
# over TLS. The write commits only when the standby has it.
serves() {
	how=$(sed 's/&pool_max_conns=[0-9]*//' /etc/xogta/keyring/dsn)
	[ "$(PGCONNECT_TIMEOUT=5 timeout 20 psql "$how" -qtA -v ON_ERROR_STOP=1 -c 'CREATE TABLE IF NOT EXISTS subject (id int)' \
		-c 'INSERT INTO subject VALUES (-1)' -c 'SELECT count(*) FROM subject WHERE id = -1' -c 'DELETE FROM subject WHERE id = -1' 2>>/tmp/out)" = 1 ]
}
# ended <side> <rows>: a pair in order there, with the services on it, and each row on both.
ended() {
	if [ "$1" = B ]; then p=5433 s=5432 h=127.0.0.3:5433; else p=5432 s=5433 h=localhost:5432; fi
	serves || { echo "the service's DSN does not write and read" >>/tmp/out; return 1; }
	n=0; until [ "$(rows $s)" = "$2" ] || [ $n -gt 20 ]; do n=$((n + 1)); sleep 0.25; done
	[ "$(q $p 'SELECT pg_is_in_recovery()')/$(q $s 'SELECT pg_is_in_recovery()')" = f/t ] && [ "$(rows $p)/$(rows $s)" = "$2/$2" ] &&
		[ "$(q $p "SELECT count(*) FROM pg_stat_replication WHERE sync_state = 'sync'")" = 1 ] && grep -q "@$h/" /etc/xogta/keyring/dsn
}
now() { echo "rows $(rows 5432)/$(rows 5433), in recovery $(q 5432 'SELECT pg_is_in_recovery()')/$(q 5433 'SELECT pg_is_in_recovery()'), dsn $(sed 's/.*@\([^/]*\).*/\1/' /etc/xogta/keyring/dsn 2>/dev/null)"; }
advice() { grep -a '^error:' /tmp/out | tail -n 1 | grep -o 'estate.sh [a-z-]* keyring[^,.;(]*\|estate.sh install' | head -n 1 | sed -e 's/^estate.sh //' -e 's/ or --to=.*//' -e 's/ to fail back.*//' -e 's/ *$//'; }
# In these the older primary runs beside the standby, and Postgres writes a record of its own every fifteen seconds. It
# can go over the log that the standby needs. Then it is the state older_image_log_lost, and this one is made again.
run() {
	for r_try in 1 2 3; do
		r_said=$(run_once "$@")
		case $1/$r_said in older_image/*"has lost the log"* | older_image_standby_[pt]*/*"has lost the log"* ) ;; * ) break ;; esac
		[ "$r_try" = 3 ] || echo "     $1: $5: the older primary wrote meanwhile; once more"
	done
	printf '%s\n' "$r_said"
}
run_once() { # run_once <state> <what> <V> <rows> <command> <does>
	name="$1: $5"; "m_$1"; was=$(seen); cmd="$5 keyring"; [ "$5" != install ] || cmd=install
	v=$3; if [ "$6" = switch ] && [ "${1%_damaged}" = "$1" ] && [ "${1#older}" = "$1" ]; then case $3 in A ) v=B ;; B ) v=A ;; esac; fi
	rc=0; estate $cmd || rc=$?
	case $6 in
	settle | switch )
		if [ $rc = 0 ] && ended "$v" "$4"; then case $6 in switch ) ok "$name: switches" ;; * ) ok "$name: settles" ;; esac; else bad "$name: want $6, with $4 rows and $v the primary; exit $rc, $(now)"; fi ;;
	alone )
		if [ $rc = 0 ] && [ "$(q 5433 'SELECT pg_is_in_recovery()')$(rows 5433)" = "f$4" ] && grep -q "estate.sh restore keyring" /tmp/out && [ ! -s /etc/xogta/keyring/kek ]; then ok "$name: B is the primary, and restore is next"; else bad "$name: exit $rc, $(now)"; fi ;;
	refuse | hand )
		if [ $rc = 0 ]; then bad "$name: it went through; $(now)"; return; fi
		if [ "$(seen)" != "$was" ]; then bad "$name: refused, and what ran was '$was' and is '$(seen)'"; return; fi
		# While the services use the older side, stopping them comes first.
		case $1 in older_image | older_image_[scu]* | older_image_used | old_primary_back* | both_used )
			stops=$(grep -a '^error:' /tmp/out | sed -n 's/.*First, on kr as root: \(systemctl stop [a-z -]*\)\. They use kr\/keyring, which is older than kr-sb.*/\1/p')
			[ -n "$stops" ] && $stops || { bad "$name: it does not say to stop the services first"; return; } ;;
		esac
		case $1 in older_image | older_image_unconnected | older_image_standby_target )
			cp /tmp/out /tmp/first; at_once "$(grep -a '^error:' /tmp/out | tail -n 1)" || { bad "$name: it does not say how to cut the standby off, or that does not work"; return; }
			cp /tmp/first /tmp/out ;;
		older_image_cut_off ) ! grep -a '^error:' /tmp/out | grep -q "Do that at once" || { bad "$name: it asks to cut off what is cut off"; return; } ;;
		esac
		if [ "$6" = hand ]; then
			told=$(grep -a '^error:' /tmp/out | tail -n 1)
			if estate verify; then bad "$name: verify finds nothing wrong"; return; fi
			"h_$1" "$told" && ok "$name: refuses, and what it says to do by hand helps" || { echo "$told" >>/tmp/out; bad "$name: what it says to do by hand; $(now)"; }
			return
		fi
		steps=""; for i in 1 2 3; do
			next=$(advice); [ -n "$next" ] || break; steps="$steps, $next"; rc=0; estate $next || rc=$?
			[ $rc != 0 ] || break
		done
		if { ended A "$4" || ended B "$4"; }; then ok "$name: refuses, and what is printed ends in order$steps"; else bad "$name: after$steps it is not in order: exit $rc, $(now)"; fi ;;
	esac
}
# at_once <message>: the first thing that it asks for where an older primary runs beside its standby: to cut that off. Then comes the while that a
# person needs for the rest, longer than the fifteen seconds after which the older primary writes. Before it, the test is as quick as a
# person who types at once: that much is staged, and the log can still be lost until then on a slow machine (run, above).
at_once() {
	off=$(printf '%s\n' "$1" | sed -n 's/.*On kr-sb, run: \(su postgres.*"\)  Do that at once: .*/\1/p'); [ -n "$off" ] && sh -c "$off" >>/tmp/out 2>&1 || return 1
	n=0; until [ "$(q 5433 'SELECT count(*) FROM pg_stat_wal_receiver')" = 0 ] || [ $n -gt 20 ]; do n=$((n + 1)); sleep 0.25; done; sleep 20
}
# What a person does, as the message says.
mounts() { case $1 in *"disk mounted"* ) ;; * ) return 1 ;; esac; mv /tmp/away "$P/$2"; estate rejoin keyring && ended A 100; }
h_standby_not_mounted() { mounts "$1" keyring_standby; }
h_primary_not_mounted() { mounts "$1" keyring; }
h_standby_unreachable() { case $1 in *"Bring kr-sb up"* ) ;; * ) return 1 ;; esac; rm /tmp/unreachable; estate rejoin keyring && ended A 100; }
h_primary_unreachable() {
	case $1 in *"--old-primary-is-down=powered-off"* ) ;; * ) return 1 ;; esac
	estate promote keyring --old-primary-is-down=powered-off || return 1
	[ "$(q 5433 'SELECT pg_is_in_recovery()')" = f ] && grep -q "powered-off" /work/estate-state/fence-audit.log || return 1
	rm /tmp/unreachable; estate rejoin keyring && ended B 100
}
h_primary_host_replaced() { case $1 in *"estate.sh restore keyring"* ) [ "$(rows 5433)" = 100 ] ;; * ) false ;; esac; }
h_primary_host_replaced_promoted() { h_primary_host_replaced "$1"; }
h_two_databases() { case $1 in *"two different databases"* ) [ "$(rows 5432)" = 100 ] ;; * ) false ;; esac; }
# by_hand <message> <words it has to say> <the other cluster> <its host> <V> <rows>
by_hand() {
	case $1 in *"$2"* ) ;; * ) echo "it does not say: $2" >>/tmp/out; return 1 ;; esac
	how=$(printf '%s\n' "$1" | sed -n 's/.*: \(pg_ctlcluster [0-9]* CLUSTER stop.*pg_dropcluster [0-9]* CLUSTER\)\. .*/\1/p'); [ -n "$how" ] || return 1
	sh -c "$(printf '%s' "$how" | sed "s/CLUSTER/$3/g")" >>/tmp/out 2>&1 || return 1
	kept=$(ls -d "$P/$3".kept-*) || return 1
	estate verify; grep -q "$kept.* An erasure is not complete" /tmp/out || { echo "verify does not list $kept"; return 1; }
	 next=$(grep -ao 'estate.sh [a-z-]* keyring' /tmp/out | head -n 1 | cut -d' ' -f2-)
	[ -n "$next" ] && estate $next && ended "$4" "$5" && [ -d "$kept" ]
}
h_old_primary_back_with_rows() { by_hand "$1" "1 rows in subject" keyring B 150; }
h_older_image_used() { by_hand "$1" "20 rows in subject" keyring B 200; }
h_old_primary_goes_on() { by_hand "$1" "Rows that one of them wrote before that are not counted here" keyring B 150; }
h_old_primary_back_new_role() { by_hand "$1" "none of them wrote a row of the vault" keyring B 150; }
h_damaged_and_used() { by_hand "$1" "the services use the damaged one" keyring B 100; }
h_set_aside_cut() {
	drop_it=$(printf '%s\n' "$1" | sed -n 's/.*If no disk is missing, run \(pg_dropcluster [0-9]* [a-z_]*\) on this host.*/\1/p'); [ -n "$drop_it" ] || return 1
	$drop_it >>/tmp/out 2>&1; estate rejoin keyring && ended A 100
}
h_older_image_standby_paused() {
	resume=$(printf '%s\n' "$1" | sed -n 's/.*On kr-sb, run: \(su postgres.*"\)  and then.*/\1/p'); [ -n "$resume" ] || return 1
	goes_on() {
		sh -c "$resume" >>/tmp/out 2>&1; n=0; until [ "$(q 5433 'SELECT (SELECT count(*) FROM pg_stat_wal_receiver), pg_is_wal_replay_paused()')" = "0|f" ] || [ $n -gt 20 ]; do n=$((n + 1)); sleep 0.25; done
		[ $n -le 20 ] || { echo "it is still connected to the older primary, or paused" >>/tmp/out; return 1; }
	}
	goes_on || return 1
	# When it cannot be cut off, it is not let go on either, and the command says so. Its setting is one that PostgreSQL has. That is tried now, when the
	# older primary cannot write over anything any more.
	q 5433 'SELECT pg_wal_replay_pause()' >/dev/null; echo "allow_alter_system = off" >/etc/postgresql/$PG_VERSION/keyring_standby/conf.d/99-test.conf; q 5433 'SELECT pg_reload_conf()' >/dev/null; sleep 1
	! sh -c "$resume" >>/tmp/out 2>&1 && [ "$(q 5433 'SELECT pg_is_wal_replay_paused()')" = t ] || { echo "it goes on though it was not cut off" >>/tmp/out; return 1; }
	rm /etc/postgresql/$PG_VERSION/keyring_standby/conf.d/99-test.conf; q 5433 'SELECT pg_reload_conf()' >/dev/null; sleep 1
	goes_on && estate promote keyring && ended B 200
}
h_older_image_standby_target() {
	case $1 in *"take the recovery_target settings out of keyring_standby"* ) ;; * ) return 1 ;; esac
	sed -i '/^recovery_target/d' $P/keyring_standby/postgresql.auto.conf; estate promote keyring && ended B 200
}
h_both_used() { by_hand "$1" "20 rows in subject" keyring B 150; }
h_older_image_log_lost() {
	case $1 in *"Do not stop or restart keyring_standby"* ) ;; * ) return 1 ;; esac
	dump=$(printf '%s\n' "$1" | sed -n 's/.*2\. on kr-sb: \(.*\.dump\)  Then.*/\1/p'); [ -n "$dump" ] || return 1
	sh -c "$dump" >>/tmp/out 2>&1 && [ "$(pg_restore -f - -a -t subject /root/keyring-keyring_standby.dump | grep -c '^[0-9]')" = 200 ] && [ "$(rows 5433)" = 200 ]
}
h_older_image_log_lost_stopped() { case $1 in *"Do not start keyring_standby"* ) ! up 5433 ;; * ) false ;; esac; }

fresh; save pair
must estate promote keyring; q 5433 'INSERT INTO subject SELECT generate_series(101, 150)'; until_rows 5432 150; save over
grep -v '^#' /test/pair-states.txt | while IFS='|' read -r st what v r i p j; do
	[ -n "$st" ] || continue
	set -- "$(echo $st)" "$what" "$(echo $v)" "$(echo $r)" "$(echo $i)" "$(echo $p)" "$(echo $j)"
	case " ${ONLY_STATES:-$1} " in *" $1 "* ) ;; * ) continue ;; esac
	run "$1" "$2" "$3" "$4" install "$5" </dev/null
	run "$1" "$2" "$3" "$4" promote "$6" </dev/null
	run "$1" "$2" "$3" "$4" rejoin "$7" </dev/null
done 2>&1 | tee /tmp/results
! grep -q '^FAIL' /tmp/results
