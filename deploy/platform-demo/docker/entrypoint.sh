#!/bin/sh
# The demo image's entrypoint: start the container's own Docker engine, run
# the whole demo unattended (run-all.sh, with the options given to `docker
# run`), then keep the estate up for a person to look at until the container
# is stopped, when the estate is brought down with it.
set -u
D=/artio/artio-ingest/deploy/platform-demo
cd "$D" || exit 1

case "${1:-}" in
  -h|--help) sed -n 2,30p ./run-all.sh; exit 0 ;;
esac

# cgroup v2: an engine inside a container can limit what it starts (the
# keyring daemon runs with --memory) only once the container's own processes
# are in a child group and the controllers are handed down; as Docker's own
# dind image does. Without it: "unable to apply cgroup configuration".
if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
  mkdir -p /sys/fs/cgroup/init
  xargs -rn1 < /sys/fs/cgroup/cgroup.procs > /sys/fs/cgroup/init/cgroup.procs 2>/dev/null || :
  sed -e 's/ / +/g' -e 's/^/+/' < /sys/fs/cgroup/cgroup.controllers > /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null || :
fi

# The Db2 build compiles artio-extract against IBM's driver, so it needs Go,
# which the image leaves out for everyone who does not ask for Db2. Fetched
# here, checked against go.dev's published checksum.
case " $* " in *" --accept-db2-licence "*)
  if ! command -v go >/dev/null 2>&1; then
    echo "artio-demo: fetching Go ${GO_VERSION} for the Db2 build"
    arch=$(dpkg --print-architecture); f="go${GO_VERSION}.linux-${arch}.tar.gz"
    ( cd /tmp && curl -fsSLO "https://go.dev/dl/$f" &&
      curl -fsSL "https://go.dev/dl/?mode=json&include=all" |
        python3 -c "import json,sys; f='$f'; print(next(x['sha256'] for r in json.load(sys.stdin) for x in r['files'] if x['filename']==f) + '  ' + f)" |
        sha256sum -c - >/dev/null && tar -C /usr/local -xzf "$f" && rm -f "$f" ) ||
      { echo "artio-demo: could not fetch Go for the Db2 build" >&2; exit 1; }
  fi ;;
esac

echo "artio-demo: starting the container's Docker engine"
# A container started again (docker restart, or stop then start) keeps the
# last engine's pid files, and dockerd refuses to start beside a pid that is
# now some other process's.
rm -f /var/run/docker.pid /var/run/docker/containerd/containerd.pid
dockerd > /var/log/dockerd.log 2>&1 &
for _ in $(seq 1 60); do docker info >/dev/null 2>&1 && break; sleep 1; done
if ! docker info >/dev/null 2>&1; then
  echo "artio-demo: Docker did not start inside the container. Run it with --privileged (README.md); the engine said:" >&2
  tail -15 /var/log/dockerd.log >&2
  exit 1
fi

# Marquez, the lineage service, publishes x86-64 images only. Docker Desktop
# and Colima run those anywhere (Rosetta or QEMU); an Arm Linux host without
# x86-64 emulation cannot, and Marquez would never start. Asked once, here,
# rather than found out in phase 1.
if [ "$(uname -m)" != x86_64 ] && ! docker run --rm --platform linux/amd64 busybox:1.37 true >/dev/null 2>&1; then
  echo "artio-demo: this $(uname -m) machine cannot run x86-64 images, and Marquez (lineage) publishes no other." >&2
  echo "  Install x86-64 emulation once on the host, then run the demo again:" >&2
  echo "    docker run --privileged --rm tonistiigi/binfmt --install amd64" >&2
  exit 1
fi

stop() {
  echo "artio-demo: stopping the estate"
  ./estate.sh 0 >/dev/null 2>&1
  kill "$(pidof dockerd)" 2>/dev/null
  exit 0
}
trap stop TERM INT

./run-all.sh "$@"
rc=$?

[ -f ./.state/ports.env ] && . ./.state/ports.env
echo
echo "artio-demo: the estate stays up until this container stops (docker stop artio-demo)."
echo "  authoring console  http://localhost:${ARTIO_INGEST_UI_PORT:-5173}"
echo "  orchestra console  http://localhost:${ARTIO_ORCHESTRA_UI_PORT:-5174}"
echo "  etl editor         http://localhost:${ARTIO_ETL_UI_PORT:-5175}"
echo "  grafana            http://localhost:${ARTIO_GRAFANA_PORT:-3000}"
echo "  lineage (Marquez)  http://localhost:${ARTIO_MARQUEZ_WEB_PORT:-3001}"
[ $rc = 0 ] || echo "artio-demo: some steps failed (above); their logs are in $D/.run-all/ (docker exec artio-demo ls $D/.run-all)"
while :; do sleep 3600 & wait $!; done
