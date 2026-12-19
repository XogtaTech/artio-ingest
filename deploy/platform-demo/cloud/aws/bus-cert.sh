#!/bin/sh
# The bus's certificates, in a directory: issue what is missing, renew what is
# close to expiry, and leave everything else alone. Only openssl; the cluster
# side (Secrets, the restart) is bus-renew.sh.
#
#   cloud/aws/bus-cert.sh DIR SANS
#
# DIR holds:
#   ca.crt ca.key          the CA that signs the server's certificate
#   next.crt next.key      the CA that will replace it, during a rotation
#   next.since             when that rotation began (seconds since the epoch)
#   previous.crt           the CA it replaced, until that CA expires
#   tls.crt tls.key sans   the server's certificate, its key, its names
#   ca-bundle.crt          what clients trust: ca, next and previous
#
# The server's certificate is reissued from the same CA when it is within
# BUS_CERT_RENEW_DAYS (30) of expiry, when SANS changes, or when the CA did,
# so a client holding the bundle keeps verifying across renewals. The CA
# lives BUS_CA_DAYS (3650). Within BUS_CA_RENEW_DAYS (365) of its expiry a
# next CA is made and published in the bundle beside it; the server goes on
# presenting a certificate from the current CA for BUS_CA_OVERLAP_DAYS (30),
# time to give every remote agent the new bundle (bus-agent-secrets.sh), and
# only then is the next CA promoted and the server's certificate reissued
# from it. The old CA stays in the bundle until it expires.
#
# Writes DIR/leaf-renewed when the server's certificate changed and
# DIR/bundle-changed when the bundle did; prints no key.
set -eu
DIR=${1:?usage: bus-cert.sh DIR SANS}; SANS=${2:?usage: bus-cert.sh DIR SANS}
DAY=86400
LEAF_DAYS=${BUS_CERT_DAYS:-365}; RENEW_DAYS=${BUS_CERT_RENEW_DAYS:-30}
CA_DAYS=${BUS_CA_DAYS:-3650}; CA_RENEW_DAYS=${BUS_CA_RENEW_DAYS:-365}; CA_OVERLAP_DAYS=${BUS_CA_OVERLAP_DAYS:-30}
umask 077
cd "$DIR"
rm -f leaf-renewed bundle-changed

# valid FILE SECONDS: the certificate exists and is still valid SECONDS from now.
valid() { [ -s "$1" ] && openssl x509 -noout -checkend "$2" -in "$1" >/dev/null 2>&1; }
# new_ca NAME: a self-signed P-256 CA in NAME.crt and NAME.key. The time in
# the name keeps two CAs in one bundle apart.
new_ca() {
  openssl req -x509 -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days "$CA_DAYS" \
    -subj "/CN=artio-orchestra bus CA $(date -u +%Y%m%dT%H%M%SZ)" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$1.key" -out "$1.crt" 2>/dev/null
}
why=
if ! valid ca.crt 0 || [ ! -s ca.key ]; then
  # No CA whose key we hold (a first run, or a bus from before the key was
  # kept): a new one. A still-valid old CA stays trusted beside it.
  if valid ca.crt 0 && [ ! -s previous.crt ]; then mv ca.crt previous.crt; fi
  rm -f ca.crt ca.key next.crt next.key next.since
  new_ca ca; why="a new CA"
  echo "bus CA: issued"
elif [ -s next.crt ]; then
  since=$(cat next.since 2>/dev/null || echo 0)
  if [ $(( $(date +%s) - since )) -ge $(( CA_OVERLAP_DAYS * DAY )) ] || ! valid ca.crt $(( RENEW_DAYS * DAY )); then
    mv ca.crt previous.crt; mv next.crt ca.crt; mv next.key ca.key; rm -f next.since
    why="the next CA was promoted"
    echo "bus CA: the next CA is now the signing CA; the old one stays trusted until it expires"
  fi
elif ! valid ca.crt $(( CA_RENEW_DAYS * DAY )); then
  new_ca next; date +%s > next.since
  echo "bus CA: rotation begun; the next CA is in the bundle, give it to every remote agent within $CA_OVERLAP_DAYS days"
fi
valid previous.crt 0 || rm -f previous.crt

# The server's certificate.
[ -n "$why" ] || [ "$(cat sans 2>/dev/null || true)" = "$SANS" ] || why="its names changed"
[ -n "$why" ] || { [ -s tls.key ] && valid tls.crt $(( RENEW_DAYS * DAY )); } || why="it is within $RENEW_DAYS days of expiry"
[ -n "$why" ] || openssl verify -CAfile ca.crt tls.crt >/dev/null 2>&1 || why="the CA did not issue it"
if [ -n "$why" ]; then
  CN=$(printf '%s' "$SANS" | sed 's/^DNS://; s/,.*//')
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$CN" -keyout tls.key.new -out tls.csr 2>/dev/null
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\nkeyUsage=critical,digitalSignature\nbasicConstraints=critical,CA:FALSE\n' "$SANS" > tls.ext
  openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days "$LEAF_DAYS" -extfile tls.ext -out tls.crt.new 2>/dev/null
  mv tls.key.new tls.key; mv tls.crt.new tls.crt; rm -f tls.csr tls.ext ca.srl
  printf '%s' "$SANS" > sans; : > leaf-renewed
  echo "bus certificate: issued because $why; valid until $(openssl x509 -noout -enddate -in tls.crt | sed 's/^notAfter=//')"
else
  echo "bus certificate: kept; valid until $(openssl x509 -noout -enddate -in tls.crt | sed 's/^notAfter=//')"
fi

# What clients trust.
cat ca.crt > ca-bundle.crt.new
[ ! -s next.crt ] || cat next.crt >> ca-bundle.crt.new
[ ! -s previous.crt ] || cat previous.crt >> ca-bundle.crt.new
if cmp -s ca-bundle.crt.new ca-bundle.crt 2>/dev/null; then rm -f ca-bundle.crt.new
else mv ca-bundle.crt.new ca-bundle.crt; : > bundle-changed; echo "bus CA bundle: changed ($(grep -c 'BEGIN CERTIFICATE' ca-bundle.crt) CAs)"; fi
