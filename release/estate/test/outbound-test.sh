#!/bin/sh
# What the installer sets up does not report to its makers, ask them for
# updates or fetch plugins from them. That the object store keeps to it is in
# target-ports-test.sh, which runs it.
#
#   release/estate/test/outbound-test.sh
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # beside this test, functions only
. "$HERE/../lib.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
systemctl() { :; }
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
unit=$(sed -n '/^ExecStart=\/usr\/local\/bin\/weed/,/[^\\]$/p' "$HERE/../roles/target/setup.sh")
check "the object store's unit turns its reports off" "$(printf '%s\n' "$unit" | grep -c -- ' -master.telemetry=false ')" 1
GRAFANA_UNIT_DIR=$T grafana_quiet 2>/dev/null || true
for s in ANALYTICS_REPORTING_ENABLED=false ANALYTICS_CHECK_FOR_UPDATES=false ANALYTICS_CHECK_FOR_PLUGIN_UPDATES=false \
	PLUGINS_PREINSTALL_DISABLED=true NEWS_NEWS_FEED_ENABLED=false SECURITY_DISABLE_GRAVATAR=true; do
	check "Grafana's unit has $s" "$(cat "$T"/*.conf 2>/dev/null | grep -cx "Environment=GF_$s" || true)" 1
done
check "and the installer starts Grafana with it" "$(sed -n '/^metrics_server() {/,/^}/p' "$HERE/../lib.sh" | grep -A2 '^[[:space:]]*grafana_quiet$' | grep -c 'restart grafana-server')" 1
[ "$fails" = 0 ] || exit 1
