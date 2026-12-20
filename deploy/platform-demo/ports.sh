# shellcheck shell=sh
# Sourced, not run: every host port the demo publishes or listens on, chosen
# once and recorded.
#
# The list below is the only place a port number is written. setup.sh resolves
# it before anything starts: a port this machine already has a program on is
# moved to the next free one, and every choice is kept in .state/ports.env.
# Everything after that (estate.sh, env.sh, day.sh, the compose files, the
# contracts, the jobs Artio Orchestra runs, the consoles) reads the recorded
# value, so a port moved once stays moved. A script sourced before setup.sh
# ran resolves the same way, so nothing depends on the order.
#
# To pin a port yourself, set its variable in the shell before setup.sh (or
# any script): ARTIO_LAKE_PORT=9100 ./setup.sh. A value you set wins and is
# recorded. `./setup.sh --reassign-ports`, with the estate stopped
# (./estate.sh 0), moves any recorded port another program has taken since.
#
# On Windows (WSL 2) a port is also taken when a Windows program listens on
# it or Windows has reserved it: the browser reaches the demo through
# Windows' localhost, which forwards only the ports Windows leaves free.
#
# Needs D, the demo directory.

# name, default, what it is
ARTIO_PORT_REGISTRY='ARTIO_ORCHESTRA_PORT 8080 Artio Orchestra API
ARTIO_ORCHESTRA_UI_PORT 5174 Artio Orchestra console
ARTIO_ORCHESTRA_DB_PORT 5455 Artio Orchestra Postgres
ARTIO_LAKE_PORT 9000 lake object store (S3)
ARTIO_CATALOG_PORT 8182 lake Iceberg catalog
ARTIO_CATALOG_B_PORT 8183 second Iceberg catalog (DR)
ARTIO_INGEST_API_PORT 8081 authoring API
ARTIO_INGEST_UI_PORT 5173 authoring console
ARTIO_ETL_API_PORT 8000 ETL control plane
ARTIO_ETL_UI_PORT 5175 ETL editor
ARTIO_GRAFANA_PORT 3000 Grafana
ARTIO_TEMPO_PORT 3200 Tempo
ARTIO_PROMETHEUS_PORT 9090 Prometheus
ARTIO_PUSHGATEWAY_PORT 9093 Pushgateway
ARTIO_OTLP_GRPC_PORT 4317 OpenTelemetry collector (gRPC)
ARTIO_OTLP_HTTP_PORT 4318 OpenTelemetry collector (HTTP)
ARTIO_OTEL_METRICS_PORT 8888 OpenTelemetry collector metrics
ARTIO_MARQUEZ_WEB_PORT 3001 Marquez lineage console
ARTIO_MARQUEZ_API_PORT 5051 Marquez API
ARTIO_MARQUEZ_ADMIN_PORT 5052 Marquez admin
ARTIO_VAULT_PORT 18300 Vault
ARTIO_KEYRING_PORT 18090 Artio Keyring
ARTIO_KEYRING_ADMIN_PORT 18091 Artio Keyring admin
ARTIO_KEYRING_PG_PORT 5456 Artio Keyring Postgres
ARTIO_KEYRING_PG_STANDBY_PORT 5457 Artio Keyring Postgres standby
ARTIO_CUSTODY_BATCH_PORT 18081 Artio Custody batch door
ARTIO_CUSTODY_GATEWAY_PORT 18500 Artio Custody gateway
ARTIO_CUSTODY_ADMIN_PORT 19464 Artio Custody gateway metrics
ARTIO_CUSTODY_VAULT_PORT 18200 Artio Custody Vault
ARTIO_SRC_PG_PORT 5433 branch Postgres
ARTIO_SETTLEMENT_PG_PORT 5458 settlement Postgres (reverse pipelines)
ARTIO_KAFKA_PORT 9094 Kafka
ARTIO_MYSQL_PORT 55541 MySQL
ARTIO_MARIADB_PORT 55542 MariaDB
ARTIO_MSSQL_PORT 55543 SQL Server
ARTIO_ORACLE_PORT 55544 Oracle
ARTIO_DB2_PORT 55545 Db2
ARTIO_SYBASE_PORT 55546 Sybase ASE
ARTIO_HANA_PORT 55547 SAP HANA
ARTIO_MONGODB_PORT 55548 MongoDB'

# Is a port taken on this machine? Binding the wildcard address without
# SO_REUSEADDR fails when anything listens on the port, on any address, which
# a loopback bind with SO_REUSEADDR does not catch on a Mac.
artio_port_taken() {
  python3 -c 'import socket, sys
s = socket.socket()
try:
    s.bind(("0.0.0.0", int(sys.argv[1])))
except OSError:
    sys.exit(0)
sys.exit(1)' "$1" && return 0
  case " ${_artio_win_taken:-} " in *" $1 "*) return 0 ;; esac
  return 1
}

# Windows' listening ports and the ranges it reserves (Hyper-V and WinNAT
# take whole blocks), when this is WSL. Read once per resolve.
_artio_windows_taken() {
  _artio_win_taken=""
  grep -qi microsoft /proc/version 2>/dev/null || return 0
  # A container on Docker Desktop for Windows runs on the same kernel but has
  # no Windows beside it; there the ports to mind are the ones it publishes.
  [ -d /mnt/c/Windows ] || return 0
  _ns=/mnt/c/Windows/System32/netstat.exe; _nh=/mnt/c/Windows/System32/netsh.exe
  # Not knowing is not the same as free: a port a Windows program holds
  # looks free from inside WSL, and the browser would reach that program.
  if ! _artio_win_list=$("$_ns" -ano -p TCP 2>/dev/null) || [ -z "$_artio_win_list" ]; then
    echo "ports.sh: this is WSL, but Windows cannot be asked which ports its programs use ($_ns did not run)." >&2
    echo "  Run this from a WSL terminal (Windows interop on), or set the ports yourself (GUIDE.md section 1)." >&2
    unset _ns _nh _artio_win_list
    return 1
  fi
  # wslrelay is WSL forwarding a port something inside WSL listens on (the
  # demo's own, once it runs); that is seen from this side already, and
  # counting it again would move the demo off its own ports.
  _artio_relay=" $(/mnt/c/Windows/System32/tasklist.exe /FI "IMAGENAME eq wslrelay.exe" /FO CSV /NH 2>/dev/null | tr -d '\r"' | awk -F, '$2 ~ /^[0-9]+$/ {printf "%s ", $2}')"
  _artio_win_taken=$(printf '%s\n' "$_artio_win_list" | tr -d '\r' |
    awk -v relay="$_artio_relay" '$4 == "LISTENING" && index(relay, " " $5 " ") == 0 {n = split($2, a, ":"); print a[n]}' | sort -un | tr '\n' ' ')
  unset _artio_win_list _artio_relay
  if [ -x "$_nh" ]; then
    _artio_win_taken="$_artio_win_taken $("$_nh" interface ipv4 show excludedportrange protocol=tcp 2>/dev/null | tr -d '\r' |
      awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $2 - $1 < 5000 {for (p = $1; p <= $2; p++) printf "%d ", p}')"
  fi
  unset _ns _nh
}

# Resolve every port: a value set in the environment, else the recorded one,
# else the default when it is free, else the next free port that no other
# entry has. Writes .state/ports.env and says what moved.
#   artio_ports_resolve              decide only what is not yet recorded
#   artio_ports_resolve --reassign   also move recorded ports now taken
#                                    (only with the estate stopped: the demo's
#                                    own services would otherwise count)
artio_ports_resolve() {
  _reassign=0; [ "${1:-}" = --reassign ] && _reassign=1
  _file="$D/.state/ports.env"; mkdir -p "$D/.state"
  _artio_windows_taken || return 1
  _claimed=" "; _todo=""; _out=""; _moved=""
  # Pass 1: what is set, recorded or free at its default keeps that value.
  while read -r _n _def _what; do
    [ -n "$_n" ] || continue
    eval "_set=\${_artio_set_$_n:-}"
    _rec=$(sed -n "s/^$_n=//p" "$_file" 2>/dev/null | tail -1)
    if [ -n "$_set" ]; then _v=$_set
    elif [ -n "$_rec" ] && { [ "$_reassign" = 0 ] || ! artio_port_taken "$_rec"; }; then _v=$_rec
    elif [ -z "$_rec" ] && ! artio_port_taken "$_def"; then _v=$_def
    else _todo="$_todo $_n:$_def"; continue
    fi
    case "$_claimed" in *" $_v "*) _todo="$_todo $_n:$_def"; continue ;; esac
    _claimed="$_claimed$_v "; _out="$_out$_n=$_v
"
  done <<EOF
$ARTIO_PORT_REGISTRY
EOF
  # Pass 2: the rest take the next free port that nothing else claims,
  # including another entry's default it may still need.
  _defaults=" $(printf '%s\n' "$ARTIO_PORT_REGISTRY" | awk '{printf "%s ", $2}')"
  # Split by command substitution, which zsh splits as sh does.
  for _e in $(printf '%s\n' "$_todo"); do
    _n=${_e%%:*}; _def=${_e#*:}; _v=$((_def + 1)); _tries=0
    while :; do
      case "$_claimed$_defaults" in *" $_v "*) ;; *) artio_port_taken "$_v" || break ;; esac
      _v=$((_v + 1)); _tries=$((_tries + 1))
      [ "$_tries" -lt 500 ] || { echo "ports.sh: no free port near $_def for $_n" >&2; return 1; }
    done
    _claimed="$_claimed$_v "; _out="$_out$_n=$_v
"
    _what=$(printf '%s\n' "$ARTIO_PORT_REGISTRY" | awk -v n="$_n" '$1 == n {$1 = ""; $2 = ""; sub(/^  /, ""); print}')
    _moved="$_moved  $_what: $_def is taken, using $_v ($_n)
"
  done
  # Keep the registry's order in the file, so it reads as the list above.
  _sorted=$(printf '%s\n' "$ARTIO_PORT_REGISTRY" | while read -r _n _rest; do printf '%s' "$_out" | grep "^$_n=" ; done)
  if [ "$(cat "$_file" 2>/dev/null)" != "$_sorted" ]; then printf '%s\n' "$_sorted" > "$_file"; fi
  [ -z "$_moved" ] || printf 'ports: moved because something on this machine already uses them:\n%s' "$_moved" >&2
  unset _reassign _file _claimed _todo _out _moved _n _def _what _set _rec _v _e _tries _defaults _sorted
}

# Load: remember what the caller set, resolve anything unrecorded, export all.
_artio_need=0
while read -r _n _def _what; do
  [ -n "$_n" ] || continue
  eval "_artio_set_$_n=\${$_n:-}"
  grep -q "^$_n=" "$D/.state/ports.env" 2>/dev/null || _artio_need=1
  eval "[ -n \"\${$_n:-}\" ]" && ! grep -qx "$_n=$(eval "printf %s \"\${$_n}\"")" "$D/.state/ports.env" 2>/dev/null && _artio_need=1
done <<EOF
$ARTIO_PORT_REGISTRY
EOF
[ "$_artio_need" = 0 ] || artio_ports_resolve
set -a; . "$D/.state/ports.env"; set +a
while read -r _n _def _what; do [ -n "$_n" ] && unset "_artio_set_$_n"; done <<EOF
$ARTIO_PORT_REGISTRY
EOF
unset _artio_need _n _def _what
