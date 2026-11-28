# Sourced, not run: the two host ports the demo can move, remembered.
#
# Set ARTIO_ORCHESTRA_PORT or ARTIO_LAKE_PORT once, in the shell you run any
# of the demo's scripts from, and it is kept in .state/ports.env. The jobs
# Artio Orchestra runs inherit the agent's environment, not yours, and read it
# from there, as does every script started later without the variable.
#
# Needs D, the demo directory.
_ports="$D/.state/ports.env"
_po=${ARTIO_ORCHESTRA_PORT:-}; _pl=${ARTIO_LAKE_PORT:-}
[ -f "$_ports" ] && . "$_ports"
[ -n "$_po" ] && ARTIO_ORCHESTRA_PORT=$_po
[ -n "$_pl" ] && ARTIO_LAKE_PORT=$_pl
export ARTIO_ORCHESTRA_PORT="${ARTIO_ORCHESTRA_PORT:-8080}" ARTIO_LAKE_PORT="${ARTIO_LAKE_PORT:-9000}"
_want=$(printf 'ARTIO_ORCHESTRA_PORT=%s\nARTIO_LAKE_PORT=%s\n' "$ARTIO_ORCHESTRA_PORT" "$ARTIO_LAKE_PORT")
if [ "$(cat "$_ports" 2>/dev/null)" != "$_want" ]; then
  mkdir -p "$D/.state"; printf '%s\n' "$_want" > "$_ports"
fi
unset _ports _po _pl _want
