#!/bin/sh
# bus-renew.sh against a stubbed kubectl (kubectl-stub.sh): a first
# installation issues the CA; a failed read of any Secret (refused, timed out,
# a server error) stops before any write or restart and leaves the CA as it
# was; a damaged CA Secret is not taken for a first installation; a renewal
# that raced another fails on the resourceVersion instead of overwriting it.
#
#   deploy/platform-demo/cloud/aws/test/bus-renew-test.sh
#
# Needs only sh, openssl and base64.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
RENEW=$HERE/../bus-renew.sh
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
export KUBECTL="$HERE/kubectl-stub.sh"
SANS=DNS:bus.example,IP:10.0.0.5
fails=0

fresh() { export STUB_STATE="$W/$1"; mkdir -p "$STUB_STATE"; : > "$STUB_STATE/writes"; }
# renew [VAR=value...]: bus-renew.sh with these in its environment.
renew() { env BUS_SANS="$SANS" "$@" "$RENEW" > "$STUB_STATE/out" 2>&1; }
ca() { cat "$STUB_STATE/secrets/artio-orchestra-bus-ca-key/data/ca.crt" "$STUB_STATE/secrets/artio-orchestra-bus-ca-key/data/ca.key" "$STUB_STATE/secrets/artio-orchestra-bus-ca/data/ca.crt"; }
ok() { echo "ok   $1"; }
no() { echo "FAIL $1"; sed 's/^/     /' "$STUB_STATE/out"; fails=$((fails + 1)); }

# A first installation: nothing there, every Secret created.
fresh first
if renew && [ -s "$STUB_STATE/secrets/artio-orchestra-bus-ca-key/data/ca.key" ] \
  && [ -s "$STUB_STATE/secrets/artio-orchestra-bus-tls/data/tls.crt" ] \
  && [ "$(cat "$STUB_STATE/secrets/artio-orchestra-bus-tls/sans")" = "$SANS" ]; then
  ok "first installation issues the CA and the certificate"
else no "first installation"; fi

# Run again: the CA is kept.
before=$(ca)
if renew && [ "$(ca)" = "$before" ]; then ok "a renewal with nothing due keeps the CA"; else no "renewal keeps the CA"; fi

# A failed read of each Secret, three ways: nothing written, CA unchanged.
touch "$STUB_STATE/deployment"
for secret in artio-orchestra-bus-ca-key artio-orchestra-bus-tls artio-orchestra-bus-ca; do
  for how in forbidden timeout server; do
    : > "$STUB_STATE/writes"
    if renew STUB_FAIL_READ="$secret:$how" BUS_SANS=DNS:renamed.example; then
      no "a $how reading $secret was not refused"
    elif [ -s "$STUB_STATE/writes" ]; then
      no "a $how reading $secret still wrote: $(tr '\n' ' ' < "$STUB_STATE/writes")"
    elif [ "$(ca)" != "$before" ]; then
      no "a $how reading $secret changed the CA"
    elif ! grep -q "nothing is written or restarted" "$STUB_STATE/out"; then
      no "a $how reading $secret did not say why"
    else
      ok "a $how reading $secret leaves the CA and certificate unchanged"
    fi
  done
done

# The CA key lost from its Secret while the others exist: not a first install.
rm "$STUB_STATE/secrets/artio-orchestra-bus-ca-key/data/ca.key"
: > "$STUB_STATE/writes"
if renew; then no "a CA Secret without its key was taken for a first installation"
elif [ -s "$STUB_STATE/writes" ]; then no "a CA Secret without its key still wrote"
else ok "a CA Secret without its key is refused, not replaced"; fi

# A renewal that raced another: the write is refused on its resourceVersion.
fresh race
renew
before=$(ca)
: > "$STUB_STATE/writes"
touch "$STUB_STATE/deployment"
if renew STUB_RACE=artio-orchestra-bus-ca-key BUS_SANS=DNS:renamed.example; then
  no "a write over a concurrent renewal succeeded"
elif grep -q "rollout" "$STUB_STATE/writes"; then
  no "a conflicted renewal still restarted the bus"
elif ! grep -q "Conflict" "$STUB_STATE/out"; then
  no "a conflicted renewal did not fail on the resourceVersion"
else ok "a renewal that raced another fails on the resourceVersion"; fi

# A changed name renews the certificate, keeps the CA and restarts the bus.
fresh rename
renew
before=$(ca)
touch "$STUB_STATE/deployment"
: > "$STUB_STATE/writes"
if renew BUS_SANS=DNS:renamed.example && [ "$(ca)" = "$before" ] \
  && grep -q "replace artio-orchestra-bus-tls" "$STUB_STATE/writes" && grep -q "rollout restart" "$STUB_STATE/writes"; then
  ok "a changed name reissues the certificate from the same CA and restarts the bus"
else no "a changed name"; fi

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "bus-renew: all passed"
