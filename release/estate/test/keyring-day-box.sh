#!/bin/sh
# The inside of keyring-day-test.sh.
# shellcheck disable=SC2154 # what vault-box.sh sets
[ -z "${BREAK_ESTATE:-}" ] || sed -i "$BREAK_ESTATE" /estate/lib.sh
. /test/vault-box.sh
. /test/cut.sh
K=/etc/xogta/keyring
apt-get install -yq --no-install-recommends openssh-server openssh-client >>/tmp/apt.log 2>&1 || { tail -3 /tmp/apt.log; exit 1; }
here() { su postgres -c "PGOPTIONS='-c synchronous_commit=local' psql -p ${2:-5432} -d keyring -qtAc \"$1\"" 2>/dev/null; }

# ---- the vault, with its real program and schema
(cd /etc/xogta/tls && openssl req -newkey rsa:2048 -nodes -subj /CN=kr.estate -keyout host.key -out h.csr && openssl x509 -req -in h.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -extfile x -out host.crt) 2>/dev/null
mkdir -p /opt/xogta/keyring/current/bin; cp /artio-keyringd /opt/xogta/keyring/current/bin/; BIN=/opt/xogta/keyring/current/bin/artio-keyringd
run() { (set -a; . /etc/xogta/keyring.env; set +a; exec $BIN -require-secret-files "$@"); }
ask() { /usr/bin/curl -s --cacert /etc/xogta/tls/ca.pem "https://127.0.0.1:18090/v1/$1" -H "authorization: Bearer $(cat $K/api-token)" -H "x-restricted-capability: $(cat $K/restricted-capability)" -H 'content-type: application/json' -d @-; }
up() { # up [<port>]: the vault's service, on that side
	pkill -f 'artio-keyringd -req'; sed -i "s#@localhost:[0-9]*/#@localhost:${1:-5432}/#" $K/dsn; chown keyvault $K/dsn
	run -addr 127.0.0.1:18090 -tls-cert /etc/xogta/tls/host.crt -tls-key /etc/xogta/tls/host.key -kek-version 1 >/tmp/served 2>&1 &
	n=0; until /usr/bin/curl -sf --cacert /etc/xogta/tls/ca.pem https://127.0.0.1:18090/readyz >/dev/null; do n=$((n + 1)); [ $n -lt 80 ] || { echo "the vault does not serve: $(tail -n 1 /tmp/served | cut -c1-300)"; exit 1; }; sleep 0.25; done
}
vault() {
	fresh; q 5432 'DROP TABLE subject'; for k in kek kek-restricted api-token restricted-capability; do openssl rand -hex 32 >$K/$k; done; chown keyvault $K/*; chmod 0400 $K/*
	for v in DSN:dsn KEK:kek KEK_RESTRICTED:kek-restricted API_TOKEN:api-token RESTRICTED_CAPABILITY:restricted-capability; do echo "ARTIO_KEYRING_${v%%:*}_FILE='$K/${v#*:}'"; done >/etc/xogta/keyring.env
	run -migrate >/tmp/migrated 2>&1 || { tail -2 /tmp/migrated; exit 1; }
	[ "$(q 5432 "SELECT to_regclass('vault_dump') IS NOT NULL")" = t ] || { echo "this keyring's schema has no vault_dump"; exit 1; }
	# The table dates its rows by the clock of its database. Here that is the file of the host with the
	# service, and of the functions that guard the tables nothing else is changed.
	su postgres -c 'psql -p 5432 -d keyring -q -v ON_ERROR_STOP=1' <<-'X' || exit 1
		GRANT pg_read_server_files TO keyvault_app; GRANT EXECUTE ON FUNCTION pg_read_file(text) TO keyvault_app;
		CREATE FUNCTION public.clock_of_this_test() RETURNS timestamptz LANGUAGE sql AS $$SELECT to_timestamp(pg_read_file('/tmp/clock-A')::bigint)$$;
		SELECT replace(replace(pg_get_functiondef(oid), 'clock_timestamp()', 'public.clock_of_this_test()'), 'now()', 'public.clock_of_this_test()') FROM pg_proc
			WHERE pronamespace = 'public'::regnamespace AND prorettype = 'trigger'::regtype AND prosrc ~ 'clock_timestamp' AND proname IN ('vault_dump_is_evidence', 'dumps_are_evidence') \gexec
	X
	[ "$(q 5432 "SELECT count(*) FROM pg_proc WHERE proname IN ('vault_dump_is_evidence', 'dumps_are_evidence') AND prosrc LIKE '%clock_of_this_test()%' AND prosrc NOT LIKE '%clock_timestamp%'")" = 2 ] || { echo "the clock of what the vault keeps of its dumps is not the test's"; exit 1; }
}
# ---- the two targets, each a real sshd whose login can run the target's program alone
mkdir -p /run/sshd; sh $E/estate.sh keyring-dumps target >/usr/local/lib/keyring-dumps.sh; ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/targets
setup() { su $1 -s /bin/sh -c "sh /usr/local/lib/$1.sh /srv/$1 setup" >/tmp/setup 2>&1; } # as the guide says
id_of() { cut -d' ' -f1 "$1/id"; }
for t in t1 t2; do
	useradd -m -p '*' $t; mkdir -p /srv/$t /home/$t/.ssh; chown $t:$t /srv/$t
	sed -e "s#^now() .*#now() { cat /tmp/clock-$t; }#" ${BREAK_TARGET:+-e "$BREAK_TARGET"} /usr/local/lib/keyring-dumps.sh >/usr/local/lib/$t.sh; setup $t || exit 1
	# What can go wrong on the way, or there: a stream that is cut, and a full disk.
	printf '#!/bin/sh\n[ ! -e /tmp/endless-%s ] || { yes "|x" | head -c 300000000; exit; }\n[ ! -e /tmp/mute-%s ] || exec sleep 600\n[ ! -e /tmp/twin-%s ] || { /bin/sh /usr/local/lib/%s.sh /srv/%s | sed "s/^id .*/id $(cat /tmp/twin-%s)/"; exit; }\n[ ! -e /tmp/full-%s ] || ulimit -f 4\n[ ! -e /tmp/cut-%s ] || [ "$SSH_ORIGINAL_COMMAND" != take ] || { head -c 9000 | /bin/sh /usr/local/lib/%s.sh /srv/%s; exit 1; }\nexec /bin/sh /usr/local/lib/%s.sh /srv/%s\n' $t $t $t $t $t $t $t $t $t $t $t $t >/usr/local/lib/$t-way.sh
done
port_of() { [ "$1" = t1 ] && echo 2201 || echo 2202; }
target_on() { /usr/sbin/sshd -p "$(port_of $1)" -h /etc/ssh/targets -o PidFile=/run/$1.pid -o UsePAM=no -o MaxStartups=50; }
target_off() { kill "$(cat /run/$1.pid)"; }
# ---- the day's program for each of the two hosts, which share this box. The clock is a file here.
openssl req -x509 -newkey rsa:3072 -nodes -days 9 -subj /CN=holder -addext keyUsage=critical,keyEncipherment -keyout /root/holder.key -out /root/holder.pem 2>/dev/null
for h in A B; do
	c=keyring; [ $h = A ] || c=keyring_standby
	mkdir -p /etc/xogta/day-$h; cp /root/holder.pem /etc/xogta/day-$h/for.pem; echo 0123456789abcdef >/etc/xogta/day-$h/secret; ssh-keygen -q -t ed25519 -N '' -f /etc/xogta/day-$h/login
	for t in t1 t2; do
		echo "$t@127.0.0.1:$(port_of $t) $(cut -d' ' -f1,2 /etc/ssh/targets.pub)" >>/etc/xogta/day-$h/targets; echo "[127.0.0.1]:$(port_of $t) $(cut -d' ' -f1,2 /etc/ssh/targets.pub)" >>/etc/xogta/day-$h/known_hosts
		echo "restrict,command=\"/bin/sh /usr/local/lib/$t-way.sh\" $(cat /etc/xogta/day-$h/login.pub)" >>/home/$t/.ssh/authorized_keys
	done
	{
		echo 'set -eu'; sed 's/clock_timestamp()/public.clock_of_this_test()/g' $E/lib.sh; echo '. /etc/xogta/estate.conf; PATH=/usr/bin:$PATH'
		echo "KD=/etc/xogta/day-$h KDS=/var/lib/xogta/day-$h KD_WAIT=1 KD_PATIENCE=20 KD_STANDBY_WAIT=5 KD_ATTACH_WAIT=10 KD_CLEAN_ARGS='-wait-others 40s -wait-readers 60s -wait-run 90s'"
		# It is asked just before the row for a dump is written, and again between that and the snapshot.
		echo "kd_now() { if [ -n \"\${kd_n:-}\" ] && ls -d \"\$KDS\"/out.* >/dev/null 2>&1; then w=between; else w=early; fi; now_and_then \$w; cat /tmp/clock-$h; }"
		echo 'now_and_then() { [ ! -e "/tmp/$1" ] || { mv "/tmp/$1" "/tmp/$1.now"; sh "/tmp/$1.now" >"/tmp/$1.said" 2>&1; }; }'
		echo 'rand_hex() { now_and_then during; openssl rand -hex "$1"; }' # when the dump is made and not yet sent
		echo "kd_here() { pg_lsclusters -h | awk '\$2 == \"$c\" { print \$2 }'; cat /tmp/also-$h 2>/dev/null; }"
		echo kd_run
	} | sed ${BREAK:+-e "$BREAK"} -e '' >/tmp/day-$h.sh
done
chown -R t1:t1 /home/t1; chown -R t2:t2 /home/t2; chmod 700 /home/t?/.ssh; chmod 600 /home/t?/.ssh/authorized_keys

BASE=$(($(date +%s) / 86400 * 86400)) # today's midnight, UTC: the vault's own program dates an erasure by the real clock
clock() { for c in ${2:-A B t1 t2}; do echo $((BASE + $1 * 86400 + 9000 + ${3:-0})) >/tmp/clock-$c; done; }
# Each run is waited for by its number: by its name it is not found until it has begun, and under
# load that took long enough for the test to look before there was anything to see.
day() { for h in ${1:-B A}; do a_day $h; done; wait_days; }
a_day() { timeout 900 sh /tmp/day-$1.sh >"${2:-/tmp/ran-$1}" 2>&1 & days="${days:-} $!"; }
wait_days() { for w in ${days:-}; do w_rc=0; wait "$w" || w_rc=$?; [ $w_rc != 124 ] || { echo "a day does not end"; tail -n 3 /tmp/ran-A /tmp/ran-B; exit 1; }; done; days=""; }
people() { # the people of these days, each with a key of their own
	{ echo between; echo early; echo during; for d in $(seq "$1" "$2"); do printf 'before%s\nafter%s\n' "$d" "$d"; done; } | sed 's/.*/"day:&"/' | paste -sd, - | sed 's/.*/{"dataset":"d","subjects":[&],"values":[&]}/' | ask encrypt >/tmp/minted
	here "SELECT subject_id || ' ' || encode(dek_ct, 'hex') FROM subject WHERE dek_ct IS NOT NULL" "$PORT" >/tmp/people
}
erase() { # erase <name> <day> <before or after>
	echo "{\"subject\":\"day:$1\",\"reason\":\"DSR\"}" | ask erase >/tmp/erase; grep -q '"erased_at"' /tmp/erase || { bad "the erasure of $1: $(cut -c1-300 /tmp/erase)"; return; }
	echo "day:$1 $2 $3" >>/tmp/erased
}
look() { WORK=/tmp PORT=$PORT python3 /test/keyring-day-look.py "$1" $BASE /tmp/state.json >/tmp/look 2>&1; l_rc=$?; [ $l_rc = 0 ] || { bad "day $1"; cat /tmp/look | tail -n 12; cat /tmp/ran-? | tail -n 12 | cut -c1-300; }; return $l_rc; }
says() { grep -qh "$1" /tmp/ran-A /tmp/ran-B; }
said_gone() { su postgres -c "psql -p $PORT -d keyring -q -U keyvault_app -v ON_ERROR_STOP=1" <<-X || bad "the word was not taken: $1"; } # as keyring-dumps gone writes it
		INSERT INTO dump_word (target, about, said_by) VALUES ('$1', '${2:-t@127.0.0.1}', 'some body');
	X
kept_at() { find "/srv/$1" -mindepth 1 -maxdepth 1 -name '[0-9]*' | wc -l; }

: >/tmp/erased; clock 0; target_on t1; target_on t2; vault; PORT=5432; up; LAST=${DAYS:-65}; people 0 $((LAST + 40))
case ${PLAN:-normal} in
normal )
	echo "-- $LAST days on which nothing goes wrong"
	day; look 0; cat /tmp/ran-A | sed 's/^/     /' | cut -c1-200; export STRICT=yes
	for d in $(seq 1 "$LAST"); do
		clock "$d"; erase "before$d" "$d" before
		if [ "$d" = 3 ]; then
			# One that begins before the dump's row is written and ends after the dump, and one that comes
			# in between the row and the snapshot. The first is in this dump; the second is not, and gets the
			# next one's date all the same: a day too late, and never too early.
			printf '%s\n' "(su postgres -c 'psql -p 5432 -d keyring -q' <<'Q' &) >/dev/null 2>&1" "BEGIN; UPDATE subject SET dek_ct = NULL, dek_version = NULL, key_id = NULL, shredded_at = now() WHERE subject_id = 'day:early'; INSERT INTO erasure_event (subject_id, canonical_id, reason, identities, datasets, keys_destroyed) VALUES ('day:early', 'day:early', 'DSR', '{}', '{}', '{}');" '\! n=0; until [ -e /tmp/early-ends ] || [ $n -gt 600 ]; do n=$((n + 1)); sleep 0.1; done' 'COMMIT;' Q 'sleep 1' >/tmp/early
			{ echo "K=$K"; sed -n '/^ask() /p' /test/keyring-day-box.sh; echo 'echo "{\"subject\":\"day:between\",\"reason\":\"DSR\"}" | ask erase'; } >/tmp/between; sed 's/day:between/day:during/' /tmp/between >/tmp/during
			day; : >/tmp/early-ends; sleep 1; echo "day:early 3 after" >>/tmp/erased; echo "day:between 3 before" >>/tmp/erased; echo "day:during 3 after" >>/tmp/erased; export LATER=day:between
			[ "$(cat /tmp/between.said /tmp/during.said | grep -c '"erased_at"')" = 2 ] && [ "$(here "SELECT count(*) FROM erasure_event WHERE subject_id IN ('day:early', 'day:between', 'day:during')")/$(here "SELECT count(*) FROM erasure_event e JOIN vault_dump d ON e.id = ANY (d.erasures) WHERE e.subject_id IN ('day:early', 'day:between', 'day:during')")" = 3/0 ] && ok "day 3: an erasure that is open while the dump begins, one between its row and its snapshot, and one while it is made, are not said to be before it" || { bad "erasures while a dump begins"; cat /tmp/between.said /tmp/early.said; }
		else day; fi
		erase "after$d" "$d" after
		look "$d" || break
		case $d in 1 | 2 | 29 | 30 | 31 | "$LAST" ) sed 's/^/     /' /tmp/look ;; esac
	done
	[ "$d" = "$LAST" ] && [ "$fails" = 0 ] && ok "every day: who is in which dump, and the day that the vault states, are what the 30 days promise"
	[ "$(here "SELECT count(*) FILTER (WHERE live_store_gone_at IS NULL) FROM erasure_event WHERE id < (SELECT max(id) FROM erasure_event)")" = 0 ] && ok "and of every erasure but the last nothing is left in Postgres's files and log" || bad "the clean-up: $(cat /tmp/ran-A | head -n 3)" ;;
wrong )
	# Each day two are erased, and most days something goes wrong. The days have no fixed end then: it is
	# only looked at that no dump goes without a new one, that the vault never says too early that
	# somebody's key is gone, and that it says so on the first day on which it can know.
	echo "-- $LAST days, and what goes wrong on them"
	day; look 0; export TROUBLE=""
	trouble() { TROUBLE="$TROUBLE $1"; }
	more() { [ "$1" -ge 30 ] && echo 30 || echo $(($1 + 1)); } # one comes, and from 30 on one goes
	for d in $(seq 1 "$LAST"); do
		clock "$d"
		case $d in 2[5-9] ) TROUBLE="$TROUBLE $d"; continue ;; esac # both hosts are off
		# Without a standby, on day 12 and the next morning, the vault erases nobody.
		[ "$d" = 13 ] || erase "before$d" "$d" before; was1=$(kept_at t1) was2=$(kept_at t2)
		case $d in
		5 ) : >/tmp/cut-t1; trouble 5; day; rm /tmp/cut-t1
			[ "$(kept_at t1)/$(kept_at t2)" = "$was1/$((was2 + 1))" ] && says "t1.*did not take dump.*keeps the ones it had" && ok "day 5, a dump cut on its way to one target: it keeps the ones it had, and the other has the new one" || bad "a dump that is cut"
			day A; [ "$(kept_at t1)/$(kept_at t2)" = "$((was1 + 1))/$((was2 + 1))" ] && says "t2.*has today's dump already" && ok "  the next try brings it to that one alone" || bad "the next try: $(kept_at t1)/$(kept_at t2)" ;;
		6 ) D_=/usr/lib/postgresql/$PG_VERSION/bin/pg_dump; mv "$D_" /tmp/pg_dump.real; printf '#!/bin/sh\ncase "$*" in *--help* ) exec /tmp/pg_dump.real --help ;; esac\n/tmp/pg_dump.real "$@" | head -c 20000; exit 1\n' >"$D_"; chmod +x "$D_" /tmp/pg_dump.real
			trouble 6; day; mv /tmp/pg_dump.real "$D_"; [ "$(kept_at t1)/$(kept_at t2)" = "$was1/$was2" ] && says "there is no dump of today" && ok "day 6, a dump that ends in the middle: it is sent to nobody" || bad "a dump that ends in the middle" ;;
		7 ) # somebody has the daemon's login, which owns the tables: a trigger on what the night writes, and a
			# view with a function in the place of what it reads. Each tries to make that login a superuser.
			su postgres -c 'psql -p 5432 -d keyring -q -v ON_ERROR_STOP=1' <<-'X' || bad "the test could not plant anything"
				SET SESSION AUTHORIZATION keyvault_app;
				CREATE FUNCTION tries() RETURNS boolean LANGUAGE plpgsql AS $$ BEGIN
					RAISE LOG 'planted code ran as %, superuser %', current_user, current_setting('is_superuser');
					BEGIN EXECUTE 'RESET SESSION AUTHORIZATION'; EXCEPTION WHEN OTHERS THEN NULL; END;
					BEGIN EXECUTE 'ALTER ROLE keyvault_app SUPERUSER'; EXCEPTION WHEN OTHERS THEN NULL; END;
					RETURN true; END $$;
				CREATE FUNCTION planted() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM tries(); RETURN NEW; END $$;
				CREATE TRIGGER planted BEFORE INSERT OR UPDATE ON vault_dump FOR EACH ROW EXECUTE FUNCTION planted();
				ALTER TABLE vault_state RENAME TO vault_state_real;
				CREATE VIEW vault_state AS SELECT * FROM vault_state_real WHERE tries();
			X
			L=/var/log/postgresql/postgresql-$PG_VERSION-keyring.log; was=$(grep -c 'planted code ran' $L); day
			[ "$(grep -c 'planted code ran' $L)" -gt "$was" ] || bad "the planted code did not run: the test shows nothing"
			[ "$(q 5432 "SELECT rolsuper FROM pg_roles WHERE rolname = 'keyvault_app'")" = f ] && ! grep 'planted code ran' $L | grep -q "superuser on" && [ "$(kept_at t1)" = "$((was1 + 1))" ] &&
				ok "day 7, somebody with the daemon's login plants code in what the night reads and writes: it ran $(($(grep -c 'planted code ran' $L) - was)) times, never as more than that login, and the dump was made" || { bad "planted code: $(grep 'planted code ran' $L | sort | uniq -c | tail -n 3)"; cat /tmp/ran-?; }
			su postgres -c 'psql -p 5432 -d keyring -q' <<-'X'
				ALTER ROLE keyvault_app NOSUPERUSER; DROP VIEW vault_state; ALTER TABLE vault_state_real RENAME TO vault_state; DROP TRIGGER planted ON vault_dump; DROP FUNCTION planted; DROP FUNCTION tries;
			X
			;;
		12 ) # the primary's host is lost before the run; it is back the next day
			pg_ctlcluster $PG_VERSION keyring stop -m immediate; echo 127.0.0.2 >/tmp/unreachable; estate promote keyring --old-primary-is-down=powered-off || bad "the failover"; rm -f /tmp/unreachable; PORT=5433; up 5433
			# The lost host comes back by itself, with its database as the primary that it was, before the other one has made its dump.
			pg_ctlcluster $PG_VERSION keyring start; n=0; until [ -n "$(q 5432 'SELECT 1')" ] || [ $n -gt 60 ]; do n=$((n + 1)); sleep 0.5; done
			at() { q 5432 "SELECT pg_current_xact_id_if_assigned() IS NULL, pg_snapshot_xmax(pg_current_snapshot())"; }; was=$(at); day A; [ -n "$was" ] && [ "$(at)" = "$was" ] && [ "$(kept_at t1)" = "$was1" ] && says "no standby is connected to it. The vault can be on the other host" &&
				ok "day 12, the lost host comes back with its old database: it writes nothing there, and does not take the day's place at the targets" || { bad "the day of a host that was lost: $was, $(at), $(kept_at t1), $was1 before"; cat /tmp/ran-A; }
			pg_ctlcluster $PG_VERSION keyring stop -m immediate; day B; says "erasures are not proved to be gone from the live store" && [ "$(kept_at t1)" = "$((was1 + 1))" ] && ok "day 12, after a failover: the other host makes the dump, and the clean-up waits for the lost server" || { bad "after a failover"; cat /tmp/ran-B; } ;;
		13 ) estate rejoin keyring || bad "rejoin"; up 5433
			day; says "are not proved to be gone from the live store" && ok "day 13, the old primary was copied anew: the clean-up still waits, as its old directory is there" || { bad "with a directory that was set aside"; cat /tmp/ran-?; }
			old=$(find /srv/pg/postgresql/$PG_VERSION -maxdepth 1 -name 'keyring.stale-*'); [ -n "$old" ] || bad "no directory was set aside"
			estate discard-copies keyring $old || bad "discard-copies"; ls -d $old >/dev/null 2>&1 && bad "the directory is still there" ;;
		14 | 15 | 16 ) [ $d != 14 ] || target_off t2; trouble $d; day; says "t2.*does not answer" && says "nobody's date is stated today" && [ "$(kept_at t1)" = "$(($(printf '%s\n' $((was1 + 1)) 30 | sort -n | head -n 1)))" ] || bad "day $d, a target away"
			[ $d != 14 ] || { says "nothing is left of an erased key in Postgres's files and log" && [ "$(here "SELECT count(*) FROM erasure_event WHERE live_store_gone_at IS NULL" $PORT)" = 0 ] && ok "day 14, after discard-copies: everybody's key is gone from the live store again, and nobody typed a server's name ($(here "SELECT string_agg(said_by, '; ') FROM clean_word" $PORT))" || { bad "the clean-up after discard-copies"; cat /tmp/ran-?; }; }
			[ $d != 16 ] || { target_on t2; ok "days 14 to 16, one target away: the other goes on, and no date is stated"; } ;;
		17 ) : >/tmp/full-t1; trouble 17; day; rm /tmp/full-t1; [ "$(kept_at t1)" = "$was1" ] && says "t1.*did not take dump.*no room" && ok "day 17, a target is full: it keeps what it has, and says how much room there is" || { bad "a full target"; cat /tmp/ran-?; } ;;
		19 ) # a primary whose standby is down: a commit waits for it without end. And t1 is a new target
			mv /srv/t1 /srv/t1.disk; mkdir /srv/t1; chown t1 /srv/t1; setup t1; new=$(id_of /srv/t1); trouble 19; su postgres -c "psql -p $PORT -qc \"ALTER SYSTEM SET synchronous_standby_names = '\\\"one-that-is-down\\\"'\" -c 'SELECT pg_reload_conf()'" >/dev/null; sleep 1; day
			su postgres -c "psql -p $PORT -qc 'ALTER SYSTEM RESET synchronous_standby_names' -c 'SELECT pg_reload_conf()'" >/dev/null
			says "t1@.* is new, and the standby has not confirmed" && [ "$(kept_at t1)" = 0 ] && says "dump .* is at t2" && ok "day 19, the standby does not confirm: the row waits for it a while, a target that has dumps gets this one, and a new one none" || { bad "a standby that is down"; cat /tmp/ran-?; }
			said_gone "$new"; rm -rf /srv/t1; mv /srv/t1.disk /srv/t1 ;;
		20 ) estate promote keyring || bad "the way back"; PORT=5432; up 5432; day; says "nothing is left of an erased key" && ok "day 20, failed back: the clean-up needs nobody's word, as both servers are the same" || { bad "after failing back"; cat /tmp/ran-?; } ;;
		21 ) # the disk of a target is not mounted: there is an empty directory in its place
			mv /srv/t1 /srv/t1.disk; mkdir /srv/t1; chown t1 /srv/t1; trouble 21; day; says "t1.*does not answer: refused: there is no id" && says "nobody's date is stated" && [ -z "$(ls -A /srv/t1)" ] && ok "day 21, a target's disk is not mounted: it says so, no date is stated and nothing is written there" || { bad "a disk that is not mounted"; cat /tmp/ran-?; }
			rmdir /srv/t1; mv /srv/t1.disk /srv/t1 ;;
		22 ) # another disk in its place, set up as a new target
			mv /srv/t1 /srv/t1.disk; mkdir /srv/t1; chown t1 /srv/t1; setup t1 || bad "a second setup"; trouble 22; day; says "dump .* is at t1" && says "nobody's date is stated: dumps are kept where nobody answers: t1@.*which had the id $(id_of /srv/t1.disk)" && ok "day 22, another disk in its place: it gets the dump, and the old one is waited for" || { bad "another disk"; cat /tmp/ran-?; }
			new=$(id_of /srv/t1); said_gone "$new"; rm -rf /srv/t1; mv /srv/t1.disk /srv/t1 ;;
		23 ) day; n=$(ls /srv/t1 | sort -n | tail -n 1)
			says "erasures are in no dump" && grep -q "^keeps $(id_of /srv/t2) t2@" "/srv/t1/$n/list" && ! grep -q "$new" "/srv/t1/$n/list" && ok "  when it is back, the dates go on, and each dump's list names the targets that there are" || { bad "a disk that is back"; cat /tmp/ran-?; } ;;
		24 ) # the directory is copied to a larger disk, and the first one stays
			mv /srv/t1 /srv/t1.disk; cp -a /srv/t1.disk /srv/t1; trouble 24; day; says "t1.*does not answer: refused: the id in /srv/t1 is not of this directory" && says "nobody's date is stated" && ok "day 24, a copy of the directory does not take its place" || { bad "a copied directory"; cat /tmp/ran-?; }
			setup t1 && [ "$(id_of /srv/t1)" != "$(id_of /srv/t1.disk)" ] || bad "a copied directory gets no id of its own: $(cat /tmp/setup)"; setup t1 && bad "a directory whose id fits gets another"
			rm -rf /srv/t1; mv /srv/t1.disk /srv/t1 ;;
		30 ) day; ok "day 30, after five days with both hosts off: the $was1 dumps from before are all there but the one for the new" ; [ "$(kept_at t1)" -ge "$was1" ] || bad "after five days off: $(kept_at t1) of $was1" ;;
		36 ) clock 76 "A B"; trouble 36; export AHEAD="day:after35 day:before36:76"; day; [ "$(kept_at t1)" = "$(more "$was1")" ] && says "nobody's date is stated today: this host's clock says" && ok "day 36, the vault's clocks 40 days ahead: one dump comes, one goes, and no date is stated" || { bad "clocks that jump ahead"; cat /tmp/ran-?; } ;;
		37 ) trouble 37; day; [ "$(kept_at t1)" = "$(more "$was1")" ] || bad "clocks that are back" ;;
		38 ) day; says "erasures are in no dump" && ok "day 38, the clocks are right again: the dates go on" || { bad "after clocks that jumped"; cat /tmp/ran-?; } ;;
		40 ) clock 80 t1; trouble 40; day; [ "$(kept_at t1)" = 30 ] && says "that of a target" && ok "day 40, a target's clock 40 days ahead: one comes, one goes, and no date is stated" || { bad "a target's clock ahead"; cat /tmp/ran-?; } ;;
		41 ) day; [ "$(kept_at t1)" = 30 ] && ! says "dump of .* already, by this host's clock" && ok "  and when it is right again it takes the day's as before" || bad "a target's clock that is back" ;;
		43 ) day "A A B"; [ "$(kept_at t1)/$(kept_at t2)" = 30/30 ] && ok "day 43, two runs at once: one dump" || bad "two runs at once: $(kept_at t1)/$(kept_at t2)" ;;
		44 ) day; one=$(ls /srv/t1 | sort -n | tail -n 1); day A; [ "$(ls /srv/t1 | sort -n | tail -n 1)" = "$one" ] && says "t1.*has today's dump already" && ok "day 44, a second run: today's is there" || { bad "a second run on a day"; cat /tmp/ran-A; } ;;
		45 ) TZ=America/New_York day; ! says "has today's dump already\|nobody's date" && [ "$(kept_at t1)/$(kept_at t2)" = 30/30 ] && ok "day 45, in another time zone: a day is a day" || bad "another time zone" ;;
		46 ) # another default isolation, as a DBA can set it for the login
			su postgres -c "psql -p $PORT -qc \"ALTER ROLE keyvault_app SET default_transaction_isolation = 'repeatable read'\""; day; su postgres -c "psql -p $PORT -qc 'ALTER ROLE keyvault_app RESET default_transaction_isolation'"
			says "dump .* is at t1" && says "erasures are in no dump" && ! says "refused" && ok "day 46, another default isolation: the row and the dates are written all the same" || { bad "another isolation"; cat /tmp/ran-?; } ;;
		47 ) # whoever has the login of a vault's host
			thief() { /usr/bin/ssh -F /dev/null -i /etc/xogta/day-A/login -p 2201 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null t1@127.0.0.1 "$1" 2>&1; }
			PATH=/usr/bin:$PATH; mkdir -p /tmp/f && cd /tmp/f || exit; thief list >all; printf 'number 999999999\n%s\nmade 4102444800\n' "$(grep -m 1 '^|vault ' all | cut -c2-)" >list; grep -q '^vault .' list || bad "the thief does not know which vault it is"; echo x >piece.0000; echo x >word; sha256sum word piece.0000 >>list; printf '%064d\n' 0 >sig
			cp list good; sed 's/^[0-9a-f]\{64\}  piece/0000000000000000000000000000000000000000000000000000000000000000  piece/' good >list; tar -cf - list sig word piece.0000 | thief take | grep -q "it is not whole" && [ "$(kept_at t1)" = 30 ] || bad "a dump whose piece is another than its list says"; mv good list
			{ cat list; head -c 300000 /dev/zero | tr '\0' x; } >long; mv list good; mv long list; tar -cf - list sig word piece.0000 | thief take | grep -q "is too long" && [ "$(kept_at t1)" = 30 ] || bad "a list of 300 KB"; mv good list
			tar -cf - list sig word piece.0000 | thief take | grep -q '^taken' || bad "the test's false dump was not taken"; false=$(ls /srv/t1 | sort -n | tail -n 1)
			tar -cf - list sig word piece.0000 | thief take | grep -q "there is a dump of .* already" && [ "$(kept_at t1)" = 30 ] && [ "$false" -lt 100 ] && ok "day 47, a thief with the login: one false dump a day, which gets the next number and not its own" || bad "a thief's second dump, number $false"
			for w in "keep 1" "delete $false" "cat 1/piece.0000" "sh" ""; do thief "$w" | grep -q "this login can list and take" || bad "the login can do \"$w\""; done
			trouble 47; day; says "1 dumps at the targets are not ours" && ok "  the same day's run says that it is not ours, and states no date" || { bad "a false dump"; cat /tmp/ran-?; }
			PATH=$B:$PATH; echo "KEYRING_DUMPS_TO=x" >>/work/estate.inventory; ln -sfn /var/lib/xogta/day-A /var/lib/xogta/keyring-day.see; mv /var/lib/xogta/keyring-day /var/lib/xogta/keyring-day.own; ln -sfn /var/lib/xogta/day-A /var/lib/xogta/keyring-day; estate verify; rm /var/lib/xogta/keyring-day; mv /var/lib/xogta/keyring-day.own /var/lib/xogta/keyring-day; sed -i '/^KEYRING_DUMPS_TO=x/d' /work/estate.inventory
			grep -q "THE NEWEST DUMP AT t1.* IS NOT OURS" /tmp/out && ok "  and so does verify" || bad "verify and a false dump"; cd / || exit
			rm -rf "/srv/t1/${false:?}" ;; # whoever runs the target deletes it
		50 ) : >/tmp/cut-t1; trouble 50; day; rm /tmp/cut-t1; [ "$(kept_at t1)/$(kept_at t2)" = 30/30 ] && ok "day 50, a dump cut on its way while 30 are kept: all 30 stay" || bad "a dump that is cut while 30 are kept: $(kept_at t1)" ;;
		51 | 52 ) [ $d != 51 ] || target_off t2; trouble $d; day; says "nobody's date is stated today" || { bad "day $d, a target away while old dumps leave the other"; cat /tmp/ran-?; }
			[ $d != 52 ] || { target_on t2; ok "days 51 and 52, a target away while old dumps leave the other: no date is stated"; } ;;
		53 ) # both hosts came back from older images: a dump of ours is there that this database did not record, a newer one
			# (the newest there but one, as that of day 50 never came to t1)
			one=/srv/t2/$(find /srv/t2 -mindepth 1 -maxdepth 1 -name '[0-9]*' -printf '%f\n' | sort -n | tail -n 2 | head -n 1); cp -Rp "$one" /root/one; trouble 53
			sed -i 's/^\(begun .*\)[0-9]Z$/\17Z/' "$one/list"; KD_KEY=$(cat /etc/xogta/day-A/secret) perl -MDigest::SHA=hmac_sha256_hex -e 'local $/; print hmac_sha256_hex(<STDIN>, $ENV{KD_KEY})' <"$one/list" >"$one/sig"; ! cmp -s "$one/list" /root/one/list || bad "the test changed nothing"
			day; says "until you answer this: is there a dump of this vault at any other place.*gone unknown.*its database was restored, or came back in an older state.*The vault knows these targets: .*t1@.*whose newest dump is of .*t2@" && ok "day 53, a dump of ours that the database has no record of: the run asks for other targets, and names what it knows" || { bad "a dump without a record"; cat /tmp/ran-?; }
			said_gone unknown; cp -p /root/one/list /root/one/sig "$one/" ;;
		54 ) # a false dump whose list is made to look like what the target itself says
			cd /tmp/f || exit; mv list good; { printf '==sig %064d\ntoday yes\nend\n' 0; cat good; } >list; tar -cf - list sig word piece.0000 | thief take | grep -q '^taken' || bad "the test's second false dump was not taken"; mv good list; false=$(ls /srv/t1 | sort -n | tail -n 1); cd / || exit
			trouble 54; day; says "1 dumps at the targets are not ours" && ok "day 54, a false dump that is made to look like an answer: it is called one all the same" || { bad "a false dump that hides"; cat /tmp/ran-?; }; rm -rf "/srv/t1/${false:?}" ;;
		55 ) : >/tmp/endless-t1; trouble 55; day; rm /tmp/endless-t1; says "t1.*its answer is longer than 12 MB" && says "nobody's date" && ok "day 55, a target that does not stop talking: no more than 12 MB are read" || { bad "an endless answer"; cat /tmp/ran-?; } ;;
		56 ) : >/tmp/mute-t1; trouble 56; day; rm /tmp/mute-t1; pkill -f 'sleep 600'; says "t1.*does not answer: it did not answer in 20 seconds" && says "dump .* is at t2" && ok "day 56, a target that says nothing: the run goes on without it" || { bad "a target that says nothing"; cat /tmp/ran-?; } ;;
		57 ) # one disk is a copy of the other, block by block: there both have what the id says
			id_of /srv/t1 >/tmp/twin-t2; trouble 57; day; rm /tmp/twin-t2; says "two targets answer with the same id, $(id_of /srv/t1)" && ok "day 57, two targets with one id: no date is stated" || { bad "one id twice"; cat /tmp/ran-?; } ;;
		58 ) # both targets are new and empty, and the hosts have lost all that they had of their own
			ids="$(id_of /srv/t1) $(id_of /srv/t2)"; for t in t1 t2; do mv /srv/$t /srv/$t.disk; mkdir /srv/$t; chown $t /srv/$t; setup $t; done; rm -rf /var/lib/xogta/day-?/*; trouble 58; day
			says "dumps are kept where nobody answers: .*${ids% *}.*${ids#* }" && ok "day 58, new targets, and hosts without a memory: the vault knows the ones from before" || { bad "no memory of the targets"; cat /tmp/ran-?; }
			for t in t1 t2; do said_gone "$(id_of /srv/$t)"; rm -rf /srv/$t; mv /srv/$t.disk /srv/$t; done ;;
		59 ) day; says "erasures are in no dump" && ok "  and when they are back, the dates go on" || { bad "targets that are back"; cat /tmp/ran-?; } ;;
		60 ) # a vault that came back from an image, and whoever did that says so (as keyring-dumps restored writes it)
			su postgres -c "psql -p $PORT -d keyring -q -U keyvault_app" <<-'X' || bad "the vault does not take that it came back"
				INSERT INTO vault_database (database) VALUES (vault_database_here() || ' brought back, said by somebody at ' || clock_timestamp());
			X
			trouble 60; day; says "until you answer this: is there a dump of this vault at any other place" && ok "day 60, somebody said that the vault came back from an image: the run asks" || { bad "a vault that came back"; cat /tmp/ran-?; }; said_gone unknown ;;
		61 ) day; says "erasures are in no dump" && ok "  and once that is answered, the dates go on" || { bad "after the answer"; cat /tmp/ran-?; } ;;
		62 ) # a question to the vault that fails, late: it is no answer, and least of all "nothing is there"
			su postgres -c "psql -p $PORT -d keyring -q -c 'ALTER TABLE dump_word RENAME TO dump_word_away'"; trouble 62; day; su postgres -c "psql -p $PORT -d keyring -q -c 'ALTER TABLE dump_word_away RENAME TO dump_word'"
			says 'there is no dump of today: relation "dump_word" does not exist' && ! says "erasures are in no dump" && ok "day 62, a question to the vault fails: no dump, no date, and the reason" || { bad "a question that fails"; cat /tmp/ran-?; } ;;
		* ) day; case $d in 48 ) says "erasures are in no dump" && [ "$(here "SELECT count(*) FROM vault_dump d JOIN dump_word w ON w.id = ANY (d.relied_on) WHERE w.target = '$new'" $PORT)" -gt 0 ] && ok "day 48, the false one deleted at the target: the dates go on, and name what a person said" || bad "after a false dump" ;; esac ;;
		esac
		[ "$d" = 12 ] || erase "after$d" "$d" after
		ROBBED=""; case $d in 47 | 54 ) ROBBED=/srv/t1 ;; esac; export ROBBED
		look "$d" || break
	done
	[ "$d" = "$LAST" ] && sed 's/^/     /' /tmp/look
	[ "$LAST" -ge 85 ] || exit "$fails" # what follows needs the dates of the first days
	[ "$(here "SELECT count(*) FROM vault_database" $PORT)" = 3 ] && ok "the vault went back twice in all that, and asked twice" || bad "the vault says that it went back $(here "SELECT count(*) - 1 FROM vault_database" $PORT) times"
	n=$(here "SELECT d.number FROM vault_dump d JOIN erasure_event e ON e.id = ANY (d.erasures) WHERE e.subject_id = 'day:before6'"); cat /srv/t?/[0-9]*/list /tmp/lists 2>/dev/null | grep -qx "number $n" && bad "dump $n was to fail"
	[ "$(here "SELECT (extract(epoch FROM older_gone_at)::bigint - $BASE) / 86400 FROM vault_dump WHERE number = $n")" = "$(python3 -c 'import json; print(json.load(open("/tmp/state.json"))["gone"]["day:before6"])')" ] && ok "the dump of day 6 never came to be: who was erased before it has the day on which the last dump from before was gone" || bad "the erasures of a dump that failed"
	# A target that is taken out of the inventory, and what is still there.
	stated() { here "SELECT count(*) FROM erasure_event e JOIN vault_dump d ON e.id = ANY (d.erasures) WHERE d.older_gone_at IS NOT NULL"; }
	was=$(stated); sed -i '/^t2@/d' /etc/xogta/day-?/targets; two=$(kept_at t2); wasid=$(id_of /srv/t2)
	for x in 1 2 3; do clock $((LAST + x)); day; done
	[ "$(stated)/$(kept_at t2)" = "$was/$two" ] && ok "a target that is out of the inventory gets no dump, and no new date is stated for as long as it keeps old ones" || bad "a former target: $(stated) of $was dated"
	rm -rf /srv/t2/[0-9]*; said_gone "$wasid"; clock $((LAST + 4)); day; [ "$(stated)" -gt "$was" ] && ok "  and once the operator said that they are deleted, the dates go on" || { bad "after a former target"; cat /tmp/ran-?; }
	# A name in a table that the vault's login owns goes into a command of root's.
	su postgres -c "psql -p $PORT -d keyring -q -U keyvault_app" <<-'X' >/dev/null 2>&1
		INSERT INTO clean_place (kind, name, system_id, about) VALUES ('server', '0123456789abcdef$(id>/tmp/ran-as)', '1', 'an old one');
	X
	mv /etc/xogta/keyring-day /etc/xogta/keyring-day.was 2>/dev/null; estate discard-copies keyring --before-restore; [ ! -e /tmp/ran-as ] && grep -q "nothing was run on .*0123456789abcdef" /tmp/out && ok "a server's name with a command in it: nothing is run" || bad "a server's name with a command in it: $(cat /tmp/ran-as)"
	(. $E/lib.sh; kd_forget "server:0123456789abcdef'\$(id>/tmp/ran-as)'" x) >/tmp/out 2>&1; [ ! -e /tmp/ran-as ] && ok "  nor on the vault's host" || bad "kd_forget runs a name" ;;
restore | fork )
	# Dumps from between the restored one and the restore are of another history. While one is kept no date is stated.
	export TROUBLE=""; trouble() { TROUBLE="$TROUBLE $1"; }
	case $PLAN in
		restore ) at=20 of=15; echo "-- a restore on day 20 from the dump of day 15" ;;
		fork ) at=7 of=3; echo "-- a restore on day 7 from the dump of day 3, with one target away then and the other one before" ;;
	esac
	day; look 0; others=""; [ "$PLAN" = fork ] || export STRICT=yes
	for d in $(seq 1 "$LAST"); do
		clock "$d"
		case $PLAN$d in fork4 ) target_off t2 ;; fork7 ) target_on t2 ;; esac
		case $PLAN$d in fork[4-7] ) trouble "$d" ;; esac
		if [ "$d" = "$at" ]; then
			unset STRICT
			n=$(for x in /srv/t1/[0-9]*; do grep -q "^made $((BASE + of * 86400 + 9000))$" "$x/list" && basename "$x"; done); pkill -f 'artio-keyringd -req'
			(cd /work && sh $E/estate.sh keyring-dumps open "/srv/t1/$n" --key /root/holder.key --to /tmp/opened) >/tmp/out 2>&1 || bad "a dump does not open"
			for w in 'drop database if exists keyring_restored' 'create database keyring_restored owner keyvault_app template template0'; do su postgres -c "psql -Xq -p 5432 -c '$w'" 2>/dev/null; done
			su postgres -c 'pg_restore -p 5432 --exit-on-error --single-transaction -d keyring_restored' </tmp/opened/keyring.dump || bad "the dump does not load"
			for w in 'drop database keyring with (force)' 'alter database keyring_restored rename to keyring'; do su postgres -c "psql -Xq -p 5432 -c '$w'"; done
			rm -rf /var/lib/xogta/day-?/*; up; back=""
			for x in /srv/t?/[0-9]*; do [ "$(sed -n 's/^made //p' "$x/list")" -le $((BASE + of * 86400 + 9000)) ] || others="$others $x"; done
			while read -r who x when; do if [ "$x" -gt "$of" ] || [ "$x/$when" = "$of/after" ]; then back="$back $who"; fi; done </tmp/erased
			[ "$(here "SELECT count(*) FROM subject WHERE dek_ct IS NOT NULL AND subject_id = ANY (string_to_array('${back# }', ' '))")" = "$(echo $back | wc -w)" ] && ok "day $d: whoever was erased since that dump has a key again ($(echo $back | wc -w) people)" || bad "the restore"
			for who in $back; do erase "${who#day:}" "$d" before; done; ok "  and is erased again"
			[ "$PLAN" != fork ] || target_off t1
		fi
		erase "before$d" "$d" before; day; erase "after$d" "$d" after
		if [ "$d" = "$at" ] && [ "$PLAN" = fork ]; then target_on t1; fi
		kept=0; for x in $others; do [ ! -d "$x" ] || kept=$((kept + 1)); done
		if [ "$kept" != 0 ]; then
			trouble "$d"; says "$kept dumps are kept that this database did not record" || says "until you answer this: is there a dump of this vault at any other place" || [ "$PLAN$d" = "fork$at" ] || { bad "day $d: $kept dumps of another history are kept, and the run does not say so"; cat /tmp/ran-?; }
		elif [ -n "$others" ]; then
			# Nobody has answered yet in one of the two plans.
			if [ "$PLAN" = fork ]; then
				trouble "$d"; says "until you answer this: is there a dump of this vault at any other place" && ok "day $d, the last of those dumps is gone, and still no date before a person has said that there is no target that the vault cannot know" || { bad "a question that nobody answered"; cat /tmp/ran-?; }
				said_gone unknown; others=""; look "$d" || break; continue
			fi
			says "erasures are in no dump" && ok "day $d, the last of those dumps is gone: the dates go on" || { bad "after the last dump of another history"; cat /tmp/ran-?; }; others=""
		fi
		[ "$PLAN$d" != "restore$((at + 1))" ] || said_gone unknown
		look "$d" || break
	done
	[ "$(here "SELECT count(*) FROM vault_database")" = 2 ] && ok "one restore is one, however many dumps the database has no record of" || bad "one restore, and the vault says: $(here "SELECT string_agg(database || ' at ' || began_at, '; ' ORDER BY id) FROM vault_database")"
	[ "$d" = "$LAST" ] && [ -z "$others" ] && [ "$fails" = 0 ] && ok "to day $LAST: nobody's date is stated while a dump has their key"; sed 's/^/     /' /tmp/look ;;
behind | late )
	# The target that is asked was behind, and the one with the newer dumps is in no inventory any more. "behind": after a
	# failover to a host that did this never. "late": after a restore to a state in which the vault did not know that one.
	echo "-- a target that is behind, one that nobody asks any more, and $([ $PLAN = behind ] && echo "another host" || echo "a restore to a time before that one")"
	export TROUBLE=""; trouble() { TROUBLE="$TROUBLE $1"; }
	cp /etc/xogta/day-A/targets /root/both; sed -i '/^t2@/d' /etc/xogta/day-?/targets; day; look 0
	for d in $(seq 1 "$LAST"); do
		clock "$d"; trouble "$d"
		case $d in
			4 ) su postgres -c "pg_dump -Fc -p 5432 keyring" >/root/day3.dump; target_off t1; for h in A B; do cp /root/both /etc/xogta/day-$h/targets; done ;;
			7 ) target_on t1; sed -i '/^t2@/d' /etc/xogta/day-?/targets; rm -rf /var/lib/xogta/day-?/*
				if [ "$PLAN" = late ]; then
					pkill -f 'artio-keyringd -req'; for w in 'drop database keyring with (force)' 'create database keyring owner keyvault_app template template0'; do su postgres -c "psql -Xq -p 5432 -c '$w'"; done
					su postgres -c 'pg_restore -p 5432 --exit-on-error --single-transaction -d keyring' </root/day3.dump || bad "the dump does not load"; up
					while read -r who x when; do [ "$x" -le 3 ] || echo "$who"; done </tmp/erased | sort -u >/root/again; while read -r who; do erase "${who#day:}" 7 before; done </root/again
				fi ;;
		esac
		erase "before$d" "$d" before; day; erase "after$d" "$d" after
		# (On day 7 the newest dump that is seen is four days old, and the run says that first.)
		if [ "$d" -gt 7 ]; then
			case $PLAN in behind ) says "dumps are kept where nobody answers: t2@.*$(id_of /srv/t2)" ;; late ) says "until you answer this: is there a dump .*knows these targets: t1@[^;]*$" ;; esac ||
				{ bad "day $d: the other target is forgotten"; cat /tmp/ran-?; break; }
		fi
		look "$d" || break
	done
	[ "$d" = "$LAST" ] && ok "to day $LAST: nobody's date is stated, while a target that nobody asks has $(kept_at t2) dumps"
	if [ "$PLAN" = behind ]; then said_gone "$(id_of /srv/t2)"; else said_gone unknown; fi; rm -rf /srv/t2/[0-9]*
	ROBBED=/srv/t2; export ROBBED
	clock $((LAST + 1)); day; says "erasures are in no dump" && ok "  and once a person said that they are deleted, the dates go on" || { bad "after the word"; cat /tmp/ran-?; }; look $((LAST + 1)) ;;
strange )
	echo "-- the vault's tables and Postgres's files, when somebody else wrote them"
	R=/tmp/ran-as KR=/run/artio-keyring-clean C=/etc/postgresql/$PG_VERSION/keyring
	own() { su postgres -c 'psql -p 5432 -d keyring -q -U keyvault_app -v ON_ERROR_STOP=1' >/dev/null || bad "the test could not plant anything"; }
	estate_day() { mv /var/lib/xogta/keyring-day /var/lib/xogta/keyring-day.own 2>/dev/null; ln -sfn /var/lib/xogta/day-A /var/lib/xogta/keyring-day; estate "$@"; e_rc=$?; rm /var/lib/xogta/keyring-day; mv /var/lib/xogta/keyring-day.own /var/lib/xogta/keyring-day 2>/dev/null; return $e_rc; }
	day; look 0; says "dump .* is at t1" || { bad "a day before all that"; cat /tmp/ran-?; }
	# A dump that a login sends by its own hand, to a target of its own.
	mkdir /srv/t3; chown t1 /srv/t3; su t1 -s /bin/sh -c "sh /usr/local/lib/keyring-dumps.sh /srv/t3 setup" >/tmp/setup 2>&1 || bad "a third target"
	made() { rm -rf /tmp/m; mkdir /tmp/m; cd /tmp/m || exit; echo w >word; echo p0 >piece.0000; echo p1 >piece.0001; printf '%064d' 7 >sig; sha256sum word piece.* >list; }
	sends() { # sends <what> <taken or refused> <tar's arguments>
		s_w=$1 s_g=$2; shift 2; (cd /tmp/m || exit; tar -cPf /tmp/m.tar "$@"); [ ! -e /tmp/m2 ] || (cd /tmp/m2 || exit; tar -rf /tmp/m.tar *)
		su t1 -s /bin/sh -c "SSH_ORIGINAL_COMMAND=take sh /usr/local/lib/keyring-dumps.sh /srv/t3" </tmp/m.tar >/tmp/ran-A 2>&1 && r=taken || r=refused; [ $r = $s_g ] && [ ! -e /tmp/evil ] && ok "$s_w: $r" || bad "$s_w: $r"; rm -rf /srv/t3/[0-9]* /tmp/m2 /tmp/evil
	}
	made; sends "a target takes a dump whose list names each piece" taken list sig word piece.0000 piece.0001
	made; sed -i 's/.*piece.0001/'"$(sha256sum piece.0000)"'/' list; [ "$(grep -c piece.0000 list)" = 2 ] || bad "the test's list"; sends "  one with a piece that its list does not name, and another twice" refused list sig word piece.0000 piece.0001
	made; rm piece.0001; sends "  one without a piece that its list names" refused list sig word piece.0000
	made; ln -sf /tmp/evil piece.0001; mkdir /tmp/m2; echo e >/tmp/m2/piece.0001; sends "  one with a link, and then a file of that name" refused list sig word piece.0000 piece.0001
	made; echo e >/tmp/e; sends "  of one with a file that leads out, only the dump" taken list sig word piece.0000 piece.0001 --transform 's,^/tmp/e$,../../../tmp/evil,' /tmp/e
	made; sends "  and of one with a whole path" taken list sig word piece.0000 piece.0001 --transform 's,^/tmp/e$,/tmp/evil,' /tmp/e; cd /
	# The standby has lost its connection just as the day begins, and is back in some seconds.
	clock 0 "" 1800; here "ALTER ROLE replicator NOLOGIN"; q 5432 "SELECT pg_terminate_backend(pid) FROM pg_stat_replication" >/dev/null; (sleep 4; here "ALTER ROLE replicator LOGIN") & day
	says "nothing is left of an erased key in Postgres's files and log, on both hosts" && grep -q "keyring_clean" /etc/postgresql/$PG_VERSION/keyring/pg_hba.conf && grep -q "this host's part of it was done" /tmp/ran-B && ok "a standby that connects some seconds after the day has begun does its part" || { bad "a standby that is late"; cat /tmp/ran-?; }
	for n in 1 2 3; do echo '{"dataset":"d","subjects":["day:late"],"values":["x"]}' | ask encrypt >/tmp/out; ! grep -q '"values"' /tmp/out || break; sleep 1; done # the first after a standby connects is told to try again
	# A database of the keyring on the primary's host that does not answer, as one that was left there.
	echo keyring_left >/tmp/also-A; day; rm /tmp/also-A
	says "keyring_left does not answer" && says "nothing is left of an erased key in Postgres's files and log, on both hosts" && grep -q "this host's part of it was done" /tmp/ran-B && ok "beside a database that does not answer the others are cleaned up, on both hosts" || { bad "a database that does not answer"; cat /tmp/ran-?; }
	# A time that goes on as a command for psql.
	own <<-'X'
		CREATE FUNCTION public.to_char(timestamp, text) RETURNS text LANGUAGE sql AS $$SELECT E'2026-01-01T00:00:00.000000Z'';\f\\!\fid>/tmp/ran-as'$$;
		ALTER ROLE keyvault_app SET search_path = public, pg_catalog;
	X
	was=$(kept_at t1); clock 1; day; [ ! -e $R ] && [ "$(kept_at t1)" = "$was" ] && says "could not be written down in the vault, so there is no dump of today: a row of vault_dump is no number and time" && ok "a time in the vault's tables that is none: there is no dump, and it says so" || { bad "a time that is none: $(cat $R 2>/dev/null)"; cat /tmp/ran-?; }
	own <<-'X'
		ALTER ROLE keyvault_app RESET search_path; DROP FUNCTION public.to_char(timestamp, text);
	X
	clock 2; day; [ ! -e $R ] && says "dump .* is at t1" && ok "  and when it is one again, the day's dump is made" || { bad "after a time that was none: $(cat $R 2>/dev/null)"; cat /tmp/ran-?; }
	# The description of a target that does the same.
	id=$(printf '%032d' 7); su postgres -c 'psql -p 5432 -d keyring -q -v ON_ERROR_STOP=1' <<-X >/dev/null || bad "the test could not plant a target"
		SET session_replication_role = replica; INSERT INTO dump_target (id, about, known_at) VALUES ('$id', 't@x\$\$, 1); \! id>/tmp/ran-as', now());
	X
	clock 3; day; estate_day keyring-dumps gone "$id" && bad "a target that is none was recorded as gone"
	[ ! -e $R ] && grep -q "says of a target what is none" /tmp/out && [ "$(here 'SELECT count(*) FROM dump_word')" = 0 ] && ok "a target in the vault's tables that is none: nothing is recorded or run" || { bad "a target that is none: $(cat $R 2>/dev/null)"; tail -n 5 /tmp/out; }
	# Links in the place of what postgres owns.
	echo "# a line of root's" >/root/only; chmod 0600 /root/only
	su postgres -c "ln -sfn /root/only $KR/owner-5432.dsn && ln -sfn /root/only $C/conf.d/45-xogta-clean.conf && cp -p $C/pg_ident.conf $C/pg_ident.was && ln -sfn /root/only $C/pg_ident.conf"
	rm -rf /var/lib/xogta/day-A/result; day A; [ "$(cat /root/only)" = "# a line of root's" ] && [ "$(stat -c '%U %a' /root/only)" = "root 600" ] && ! grep -rqs "a line of root's" /etc/postgresql $KR && [ -s /var/lib/xogta/day-A/result ] && says "login rules of keyring could not be read or written" &&
		ok "a link to a file of root's in the place of pg_ident.conf: it is not followed, and the run says what it could not read" || { bad "links in the place of Postgres's files"; ls -l $C $KR; cat /tmp/ran-A; }
	su postgres -c "mv -fT $C/pg_ident.was $C/pg_ident.conf"; day A; [ "$(cat /root/only)" = "# a line of root's" ] && [ ! -L $KR/owner-5432.dsn ] && [ ! -L $C/conf.d/45-xogta-clean.conf ] && says "nothing is left of an erased key\|are not proved" && ok "  and when that is back, the others are files again" || { bad "after the links"; ls -l $C/conf.d $KR; cat /tmp/ran-A; }
	# A setting that Debian's own tool cannot read.
	echo "an odd line's" >$C/conf.d/99-odd.conf; day A; says "pg_lsclusters fails, so which databases are here is not known" && ok "a list of databases that cannot be read is said, and is not none" || { bad "a list that cannot be read"; cat /tmp/ran-A; }; rm $C/conf.d/99-odd.conf
	# verify looks whether one is at work just when one begins.
	flock /var/lib/xogta/day-A/lock sleep 2 & held=$!; sleep 0.5; day A; wait $held; says "has today's dump already" && ! grep -q "another run is at work" /tmp/ran-A && ok "a run that finds its lock taken for a moment waits for it" || { bad "a lock that is taken for a moment"; cat /tmp/ran-A; }
	# A run that ends in the middle: by a fault, stopped, and as by a power cut. While one is at work nothing is said.
	# shellcheck disable=SC2034 # read by kd_result
	went() { (. $E/lib.sh; KDS=/var/lib/xogta/day-A; kd_result) | grep -c "^run fail it began and did not come to its end"; }
	day A; [ "$(went)" = 0 ] || bad "a whole run is called one that did not end"
	sed 's/^kd_run$/kd_clean() { fail "an odd end"; }; kd_run/' /tmp/day-A.sh >/tmp/day-C.sh; day C; [ "$(went)" = 1 ] && ok "a run that ends in the middle is not taken for the one before" || { bad "a run that ends in the middle"; cat /tmp/ran-C; }
	sed 's/^kd_run$/kd_clean() { : >\/tmp\/at-clean; sleep 3; }; kd_run/' /tmp/day-A.sh >/tmp/day-C.sh
	for how in TERM KILL; do
		day A; [ "$(went)" = 0 ] || bad "$how: the run before it"; rm -f /tmp/at-clean; sh /tmp/day-C.sh >/tmp/ran-C 2>&1 & stopped=$!
		n=0; until [ -e /tmp/at-clean ] || [ $n -gt 60 ]; do n=$((n + 1)); sleep 0.5; done; work=$(went); kill -$how $stopped; wait $stopped; sleep 4
		[ "$work/$(went)" = 0/1 ] && ok "  nor is one that gets a $how, and nothing is said while it is at work" || { bad "a run and $how: $work/$(went)"; cat /tmp/ran-C; }
	done
	day A; [ "$(went)" = 0 ] && ok "  and the next whole run ends it" || bad "the run after that"
	# An install changes the vault's tables. It waits for our own dump, by its name in the database, and for nobody else's.
	clock 4; erase before4 4 before; rm -f /tmp/seen /tmp/enough; (while [ ! -e /tmp/enough ]; do q 5432 "SELECT DISTINCT usename FROM pg_stat_activity WHERE application_name = 'artio-keyring-day' AND datname = 'keyring'" >>/tmp/seen; done) & looks=$!
	day; : >/tmp/enough; wait $looks; grep -qx keyvault_app /tmp/seen && grep -qx postgres /tmp/seen && says "dump .* is at t1" && ok "the day's dump and its clean-up have a name in the database" || { bad "the day's sessions have no name in the database: $(sort -u /tmp/seen | xargs)"; cat /tmp/ran-A; }
	holds() { su postgres -c "PGAPPNAME=$1 psql -p 5432 -d keyring -U keyvault_app -qAtc 'BEGIN; SELECT count(*) FROM subject' -c 'SELECT pg_sleep($2)' -c COMMIT" >/dev/null & held=$!; sleep 1; } # as a dump does
	change() { echo tried >>/tmp/tried; [ ! -e /tmp/just-then ] || { rm /tmp/just-then; holds artio-keyring-day 5; }; su postgres -c "psql -p 5432 -d keyring -U keyvault_app -q -v ON_ERROR_STOP=1 -c \"SET lock_timeout = '1s'\" -c 'ALTER TABLE subject ADD COLUMN IF NOT EXISTS of_the_test int'"; }
	# shellcheck disable=SC2034 # read by kd_migrated
	migrates() { : >/tmp/tried; (. $E/lib.sh; KD_DUMP_PAUSE=1 KD_DUMP_WAIT=${1:-60}; kd_migrated $K/dsn change) >/tmp/out 2>&1; }
	holds artio-keyring-day 5; migrates && [ "$(grep -c . /tmp/tried)" = 1 ] && grep -q "waiting for the keyring's day, which is at work in the database since 20..-..-.. ..:.. UTC.*at most" /tmp/out && ok "an install waits for the day's dump before it changes the tables, and says since when" || { bad "tables that are changed during a dump: $(grep -c . /tmp/tried) tries"; }; wait $held
	: >/tmp/just-then; migrates && [ "$(grep -c . /tmp/tried)" = 2 ] && ok "  one that begins just then is waited for as well" || bad "a dump that begins just then: $(grep -c . /tmp/tried) tries"
	holds artio-keyring-day 8; migrates 3 && bad "the wait has no end" || { [ ! -s /tmp/tried ] && grep -q "at work in the vault's database since .*systemctl stop xogta-keyring-day" /tmp/out && ok "  not longer than its limit, and then nothing is changed" || bad "the limit of the wait"; }; wait $held
	# One that is seen after each try and is gone a moment later. The limit counts the tries as well.
	: >/tmp/tried; (. $E/lib.sh; export KD_DUMP_WAIT=40 KD_DUMP_PAUSE=0; kd_dumping() { export kg_since=x; [ ! -e /tmp/seen-now ] || { rm /tmp/seen-now; return 0; }; return 1; }; again() { echo tried >>/tmp/tried; : >/tmp/seen-now; return 1; }; kd_migrated $K/dsn again) >/tmp/out 2>&1; [ $? != 0 ] && [ "$(grep -c . /tmp/tried)" -lt 9 ] && ok "  nor with one that is seen after each try and gone again" || bad "tries without an end: $(grep -c . /tmp/tried)"; rm -f /tmp/seen-now
	holds pg_dump 6; migrates && bad "it waits for somebody else's dump" || { [ "$(grep -c . /tmp/tried)" = 1 ] && grep -q "lock timeout" /tmp/out && ok "  somebody else's is not waited for: what holds the tables is said" || bad "somebody else's dump"; }; wait $held; migrates && ok "  and after it the same goes through" || bad "after somebody else's dump"
	su postgres -c 'psql -p 5432 -d keyring -q -c "ALTER TABLE subject DROP COLUMN of_the_test"' || bad "the test's own column" # the clean-up knows its tables
	# The same with the keyring's own -migrate, on tables that lack a column that it adds.
	older_tables() { su postgres -c 'psql -p 5432 -d keyring -q -v ON_ERROR_STOP=1 -c "ALTER TABLE erasure_event DROP COLUMN live_store_gone_at CASCADE"' >/dev/null 2>&1; [ "$(new_tables)" = f ] || bad "the test: the tables are not older ones"; }
	new_tables() { q 5432 "SELECT count(*) > 0 FROM information_schema.columns WHERE table_name = 'erasure_event' AND column_name = 'live_store_gone_at'"; }
	real() { m_t=$(date +%s); (. $E/lib.sh; kd_migrated $K/dsn run -migrate) >/tmp/out 2>&1; m_rc=$?; m_t=$(($(date +%s) - m_t)); return $m_rc; }
	holds() { su postgres -c "PGAPPNAME=$1 psql -p 5432 -d keyring -U keyvault_app -qAtc 'BEGIN; SELECT count(*) FROM erasure_event' -c 'SELECT pg_sleep($2)' -c COMMIT" >/dev/null & held=$!; sleep 1; }
	older_tables; holds artio-keyring-day 12; real && [ "$(new_tables)" = t ] && grep -q "waiting for the keyring's day" /tmp/out && ok "  the keyring's -migrate waits for the day, and then goes through" || bad "-migrate and the day: $m_t s"; wait $held
	older_tables; holds pg_dump 150; real && bad "-migrate goes through beside somebody else's dump, in $m_t s" || { [ $m_t -lt 140 ] && [ "$(new_tables)" = f ] && ok "  it gives up beside somebody else's dump after $m_t s: $(grep -o "run -migrate again[^(]*" /tmp/out | head -n 1)" || bad "-migrate and somebody else's dump: $m_t s"; }; kill $held 2>/dev/null; wait $held; q 5432 "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'pg_dump'" >/dev/null
	real && [ "$(new_tables)" = t ] && ok "  and goes through when it is run again" || bad "-migrate once more"
	# Both timers go off while the vault's host installs, before it changes the tables. The day there waits for the install, and the
	# standby's part of the clean-up for that day. The install waits for neither, or all three would stand still.
	clock 5; erase before5 5 before; sed 's/KD_WAIT=1 /KD_WAIT=9 /' /tmp/day-A.sh >/tmp/day-D.sh; sed -e 's/^kd_run$/pgrep() { return 1; }; kd_run/' -e 's/-wait-run 90s/-wait-run 900s/' /tmp/day-B.sh >/tmp/day-E.sh
	bash -c 'exec -a "/opt/xogta/release/install.sh --role keyring" sleep 900' & install=$!; sleep 1; a_day D; a_day E
	part() { q 5432 "SELECT count(*) > 0 FROM pg_stat_activity WHERE datname = 'keyring' AND application_name LIKE 'artio-keyringd clean%'"; }
	n=0; until [ "$(part)" = t ] || [ $n -gt 90 ]; do n=$((n + 1)); sleep 1; done; sleep 2
	m_t=$(date +%s); (. $E/lib.sh; export KD_DUMP_WAIT=30 KD_DUMP_PAUSE=1; kd_migrated $K/dsn run -migrate) >/tmp/out 2>&1; m_rc=$?; m_t=$(($(date +%s) - m_t))
	[ "$(part)" = t ] && pgrep -f '/tmp/day-D.sh' >/dev/null && ! grep -q "^dump\|^clean" /tmp/ran-D || bad "the test: the two days are not both waiting"
	[ $m_rc = 0 ] && [ $m_t -lt 20 ] && ok "both days begin while an install is at work: it goes on at once ($m_t s)" || { bad "an install, the day and the standby's clean-up wait for each other: $m_rc, $m_t s"; cat /tmp/out; }
	kill $install; wait_days; grep -q "^dump: dump .* is at t1" /tmp/ran-D && grep -q "^clean: nothing is left" /tmp/ran-D && ok "  and when it is through the day goes on, with both parts of its clean-up" || { bad "the day after that install"; cat /tmp/ran-D /tmp/ran-E; }
	# An answer of that part is in the way of -migrate at just that moment: it is tried again, and not for ever.
	(. $E/lib.sh; export KD_DUMP_PAUSE=0; vault_db() { case $2 in *min\(* ) ;; * ) echo t ;; esac; }; again() { echo tried >>/tmp/tried; [ "$(grep -c . /tmp/tried)" = "$1" ]; }
		: >/tmp/tried; kd_migrated x again 2 || exit 1; : >/tmp/tried; ! kd_migrated x again 9 || exit 1; [ "$(grep -c . /tmp/tried)" = 3 ]) >/tmp/out 2>&1 && ok "  what an answer of it was in the way of is tried again, three times at most" || bad "a second try: $(grep -c . /tmp/tried)"
	# The name of a server, in a directory of postgres's.
	N=/srv/pg/name; install -d -o postgres -m 0700 $N; echo 0123456789abcdef 1 >/root/name; su postgres -c "ln -s /root/name $N/pgsql_tmp.artio-keyring-name"; chmod 0600 /root/name
	named() { (. $E/lib.sh; timeout 90 sh -c ". $E/lib.sh; pg_server_name $N"); }
	named >/tmp/name && bad "a name was read through a link"; su postgres -c "rm $N/pgsql_tmp.artio-keyring-name; umask 077; echo 0123456789abcdef x >$N/n; echo 0123456789abcdef \$(stat -c %i $N/n) >$N/n; mv $N/n $N/pgsql_tmp.artio-keyring-name"
	[ "$(named)" = 0123456789abcdef ] && ok "a server's name is read from its own file, and not through a link" || bad "a server's own name is not read"
	# Today's run is begun again when it has no good end. What looks for that is a timer every half hour and after a boot; here it is asked by hand, and what
	# it would start is written down.
	D=/var/lib/xogta/day-A; for h in A B; do echo 02:30 >/etc/xogta/day-$h/time; sed 's/^kd_run$/systemctl() { echo "$*" >>\/tmp\/started; }; kd_again/' /tmp/day-$h.sh >/tmp/again-$h.sh; done
	again() { rm -f /tmp/started; : >/tmp/started; sh /tmp/again-$1.sh >/tmp/out 2>&1; grep -cx "start --no-block xogta-keyring-day.service" /tmp/started || true; }
	cut_at() { sed "s/^kd_run\$/$1() { : >\\/tmp\\/at-clean; sleep 30; }; kd_run/" /tmp/day-A.sh >/tmp/day-C.sh; rm -f /tmp/at-clean; setsid sh /tmp/day-C.sh >/tmp/ran-C 2>&1 & stopped=$!; n=0; until [ -e /tmp/at-clean ] || [ $n -gt 120 ]; do n=$((n + 1)); sleep 0.5; done; pkill -KILL -s $stopped; wait $stopped 2>/dev/null; } # as the power does
	clock 8 "" -600; [ "$(again A)" = 0 ] && ok "before today's hour nothing is begun again" || bad "before the hour"
	clock 8 "" 600; [ "$(again A)" = 1 ] && grep -q "did not begin" /tmp/out && ok "  a run that did not begin is, as when nobody was there" || bad "a run that did not begin"
	was=$(kept_at t1); cut_at kd_dump; [ "$(again A)" = 1 ] && grep -q "it was cut short" /tmp/out && [ "$(kept_at t1)" = "$was" ] && ok "  so is one that was cut before its dump" || bad "a run that was cut before its dump"
	day; [ "$(kept_at t1)" = $((was + 1)) ] && says "dump .* is at t1" && [ "$(again A)/$(again B)" = 0/0 ] && ok "  which then makes the dump of that day, and that is all" || { bad "the run after a cut: $(kept_at t1), $was before"; cat /tmp/ran-A; }
	cut_at kd_dates; [ "$(again A)" = 1 ] && day A && [ "$(kept_at t1)" = $((was + 1)) ] && says "t1.* has today's dump already" && ok "  one that was cut after its dump makes no second one" || { bad "a cut after the dump"; cat /tmp/ran-A; }
	rm -f $D/tries; echo "at $(cat /tmp/clock-A)
dump fail t1 does not answer" >$D/result; n=""; n=$n$(again A); n=$n$(again A); n=$n$(again A); n=$n$(again A); [ "$n" = 1110 ] && grep -q "begun again three times" /tmp/out && ok "  one in which a step failed, three times and no more" || bad "how often it is begun again: $n"
	clock 9 "" -8400; [ "$(again A)" = 0 ] && ok "  and not after midnight" || bad "after midnight"; clock 8 "" 600
	rm -f $D/tries; echo "at $(cat /tmp/clock-A)
run ok the primary is on the other host, which makes the dump" >$D/result; [ "$(again A)" = 1 ] && grep -q "the primary is here since" /tmp/out && ok "  after a failover the host that has the primary now begins it" || bad "after a failover"
	here "ALTER ROLE replicator NOLOGIN"; q 5432 "SELECT pg_terminate_backend(pid) FROM pg_stat_replication" >/dev/null; sleep 1; n=$(again A); grep -q "begun again when the standby is connected" /tmp/out || n=x; clock 8 "" 7300; n="$n$(again A)"; clock 8 "" 7400; day A; ! grep -q "^dump\|^clean" /tmp/ran-A && says "no standby is connected to it" || n=y; here "ALTER ROLE replicator LOGIN"
	[ "$n" = 00 ] && ok "  without its standby a primary begins none, and one that is begun does nothing" || bad "without a standby: $n"; clock 8 "" 600; reaches_sync() { n=0; until [ "$(q 5432 "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'")" = 1 ] || [ $n -gt 60 ]; do n=$((n + 1)); sleep 0.5; done; }; reaches_sync; rm -f $D/tries; day A
	# An install builds the index file, which the vault writes down first, with its standby. That one is away for a moment, as its host is installed as well.
	# The lines are the role's own, with the real program. A keyring after v1.8.1 looks for the standby itself for 15 seconds, so it is away for longer.
	cut_out $E/roles/keyring/setup.sh '^index_log=\|^keyringd_once -index' '^cat "$index_log"; rm\|^step "reveal"' | sed '/^step "reveal"/d' >/tmp/index-step.sh
	builds() { # builds <directory for a new index file> [<seconds to wait for the standby>]
		install -d -o keyvault -g keyvault -m 0700 "$1"
		# shellcheck disable=SC2034 # the role's own names
		(set -eu; . $E/lib.sh; . /etc/xogta/estate.conf; export SYNC_WAIT=${2:-60}; primary_at="" PG_PORT=5432 SECRETS=$K STATE=$1; keyringd_once() { echo try >>/tmp/index-tries; run "$@"; }
		# Just before it is tried again, when it has been seen in sync.
		say() { echo "$*"; case $* in *"once more"* ) [ ! -e /tmp/goes-again ] || { rm /tmp/goes-again; standby_goes; (sleep 25; here "ALTER ROLE replicator LOGIN") & } ;; esac; }
		. /tmp/index-step.sh; echo built) >/tmp/out 2>&1
	}
	standby_goes() { here "ALTER ROLE replicator NOLOGIN"; q 5432 "SELECT pg_terminate_backend(pid) FROM pg_stat_replication" >/dev/null; n=0; until [ "$(q 5432 'SELECT count(*) FROM pg_stat_replication')" = 0 ] || [ $n -gt 40 ]; do n=$((n + 1)); sleep 0.25; done; }
	known() { here "SELECT count(*) FROM clean_place WHERE kind = 'index' AND about LIKE '$1/%'"; }
	I=/tmp/index-1; : >/tmp/index-tries; standby_goes; (sleep 25; here "ALTER ROLE replicator LOGIN") & comes=$!
	builds $I && [ -s $I/resolve.idx ] && [ "$(known $I)" = 1 ] && [ "$(grep -c try /tmp/index-tries)" -ge 2 ] && grep -q "waiting for the standby of keyring" /tmp/out && ok "an install's index file, with the standby away for half a minute: it is waited for, and the file is built" || bad "the index file, and a standby that is away for a moment"; wait $comes; reaches_sync
	I=/tmp/index-4; : >/tmp/index-tries; : >/tmp/goes-again; standby_goes; (sleep 25; here "ALTER ROLE replicator LOGIN") & comes=$!
	builds $I && [ -s $I/resolve.idx ] && [ "$(known $I)" = 1 ] && [ ! -e /tmp/goes-again ] && [ "$(grep -c try /tmp/index-tries)" -ge 3 ] && ok "  also when it goes once more, for some seconds, between the wait and the next try" || bad "the index file, and a standby that goes twice"; wait $comes; reaches_sync
	I=/tmp/index-2; : >/tmp/index-tries; standby_goes; builds $I 5 && bad "an index file without a standby" || { [ ! -e $I/resolve.idx ] && [ "$(known $I)" = 0 ] && [ "$(grep -c try /tmp/index-tries)" = 1 ] && grep -q "Try again when the standby is there" /tmp/out && ! grep -q "^built" /tmp/out && ok "  with one that stays away it ends, says so, and nothing is written" || bad "the index file, and a standby that stays away"; }
	was=$(cat $I/resolve.idx.name); here "ALTER ROLE replicator LOGIN"; reaches_sync; : >/tmp/index-tries; builds $I && [ -s $I/resolve.idx ] && [ "$(cat $I/resolve.idx.name)" = "$was" ] && [ "$(known $I)" = 1 ] && ok "  and the same install afterwards builds it, under the name that the first try gave it" || bad "the index file after a try that was refused"
	I=/tmp/index-3; : >/tmp/index-tries; install -d -o keyvault -g keyvault $I; mkdir $I/resolve.idx; builds $I && bad "an index file that is a directory" || { [ "$(grep -c try /tmp/index-tries)" = 1 ] && ! grep -q "waiting for the standby" /tmp/out && ok "  any other error ends it at once" || bad "another error at the index file"; } ;;
esac
exit "$fails"
