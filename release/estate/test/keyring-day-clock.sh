#!/usr/bin/env bash
# The keyring's day on real hosts, 31 times, by moving their clocks: systemd's own timer fires, nobody
# starts anything. For a bed that is thrown away or put back to a snapshot afterwards, never for an
# estate that anybody uses: the vault's rows have dates in the future then.
#
#   keyring-day-clock.sh <directory with estate.sh> <holder's private key> <vault host> <standby host> <target>[,<target>] [<days>]
#
# Hosts as SSH names them (SSH="ssh -F <file>" for a file of your own), all as root. The estate is
# installed with KEYRING_DUMPS_TO, its logins are at the targets, and "estate.sh keyring-dumps run"
# has gone through once.
#
# Each day somebody is taken in and erased before the dump, and somebody else after it. When the last
# day is over, every dump that is kept is opened, and the wrapped keys of all of them are looked for.
#
# What a clock that jumps does besides. Look for it, and do not take it for a fault of the day:
#   Certificates   the estate's are good for a year from the day of "init". With an older estate, 31 days
#                  more can end them: "estate.sh init" and push first. A KMS's own can be shorter.
#   Vault tokens   only the hosts named here move. Custody's do not, and a KMS on another host counts the
#                  life of a login by its own clock. If you move custody's host too, its services' tokens
#                  end at once, and they log in again. A reveal token made on a host with another clock is
#                  refused, as not good yet or not any more.
#   Postgres       a jump of a day looks like a day of silence: the standby's connection can end once, and
#                  comes back through its gate within seconds. A checkpoint and an autovacuum start. There is
#                  a log file for each day. **Back in time it is worse:** no checkpoint is due by time
#                  until the clock has caught up, and rows have dates in the future. So go back to the
#                  snapshot, or restart both databases.
#   systemd        remembers when a timer last fired, also when that is in the future now. So the stamp has to go with
#                  the clock: rm /var/lib/systemd/timers/stamp-xogta-keyring-day.timer
set -euo pipefail
OP=$(cd "${1:?see the top of this file}" && pwd) KEY=$(cd "$(dirname "${2:?}")" && pwd)/$(basename "$2") KR=${3:?} SB=${4:?} DAYS=${6:-31}
IFS=, read -r -a TARGETS <<<"${5:?}"
SSH=${SSH:-ssh} OPENSSL=${OPENSSL:-openssl} ALL=("$KR" "$SB" "${TARGETS[@]}") W=$(mktemp -d)
on() { local h=$1; shift; $SSH "$h" "$@" </dev/null; }
ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fails=$((fails + 1)); }; fails=0
primary() { for h in "$KR" "$SB"; do [ "$(on "$h" "su postgres -c \"psql -d keyring -XAtqc 'SELECT pg_is_in_recovery()'\"" 2>/dev/null)" != f ] || { echo "$h"; return; }; done; }
sql() { $SSH "$(primary)" "su postgres -c 'psql -d keyring -XAtq'" <<<"$1"; }
back() {
	for h in "${ALL[@]}"; do on "$h" "date -u -s @$(date -u +%s) >/dev/null; [ '$(cat "$W/ntp-$h" 2>/dev/null)' != yes ] || timedatectl set-ntp true; rm -f /var/lib/systemd/timers/stamp-xogta-keyring-day.timer" || true; done
	echo "the clocks are back. Put the bed back to its snapshot, or restart both databases: see the top of this file"; rm -r "$W"
}
for h in "${ALL[@]}"; do on "$h" 'timedatectl show -p NTP --value' >"$W/ntp-$h"; done
trap back EXIT
for h in "${ALL[@]}"; do on "$h" 'timedatectl set-ntp false; systemctl stop chronyd systemd-timesyncd ntpsec qemu-guest-agent 2>/dev/null; true'; done
at=$(on "$KR" 'cat /etc/xogta/keyring-day/time'); start=$(($(date -u +%s) / 86400 * 86400 + $((10#${at%:*})) * 3600 + $((10#${at#*:})) * 60))
# somebody <name>: taken in, and the wrapped key written down here.
somebody() {
	on "$KR" "set -a; . /etc/xogta/keyring-operator.env; set +a; curl -sf --cacert \$ARTIO_KEYRING_CA --cert \$ARTIO_KEYRING_CLIENT_CERT --key \$ARTIO_KEYRING_CLIENT_KEY -H \"authorization: Bearer \$(cat \$ARTIO_KEYRING_API_TOKEN_FILE)\" -H 'content-type: application/json' \
		-d '{\"dataset\":\"clock\",\"subjects\":[\"clock:$1\"],\"values\":[\"x\"]}' \$ARTIO_KEYRING_URI/v1/encrypt >/dev/null" || { bad "$1 was not taken in"; return; }
	echo "$1 $(sql "SELECT encode(dek_ct, 'hex') FROM subject WHERE subject_id = 'clock:$1'")" >>"$W/keys"
}
erase() { on "$KR" "set -a; . /etc/xogta/keyring-operator.env; set +a; /opt/xogta/keyring/current/bin/artio-keyring erase -subject clock:$1 -reason clock -evidence-dir /root/clock" >/dev/null || bad "$1 was not erased"; }
for d in $(seq 1 "$DAYS"); do somebody "before$d"; somebody "after$d"; done
echo "$DAYS days from $(python3 -c "import time; print(time.strftime('%Y-%m-%d', time.gmtime($start + 86400)))"), at $at UTC"
for d in $(seq 1 "$DAYS"); do
	t=$((start + d * 86400)); erase "before$d"
	for h in "${ALL[@]}"; do on "$h" "date -u -s @$((t - 20)) >/dev/null" & done; wait
	for h in "$KR" "$SB"; do
		n=0; until [ "$(on "$h" 'sed -n "s/^at //p" /var/lib/xogta/keyring-day/result 2>/dev/null || true')" -ge "$t" ] 2>/dev/null; do n=$((n + 1)); [ "$n" -lt 180 ] || { bad "day $d: the timer did not fire on $h, or its run does not end"; on "$h" 'systemctl status xogta-keyring-day.timer xogta-keyring-day.service --no-pager | head -n 20'; break; }; sleep 5; done
		on "$h" "sed -n 's/^\([a-z]* \(warn\|fail\) .*\)/  day $d, $h: \1/p' /var/lib/xogta/keyring-day/result"
	done
	erase "after$d"
	echo "day $d: $(for x in "${TARGETS[@]}"; do on "$x" 'find /srv/keyring-dumps -mindepth 1 -maxdepth 1 -name "[0-9]*" | wc -l'; done | paste -sd' ' -) dumps; $(sql "SELECT format('%s erased, %s in no dump, %s gone from the live store', count(*), count(d.older_gone_at), count(e.live_store_gone_at)) FROM erasure_event e LEFT JOIN vault_dump d ON e.id = ANY (d.erasures) WHERE e.subject_id LIKE 'clock:%'")"
done
echo "every dump that is kept, opened"
: >"$W/found"
for x in "${TARGETS[@]}"; do
	mkdir "$W/$x"; $SSH "$x" 'cd /srv/keyring-dumps && tar -cf - [0-9]*' </dev/null | tar -C "$W/$x" -xf -
	for n in "$W/$x"/*; do
		(cd "$OP" && OPENSSL=$OPENSSL sh estate.sh keyring-dumps check "$n" >/dev/null) || bad "a dump at $x that is not ours"
		for p in "$n"/piece.*; do "$OPENSSL" cms -decrypt -binary -inform DER -in "$p" -inkey "$KEY"; done | $SSH "$KR" 'cat >/root/clock.dump; su postgres -c "pg_restore -f -" </root/clock.dump; rm /root/clock.dump' >"$W/plain"
		while read -r who key; do ! grep -qF "$key" "$W/plain" || echo "$who $x" >>"$W/found"; done <"$W/keys"; rm "$W/plain"
	done
done
for d in $(seq 1 "$DAYS"); do
	for when in before after; do
		last=$((d + 29)); [ $when = before ] || last=$((d + 30)); there=no; ! grep -q "^$when$d " "$W/found" || there=yes
		stated=$(sql "SELECT to_char(max(d.older_gone_at) AT TIME ZONE 'UTC', 'YYYY-MM-DD') FROM erasure_event e LEFT JOIN vault_dump d ON e.id = ANY (d.erasures) WHERE e.subject_id = 'clock:$when$d'")
		if [ "$DAYS" -ge "$last" ]; then
			want=$(python3 -c "import time; print(time.strftime('%Y-%m-%d', time.gmtime($start + $last * 86400)))")
			[ "$there/$stated" = "no/$want" ] || bad "$when$d: in a dump: $there; the vault says $stated and it is $want"
		else [ "$there/$stated" = yes/ ] || bad "$when$d: in a dump: $there, and the vault says ${stated:-nothing}. It has $((last - DAYS)) days to go"; fi
	done
done
[ "$fails" = 0 ] && ok "$DAYS days by the hosts' own timers: who is in which dump, and the dates that the vault states, are what the 30 days promise"
(cd "$OP" && sh estate.sh verify) || bad "verify"
exit "$fails"
