#!/bin/sh
# A kubectl stand-in for bus-renew-test.sh: Secrets are directories under
# $STUB_STATE/secrets/<name>/ (rv, sans, data/<key> holding base64), and
# every call that would change the cluster is appended to $STUB_STATE/writes.
#
#   STUB_FAIL_READ=<secret>:<forbidden|timeout|server>  that read fails so
#   STUB_RACE=<secret>  another renewal changes <secret> once bus-renew.sh has
#                       read the last of the three
set -eu
S=$STUB_STATE/secrets
mkdir -p "$S"
[ "${1:-}" = "-n" ] && shift 2
verb=$1; shift

b64() { base64 < "$1" | tr -d '\n'; }
bump() { echo $(( $(cat "$S/$1/rv") + 1 )) > "$S/$1/rv"; }

case $verb in
get)
  kind=$1 name=$2
  if [ "$kind" = deployment ]; then [ -f "$STUB_STATE/deployment" ]; exit; fi
  case ${STUB_FAIL_READ:-} in
  "$name":forbidden) echo "Error from server (Forbidden): secrets \"$name\" is forbidden: User cannot get resource" >&2; exit 1 ;;
  "$name":timeout) echo "Unable to connect to the server: dial tcp 10.0.0.1:443: i/o timeout" >&2; exit 1 ;;
  "$name":server) echo "Error from server (InternalError): an error on the server (\"\") has prevented the request from succeeding" >&2; exit 1 ;;
  esac
  [ -d "$S/$name" ] || { echo "Error from server (NotFound): secrets \"$name\" not found" >&2; exit 1; }
  tmpl=$(printf '%s\n' "$@" | sed -n 's/^jsonpath=//p')
  printf '%s\n' "$(cat "$S/$name/rv")"
  cat "$S/$name/sans" 2>/dev/null || true; echo
  printf '%s' "$tmpl" | grep -oE '\.data\.[^}]+' | sed 's/^\.data\.//; s/\\\././g' | while read -r k; do
    cat "$S/$name/data/$k" 2>/dev/null || true; echo
  done
  if [ "$name" = artio-orchestra-bus-ca ] && [ -n "${STUB_RACE:-}" ]; then bump "$STUB_RACE"; fi
  ;;
create)
  if [ "$1" = -f ]; then
    f=$2; name=$(sed -n 's/^  name: //p' "$f")
    [ ! -d "$S/$name" ] || { echo "Error from server (AlreadyExists): secrets \"$name\" already exists" >&2; exit 1; }
    mkdir -p "$S/$name/data"; echo 1 > "$S/$name/rv"
    sed -n 's/^    \([^:]*\): \(.*\)$/\1 \2/p' "$f" | while read -r k v; do printf '%s' "$v" > "$S/$name/data/$k"; done
    echo "create $name" >> "$STUB_STATE/writes"; exit 0
  fi
  # create secret generic|tls NAME ... --dry-run=client -o yaml
  type=$2 name=$3; shift 3
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\ndata:\n' "$name"
  for a in "$@"; do
    case $a in
    --from-file=*) kv=${a#--from-file=}; printf '    %s: %s\n' "${kv%%=*}" "$(b64 "${kv#*=}")" ;;
    --cert=*) printf '    tls.crt: %s\n' "$(b64 "${a#--cert=}")" ;;
    --key=*) printf '    tls.key: %s\n' "$(b64 "${a#--key=}")" ;;
    esac
  done
  : "$type"
  ;;
replace)
  f=$2; name=$(sed -n 's/^  name: //p' "$f"); rv=$(sed -n 's/^  resourceVersion: "\(.*\)"$/\1/p' "$f")
  [ -d "$S/$name" ] || { echo "Error from server (NotFound): secrets \"$name\" not found" >&2; exit 1; }
  [ "$rv" = "$(cat "$S/$name/rv")" ] || { echo "Error from server (Conflict): Operation cannot be fulfilled on secrets \"$name\": the object has been modified" >&2; exit 1; }
  rm -rf "$S/$name/data"; mkdir "$S/$name/data"; rm -f "$S/$name/sans"; bump "$name"
  sed -n 's/^    \([^:]*\): \(.*\)$/\1 \2/p' "$f" | while read -r k v; do printf '%s' "$v" > "$S/$name/data/$k"; done
  echo "replace $name" >> "$STUB_STATE/writes"
  ;;
annotate)
  name=$2; for a in "$@"; do case $a in artio-orchestra/sans=*) printf '%s' "${a#artio-orchestra/sans=}" > "$S/$name/sans" ;; esac; done
  bump "$name"; echo "annotate $name" >> "$STUB_STATE/writes"
  ;;
rollout)
  echo "rollout $1" >> "$STUB_STATE/writes"
  ;;
*) echo "kubectl-stub: unexpected $verb $*" >&2; exit 1 ;;
esac
