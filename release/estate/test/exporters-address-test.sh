#!/bin/sh
# The metrics exporters listen on the estate address and nowhere else. The
# distribution's unit reads /etc/default/<exporter>, whose ARGS="" is read
# after an Environment= of ours and wins, so both listened on every interface.
#
#   sudo release/estate/test/exporters-address-test.sh
#
# Needs Debian or Ubuntu with systemd, root and its package archive: it installs
# the two real packages, as metrics_node and metrics_postgres do, and leaves
# them installed. For a throwaway machine.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
[ "$(id -u)" = 0 ] || { echo "run it as root" >&2; exit 2; }
# shellcheck disable=SC1091 # beside this test, functions only
. "$HERE/../lib.sh"
THIS_BIND_IP=127.0.0.77   # an address of this machine that is not all of them
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
on() { sleep 2; ss -ltnH "sport = :$1" | awk '{ print $4 }' | sort | paste -sd' ' -; }
answers() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$1/metrics" || true; }

mkdir -p /etc/xogta
# A host an earlier release installed: running, on every interface.
pkg_install prometheus-node-exporter prometheus-postgres-exporter curl
for u in node:9100 postgres:9187; do
	d=/etc/systemd/system/prometheus-${u%:*}-exporter.service.d; mkdir -p "$d"
	printf '[Service]\nEnvironment="ARGS=--web.listen-address=%s:%s"\n' "$THIS_BIND_IP" "${u#*:}" >"$d/10-bind.conf"
done
systemctl daemon-reload; systemctl restart prometheus-node-exporter prometheus-postgres-exporter
check "before: the node exporter is on every interface" "$(on 9100)" "*:9100"

metrics_node >/dev/null
metrics_postgres "postgresql://postgres@localhost:5432/postgres?sslmode=disable" >/dev/null
check "an install moves the node exporter to the estate address" "$(on 9100)" "$THIS_BIND_IP:9100"
check "and the Postgres exporter" "$(on 9187)" "$THIS_BIND_IP:9187"
check "both answer there" "$(answers "$THIS_BIND_IP:9100") $(answers "$THIS_BIND_IP:9187")" "200 200"
check "and not on another address" "$(answers 127.0.0.1:9100) $(answers 127.0.0.1:9187)" "000 000"
check "the node exporter has the collector it was given" "$(curl -s "http://$THIS_BIND_IP:9100/metrics" | grep -c '^node_processes_threads ' || true)" 1

# The host starts and the address is not there yet.
THIS_BIND_IP=192.0.2.77
metrics_node >/dev/null 2>&1 || true
sleep 12   # longer than systemd's default patience: five starts in ten seconds
ip addr add "$THIS_BIND_IP/32" dev lo
n=0; until [ "$(answers "$THIS_BIND_IP:9100")" = 200 ] || [ $n -ge 15 ]; do n=$((n + 1)); sleep 1; done
check "one that starts before the address is there comes up when it is" "$(answers "$THIS_BIND_IP:9100")" 200
ip addr del "$THIS_BIND_IP/32" dev lo
[ "$fails" = 0 ] || exit 1
