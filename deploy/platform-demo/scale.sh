# shellcheck shell=sh
# Sourced, not run: how many customers the demo's bank has.
#
# ARTIO_DEMO_CUSTOMERS, 100,000 unless set. Day 1 loads that many profiles
# into Oracle and keeps the count in .state/scale.env, so every later day,
# and every job Artio Orchestra runs (oracle-day-changes among them), uses the
# same bank without being told again. A purge clears it with the data it
# describes. The rest of the day is sized from it: the card feed a fifth, the
# event stream a tenth, each later day's profile changes a hundredth.
#
# Needs D, the demo directory. Sets ARTIO_DEMO_CUSTOMERS and, when day 1 has
# run, ARTIO_DEMO_LOADED (the count it loaded).
_scale="$D/.state/scale.env"
ARTIO_DEMO_LOADED=$(sed -n 's/^ARTIO_DEMO_CUSTOMERS=//p' "$_scale" 2>/dev/null || true)
ARTIO_DEMO_CUSTOMERS=${ARTIO_DEMO_CUSTOMERS:-${ARTIO_DEMO_LOADED:-100000}}
case $ARTIO_DEMO_CUSTOMERS in
  ''|*[!0-9]*|0) echo "ARTIO_DEMO_CUSTOMERS must be a whole number of customers, not '$ARTIO_DEMO_CUSTOMERS'" >&2; exit 2 ;;
esac
export ARTIO_DEMO_CUSTOMERS ARTIO_DEMO_LOADED
# Called by day.sh once day 1's profile is in Oracle.
scale_keep() { mkdir -p "$D/.state"; printf 'ARTIO_DEMO_CUSTOMERS=%s\n' "$1" > "$_scale"; ARTIO_DEMO_LOADED=$1; }
