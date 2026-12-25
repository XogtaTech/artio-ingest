#!/bin/sh
# A host restarts and its estate address comes up after its Postgres. Postgres
# bound what was there, 127.0.0.1, and never the address: no standby attached
# and the vault did not mint until somebody restarted it.
#
#   sudo release/estate/test/boot-address-test.sh
#
# Needs Linux, root (each boot is a network namespace of its own, where no
# address exists until this adds it), iproute2, python3 and a PostgreSQL
# server. What brings the address up late is not told apart here: a tunnel that
# is slow, one that failed and was started later, or a VLAN interface.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
if [ "${1:-}" != in-namespace ]; then
	[ "$(id -u)" = 0 ] || { echo "run it as root" >&2; exit 2; }
	T=$(mktemp -d); chmod 755 "$T"; trap 'rm -rf "$T"' EXIT; export T
	PG=$(dirname "$(find /usr/lib/postgresql -name postgres -path '*/bin/*' | sort -V | tail -1)"); export PG
	mkdir "$T/sysctl.d" "$T/data"; chown postgres "$T/data"
	su postgres -c "$PG/initdb -D $T/data -A trust >/dev/null"
	rc=0
	unshare -n sh "$0" in-namespace install || rc=1
	for how in slow by-hand; do unshare -n sh "$0" in-namespace "$how" || rc=1; done
	exit $rc
fi

THIS_BIND_IP=10.99.0.7
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
address_up() { ip link add estate0 type veth peer name estate1; ip addr add "$THIS_BIND_IP/24" dev estate0; ip link set estate0 up; }
ip link set lo up
case $2 in
install ) # what net_setup leaves for the next boot, with the address there
	address_up
	# shellcheck disable=SC1091 # beside this test, functions only
	. "$HERE/../lib.sh"
	SYSCTL_DIR=$T/sysctl.d net_setup vlan >/dev/null
	exit 0 ;;
esac

# A boot: systemd-sysctl first, then Postgres, and the address when it comes.
for f in "$T"/sysctl.d/*.conf; do [ ! -e "$f" ] || sysctl -q -p "$f"; done
pg() { su postgres -c "$PG/pg_ctl -D $T/data -l $T/data/log -w -t 20 $1" >/dev/null 2>&1; }
answers() { "$PG/psql" -h "$THIS_BIND_IP" -U postgres -d postgres -qtAc 'SELECT 1' 2>&1 | tail -1 || true; }
grep -q "$THIS_BIND_IP" "$T/data/postgresql.conf" ||
	printf "listen_addresses = 'localhost,%s'\nunix_socket_directories = '%s'\n" "$THIS_BIND_IP" "$T/data" >>"$T/data/postgresql.conf"
printf 'host all all %s/24 trust\n' "$THIS_BIND_IP" >>"$T/data/pg_hba.conf"
if pg start; then up=yes; else up=no; fi
check "$2: Postgres starts with no estate address on the host" "$up" yes
if [ "$2" = by-hand ]; then
	pg stop; if pg start; then up=yes; else up=no; fi
	check "$2: and by hand, while there is still none" "$up" yes
fi
sleep 2; address_up
check "$2: when the address comes, Postgres answers on it" "$(answers)" 1
# Another daemon, as artio-keyringd and the rest bind it.
ip link del estate0
python3 -c "import socket, sys, time
s = socket.socket(); s.bind(('$THIS_BIND_IP', 18090)); s.listen(); time.sleep(6)" 2>/dev/null & daemon=$!
sleep 1; address_up
if python3 -c "import socket; socket.create_connection(('$THIS_BIND_IP', 18090), 2)" 2>/dev/null; then got=yes; else got=no; fi
check "$2: so does a daemon that was started before it" "$got" yes
kill "$daemon" 2>/dev/null || true; pg "stop -m fast" || true
[ "$fails" = 0 ]
