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
#
# Reads are complete or nothing is written. Each Secret is read once, and only
# an explicit NotFound counts as absent; a refused, timed-out or failed read
# stops here, before any write or restart, because bus-cert.sh takes missing
# CA material for a first installation and would issue a new CA. A new CA is
# issued only on a verified first installation: neither the CA key Secret nor
# the bundle exists. Every write names the resourceVersion read (or creates a
# Secret that was absent), so a renewal running at the same time makes this
# one fail with a conflict instead of overwriting what the other wrote.
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd); NS=artio-orchestra
KUBECTL=${KUBECTL:-kubectl}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; chmod 700 "$T"

# read_secret NAME KEY...: one read of a Secret. Writes $T/NAME.rv (its
# resourceVersion, empty when it does not exist) and $T/NAME.<n> (the
# base64 value of the nth KEY, possibly empty). Exits on anything but
# success or NotFound.
read_secret() {
  name=$1; shift
  tmpl='{.metadata.resourceVersion}{"\n"}{.metadata.annotations.artio-orchestra/sans}{"\n"}'
  for k in "$@"; do tmpl="$tmpl{.data.$(printf '%s' "$k" | sed 's/\./\\./g')}{\"\\n\"}"; done
  if "$KUBECTL" -n $NS get secret "$name" -o jsonpath="$tmpl" > "$T/$name.out" 2> "$T/$name.err"; then
    rv=$(sed -n 1p "$T/$name.out")
    [ -n "$rv" ] || { echo "bus-renew.sh: reading Secret $name returned no resourceVersion; nothing written" >&2; exit 3; }
  elif grep -q '(NotFound)' "$T/$name.err"; then
    : > "$T/$name.out"; rv=
  else
    echo "bus-renew.sh: reading Secret $name failed, so the CA and certificate are left as they are and nothing is written or restarted:" >&2
    sed 's/^/  /' "$T/$name.err" >&2
    exit 3
  fi
  printf '%s' "$rv" > "$T/$name.rv"
}
# value NAME N FILE: the Nth key read from NAME, decoded into FILE when set.
value() {
  v=$(sed -n "$(( $2 + 2 ))p" "$T/$1.out")
  [ -z "$v" ] || printf '%s' "$v" | base64 -d > "$3"
}

CAKEYS="ca.crt ca.key next.crt next.key next.since previous.crt"
# shellcheck disable=SC2086 # one argument per key
read_secret artio-orchestra-bus-ca-key $CAKEYS
read_secret artio-orchestra-bus-tls tls.crt tls.key
read_secret artio-orchestra-bus-ca ca.crt

w=$T/certs; mkdir "$w"
i=1; for k in $CAKEYS; do value artio-orchestra-bus-ca-key $i "$w/$k"; i=$((i + 1)); done
value artio-orchestra-bus-tls 1 "$w/tls.crt"; value artio-orchestra-bus-tls 2 "$w/tls.key"
value artio-orchestra-bus-ca 1 "$w/ca-bundle.crt"
sans_now=$(sed -n 2p "$T/artio-orchestra-bus-tls.out")
[ -z "$sans_now" ] || printf '%s' "$sans_now" > "$w/sans"

SANS=${BUS_SANS:-$sans_now}
[ -n "$SANS" ] || { echo "bus-renew.sh: no BUS_SANS and no certificate to take its names from; run cloud/aws/deploy.sh" >&2; exit 2; }

# A CA is issued only on a first installation, when none of the three
# Secrets exists. Anything else that lacks the CA's certificate or key is a
# damaged or partial state, which a person looks at: replacing the CA would
# cut every agent off.
if [ ! -s "$w/ca.crt" ] || [ ! -s "$w/ca.key" ]; then
  for s in artio-orchestra-bus-ca-key artio-orchestra-bus-ca artio-orchestra-bus-tls; do
    if [ -s "$T/$s.rv" ]; then
      echo "bus-renew.sh: the CA's certificate or key is missing from Secret artio-orchestra-bus-ca-key, but Secret $s exists, so this is not a first installation; nothing is written" >&2
      exit 3
    fi
  done
  echo "bus-renew.sh: first installation: none of the bus's Secrets exists"
fi

"$D/cloud/aws/bus-cert.sh" "$w" "$SANS"

# put NAME TYPE-ARGS...: create NAME if it was absent when read, otherwise
# replace it at the resourceVersion read; a concurrent change is a conflict.
put() {
  name=$1; shift
  rv=$(cat "$T/$name.rv")
  "$KUBECTL" -n $NS create "$@" --dry-run=client -o yaml > "$T/$name.yaml"
  if [ -z "$rv" ]; then
    "$KUBECTL" -n $NS create -f "$T/$name.yaml" >/dev/null
  else
    awk -v rv="$rv" '{print} /^metadata:/ && !done {print "  resourceVersion: \"" rv "\""; done=1}' "$T/$name.yaml" > "$T/$name.rv.yaml"
    "$KUBECTL" -n $NS replace -f "$T/$name.rv.yaml" >/dev/null
  fi
}
files=; for k in $CAKEYS; do [ ! -s "$w/$k" ] || files="$files --from-file=$k=$w/$k"; done
# shellcheck disable=SC2086 # one argument per file
put artio-orchestra-bus-ca-key secret generic artio-orchestra-bus-ca-key $files
if [ -f "$w/bundle-changed" ]; then
  put artio-orchestra-bus-ca secret generic artio-orchestra-bus-ca --from-file=ca.crt="$w/ca-bundle.crt"
  if [ -s "$D/.state/artio-orchestra/bus-public.host" ]; then
    echo "the bus's CA bundle changed: run cloud/aws/bus-agent-secrets.sh for every agent in another cluster"
  fi
fi
if [ -f "$w/leaf-renewed" ]; then
  put artio-orchestra-bus-tls secret tls artio-orchestra-bus-tls --cert="$w/tls.crt" --key="$w/tls.key"
  "$KUBECTL" -n $NS annotate secret artio-orchestra-bus-tls --overwrite "artio-orchestra/sans=$SANS" >/dev/null
  # The server reads its certificate at start (an init container copies the
  # key so PostgreSQL will accept it): a running bus is restarted onto it.
  if "$KUBECTL" -n $NS get deployment artio-orchestra-bus >/dev/null 2>&1; then
    "$KUBECTL" -n $NS rollout restart deployment/artio-orchestra-bus >/dev/null
    "$KUBECTL" -n $NS rollout status deployment/artio-orchestra-bus --timeout=180s
  fi
fi
