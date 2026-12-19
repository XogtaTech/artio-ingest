#!/bin/sh
# Renew the bus's certificate in the cluster when it needs it (bus-cert.sh
# decides), and restart the bus when the certificate changed. Needs only
# kubectl, so it can run from cron between deploys; deploy.sh runs it too.
#
#   cloud/aws/bus-renew.sh                 (the names the certificate has now)
#   BUS_SANS=DNS:...,IP:... cloud/aws/bus-renew.sh
#
# Secrets in the namespace artio-orchestra:
#   artio-orchestra-bus-tls      the server's certificate and key (annotated with its names)
#   artio-orchestra-bus-ca       ca.crt: the bundle the master and the agents trust
#   artio-orchestra-bus-ca-key   the CAs' keys and rotation state; mounted by nothing
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd); NS=artio-orchestra
SANS=${BUS_SANS:-$(kubectl -n $NS get secret artio-orchestra-bus-tls -o jsonpath='{.metadata.annotations.artio-orchestra/sans}' 2>/dev/null || true)}
[ -n "$SANS" ] || { echo "bus-renew.sh: no BUS_SANS and no certificate to take its names from; run cloud/aws/deploy.sh" >&2; exit 2; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; chmod 700 "$T"
# get SECRET KEY FILE: one key of a Secret into a file, when it is there.
get() {
  v=$(kubectl -n $NS get secret "$1" -o jsonpath="{.data.$(printf '%s' "$2" | sed 's/\./\\./g')}" 2>/dev/null || true)
  [ -z "$v" ] || printf '%s' "$v" | base64 -d > "$T/$3"
}
for k in ca.crt ca.key next.crt next.key next.since previous.crt; do get artio-orchestra-bus-ca-key "$k" "$k"; done
get artio-orchestra-bus-tls tls.crt tls.crt; get artio-orchestra-bus-tls tls.key tls.key
get artio-orchestra-bus-ca ca.crt ca-bundle.crt
kubectl -n $NS get secret artio-orchestra-bus-tls -o jsonpath='{.metadata.annotations.artio-orchestra/sans}' > "$T/sans" 2>/dev/null || rm -f "$T/sans"
# A bus from before the CA's key was kept: what its clients trust stays in
# the bundle beside the new CA until it expires.
if [ ! -s "$T/ca.key" ] && [ -s "$T/ca-bundle.crt" ] && [ ! -s "$T/previous.crt" ]; then
  openssl x509 -in "$T/ca-bundle.crt" -out "$T/previous.crt" 2>/dev/null || rm -f "$T/previous.crt"
fi
"$D/cloud/aws/bus-cert.sh" "$T" "$SANS"
apply() { kubectl -n $NS create "$@" --dry-run=client -o yaml | kubectl apply -f - >/dev/null; }
files=; for k in ca.crt ca.key next.crt next.key next.since previous.crt; do [ ! -s "$T/$k" ] || files="$files --from-file=$k=$T/$k"; done
# shellcheck disable=SC2086 # one argument per file
apply secret generic artio-orchestra-bus-ca-key $files
if [ -f "$T/bundle-changed" ]; then
  apply secret generic artio-orchestra-bus-ca --from-file=ca.crt="$T/ca-bundle.crt"
  if [ -s "$D/.state/artio-orchestra/bus-public.host" ]; then
    echo "the bus's CA bundle changed: run cloud/aws/bus-agent-secrets.sh for every agent in another cluster"
  fi
fi
if [ -f "$T/leaf-renewed" ]; then
  apply secret tls artio-orchestra-bus-tls --cert="$T/tls.crt" --key="$T/tls.key"
  kubectl -n $NS annotate secret artio-orchestra-bus-tls --overwrite "artio-orchestra/sans=$SANS" >/dev/null
  # The server reads its certificate at start (an init container copies the
  # key so PostgreSQL will accept it): a running bus is restarted onto it.
  if kubectl -n $NS get deployment artio-orchestra-bus >/dev/null 2>&1; then
    kubectl -n $NS rollout restart deployment/artio-orchestra-bus >/dev/null
    kubectl -n $NS rollout status deployment/artio-orchestra-bus --timeout=180s
  fi
fi
