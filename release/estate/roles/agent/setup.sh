#!/bin/sh
# Make this source host an Artio Orchestra Agent.
#
# The Agent takes this host's jobs from the Master's bus, runs them here and
# reports how they ended, with the evidence each one wrote signed by a key
# that was made on this host. It opens no port: it calls the Master's bus, over
# TLS, with this host's estate certificate.
#
# It runs the published Agent image, which holds Python and nothing else: no
# shell, no artio tools. The tools are static binaries, so the container is
# given the source role's own (/opt/xogta/source/current) and a job runs them there.
# What else a job can see is what start.sh mounts: the work area read-only, a
# directory of its own to write, the contracts read-only, and copies of the
# source's credentials that the Agent's account can read.
#
# Under /etc/xogta/agent:
#
#   signing-key.pem       Ed25519, made here on the first install, root's
#   signing-key.pub.pem   its public half, which estate.sh collects
#   bus-dsn               this host's role on the Master's bus
#   source-secrets/, tls/ the credentials a job reads, the Agent's
set -eu

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is copied beside this script in the role archive (package-estate.sh), so it is not at this path in the repo
. "$here/lib.sh"

need_root
os_check

: "${XOGTA_ESTATE_CONF:=/etc/xogta/estate.conf}"
# shellcheck disable=SC1090 # the estate description install.sh passes in XOGTA_ESTATE_CONF; its path is known only at install time
. "$XOGTA_ESTATE_CONF"
: "${THIS_NAME:?estate.conf must set THIS_NAME (run estate.sh init and push with this release)}"
: "${ESTATE_NAME:?estate.conf must set ESTATE_NAME}"
: "${ARTIO_ORCHESTRA_BIND_IP:?estate.conf must say where Orchestra is}"
[ -r /etc/xogta/source.env ] || fail "no /etc/xogta/source.env: an Agent runs a source host's jobs, so install the source role first"
# shellcheck disable=SC1091 # /etc/xogta/secrets.env exists only on an installed host (estate.sh writes it)
. /etc/xogta/secrets.env
# Named for the host, because the orchestra host holds every Agent's; this
# host holds one.
DB_PASS=$(sed -n 's/^ORCHESTRA_AGENT_PASS_[A-Z0-9_]*=//p' /etc/xogta/secrets.env)
[ -n "$DB_PASS" ] || fail "secrets.env has no ORCHESTRA_AGENT_PASS_* (estate.sh init and push write it)"
WORK=${SOURCE_WORK_DIR:-/srv/xogta}
TLS=/etc/xogta/tls
A=/etc/xogta/agent
tag=${ARTIO_ORCHESTRA_IMAGE_TAG:-$(cat "$here/orchestra-image-tag" 2>/dev/null || true)}
[ -n "$tag" ] || fail "no image tag: the archive has no orchestra-image-tag and ARTIO_ORCHESTRA_IMAGE_TAG is not set"
IMAGE=ghcr.io/xogtatech/artio-orchestra-agent:$tag

# The Agent that is here may be from before v1.7.0, with a job at work. A stop would cut it (agent_idle in lib.sh).
STOP_LIMIT=600
agent_idle

step "packages"
pkg_install ca-certificates openssl python3
docker_install

step "image"
# As the orchestra role takes the Master's: a tarball in /opt/xogta/images for
# a host with no route to the registry, else the public image.
for t in /opt/xogta/images/*.tar; do
	[ -e "$t" ] || continue
	say "loading $(basename "$t")"
	docker load -q -i "$t" >/dev/null
done
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull -q "$IMAGE" >/dev/null ||
	fail "could not pull $IMAGE; put a docker save of it in /opt/xogta/images"
# The registry's digest, or for a loaded tarball the image's own id: the job's
# evidence names it.
digest=$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$IMAGE" | sed -n 's/.*@//p' | sed -n 1p)
[ -n "$digest" ] || digest=$(docker image inspect -f '{{.Id}}' "$IMAGE")
say "$IMAGE ($digest)"

step "signing key"
# The key that signs this host's evidence never leaves it, and is root's: the
# Agent reads it once, at start, through a pipe (start.sh), so a job, which
# runs as the Agent's own user, has no file to read it from.
ensure_user artio-agent
uid=$(id -u artio-agent) gid=$(id -g artio-agent)
install -d -m 0755 "$A"
if [ -s "$A/signing-key.pem" ]; then
	say "keeping the signing key already in $A"
else
	(umask 077; openssl genpkey -algorithm ed25519 -out "$A/signing-key.new") || fail "could not make a signing key"
	mv -f "$A/signing-key.new" "$A/signing-key.pem"
fi
chmod 0400 "$A/signing-key.pem"
openssl pkey -in "$A/signing-key.pem" -pubout -out "$A/signing-key.pub.pem"
chmod 0644 "$A/signing-key.pub.pem"
say "public key sha256:$(openssl pkey -pubin -in "$A/signing-key.pub.pem" -outform DER | openssl dgst -sha256 | sed 's/.*= *//')"

step "credentials"
# agent_put <file> <value>: 0400, whole or not at all.
agent_put() {
	(umask 077; printf '%s\n' "$2" >"$1.new")
	chmod 0400 "$1.new"
	mv -f "$1.new" "$1"
}
agent_put "$A/bus-dsn" "postgresql://agent_$THIS_NAME:$DB_PASS@$ARTIO_ORCHESTRA_BIND_IP:${ARTIO_ORCHESTRA_BUS_TLS_PORT:-30432}/artio-orchestra?sslmode=verify-full&sslrootcert=$TLS/ca.pem&sslcert=$TLS/host.crt&sslkey=$TLS/host.key&connect_timeout=10&keepalives_idle=30&keepalives_interval=10&keepalives_count=3&tcp_user_timeout=60000"
# What the source's jobs read, again, for the Agent's user: the container sees
# these where the host has the originals, so source.env's paths hold in it. A
# contract names a DSN and a catalog's keys by file, so the ones the source
# role holds another way are written out as files too.
# They take the place of the ones that are there once the Agent has stopped: a job that runs has those until it ends.
rm -rf "${A:?}"/new.*
new=$(mktemp -d "$A/new.XXXXXX")
mkdir "$new/source-secrets" "$new/tls"
cp /etc/xogta/source-secrets/* "$new/source-secrets/"
cp "$TLS/ca.pem" "$TLS/host.crt" "$TLS/host.key" "$new/tls/"
dsn=$(sed -n "s/^XOGTA_SOURCE_DSN='\(.*\)'\$/\1/p" /etc/xogta/source.env)
[ -z "$dsn" ] || agent_put "$new/source-secrets/source-dsn" "$dsn"
if [ -n "${S3_ACCESS_KEY:-}" ]; then
	agent_put "$new/source-secrets/s3-access-key" "$S3_ACCESS_KEY"
	agent_put "$new/source-secrets/s3-secret-key" "$S3_SECRET_KEY"
fi
chmod 0400 "$new"/*/*
chmod 0700 "$new"/*
chown -R "$uid:$gid" "$new"/*

step "jobs"
# results/orchestra is under results, so harvest brings home what the jobs
# wrote: artio-run's state and evidence, and the Agent's log of each run.
OUT=$WORK/results/orchestra
install -d -m 0755 "$WORK/results"
install -d -m 0750 -o "$uid" -g "$gid" "$OUT"
as_owner_of "$OUT" install -d -m 0750 "$OUT/state" "$OUT/logs"
install -d -m 0755 /etc/xogta/contracts
if [ -n "${TARGET_BIND_IP:-}" ] && [ ! -e /etc/xogta/contracts/catalogs.json ]; then
	# The estate's object store, with a catalog of this host's own: the target's
	# catalog is a file on the target, which a job here cannot commit to.
	cat >/etc/xogta/contracts/catalogs.json <<CATALOGS
{
  "estate": {
    "kind": "sql",
    "warehouse": "s3://${S3_BUCKET:-landing}/$THIS_NAME",
    "access": "readwrite",
    "properties": {
      "uri": "file:$OUT/catalog.db",
      "sql.driver": "sqlite",
      "sql.dialect": "sqlite",
      "s3.endpoint": "https://$TARGET_BIND_IP:${S3_PORT:-9000}",
      "s3.path-style-access": "true",
      "s3.region": "us-east-1"
    },
    "propertiesRef": {
      "s3.access-key-id": "file:/etc/xogta/source-secrets/s3-access-key",
      "s3.secret-access-key": "file:/etc/xogta/source-secrets/s3-secret-key"
    }
  }
}
CATALOGS
fi

step "agent"
agent_idle # one can have begun since
# Until the Agent has stopped nothing is changed that a job of it can still open. However this ends from here on, an Agent is started again:
# also when nobody reads any more what it says, as after the operator's connection was lost during the wait.
trap 'systemctl start xogta-orchestra-agent.service' EXIT; trap 'exit 1' HUP INT TERM PIPE
systemctl stop xogta-orchestra-agent.service >/dev/null 2>&1 & stops=$! stop_n=0
while kill -0 "$stops" 2>/dev/null; do
	[ $((stop_n % 30)) != 5 ] || { stop_j=$(agent_jobs 2>/dev/null | paste -sd, - | sed 's/,/, /g'); [ -z "$stop_j" ] || say "the Agent takes no new job, and lets this one end, which can take $((STOP_LIMIT / 60)) minutes: $stop_j"; }
	sleep 1; stop_n=$((stop_n + 1))
done
wait "$stops" || true
mkdir "$new/was"
for d in source-secrets tls; do [ ! -e "$A/$d" ] || mv "$A/$d" "$new/was/"; mv "$new/$d" "$A/"; done
rm -rf "$new"
# No value here is a secret; the two that are reach the container as files.
cat >"$A/container.env" <<ENV
ARTIO_ORCHESTRA_AGENT_ID=$THIS_NAME
ARTIO_ORCHESTRA_TENANT_ID=$ESTATE_NAME
ARTIO_ORCHESTRA_PROJECT_ID=$THIS_NAME
ARTIO_ORCHESTRA_CHILD_AIRFLOW_REF=none
ARTIO_ORCHESTRA_REPOSITORY_ROOT=/app
ARTIO_ORCHESTRA_TRANSPORT=postgres
ARTIO_ORCHESTRA_BUS_DATABASE_FILE=/run/artio-orchestra/bus-dsn
ARTIO_ORCHESTRA_GOVERNANCE_SIGNING_KEY=/run/artio-orchestra/signing-key
ARTIO_ORCHESTRA_AGENT_LOG_DIRECTORY=$OUT/logs
ARTIO_ORCHESTRA_JSON_LOGGING=true
ARTIO_ORCHESTRA_STOP_LIMIT_SECONDS=$STOP_LIMIT
ENV
cat >"$A/agent.env" <<ENV
IMAGE=$IMAGE
IMAGE_DIGEST=$digest
AGENT_USER=$uid:$gid
WORK=$WORK
OUT=$OUT
ENV
install_unit xogta-orchestra-agent.service <<UNIT
[Unit]
Description=Artio Orchestra Agent
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
# A container can outlive the client that started it. It is stopped like any other, with its jobs, and not killed.
ExecStartPre=-/usr/bin/docker stop -t $((STOP_LIMIT + 60)) xogta-orchestra-agent
ExecStartPre=-/usr/bin/docker rm -f xogta-orchestra-agent
ExecStart=/bin/sh /opt/xogta/agent/current/role/start.sh
# The Agent takes no new job then, lets the ones that run end, for $STOP_LIMIT seconds at most, and reports them. A second signal would end them, so Docker
# waits longer than the Agent, and systemd longer than Docker. No KillMode: the jobs are in the container's own group.
ExecStop=-/usr/bin/docker stop -t $((STOP_LIMIT + 60)) xogta-orchestra-agent
TimeoutStopSec=$((STOP_LIMIT + 90))
TimeoutStartSec=$((STOP_LIMIT + 150))
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT
systemctl restart xogta-orchestra-agent.service
trap - EXIT HUP INT TERM PIPE

step "ready"
# The image's own probe: the Agent has gone round its loop, so it holds the
# bus, has sent a heartbeat and is asking for work.
ok=no
for _ in $(seq 1 60); do
	if docker exec xogta-orchestra-agent python -m artio_orchestra_core.health /tmp/artio-orchestra-ready 60 >/dev/null 2>&1; then ok=yes; break; fi
	sleep 2
done
if [ "$ok" != yes ]; then
	journalctl -u xogta-orchestra-agent -n 30 --no-pager || true
	fail "the Agent is not taking work from the Master at $ARTIO_ORCHESTRA_BIND_IP (its log is above)"
fi
say "done: agent $THIS_NAME. Give it a job with:  sh estate.sh job $THIS_NAME <contract.yaml>"
