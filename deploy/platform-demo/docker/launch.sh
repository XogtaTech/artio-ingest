#!/bin/sh
# The one command, the same on a Mac, on Windows and on Linux:
#
#   docker run --rm --privileged -v /var/run/docker.sock:/var/run/docker.sock ghcr.io/xogtatech/artio-demo
#
# entrypoint.sh runs this when it is given the machine's Docker. It looks whether the
# demo can run here, takes away what an earlier one left, picks free ports, starts the
# demo in a container of its own (artio-demo), shows it at work, and ends when it is
# ready to look at. After the image name:
#
#   (nothing)    the quickest run: one database, one onboarding set, one day
#   all          every database this machine can run, both sets, two days (hours)
#   stop         stops the demo; what it downloaded stays for the next time
#   remove       stops it and removes its data and downloads
#   --option ..  run-all.sh's own options, as they are
set -u
NAME=${ARTIO_DEMO_NAME:-artio-demo}; VOLUME=$NAME-docker
QUICK="--sources postgres --sets bank --days 1 --customers 10000"
say() { echo "artio-demo: $*"; }
stop() { say "$*" >&2; exit 1; }

docker info >/dev/null 2>&1 || stop "Docker does not answer. Start it, and run the same command again."
state=$(docker ps -a --filter "name=^/?$NAME\$" --format '{{.State}}'); state=${state:-none}
if [ "$state" != none ] && [ "$(docker inspect -f '{{index .Config.Labels "io.xogtatech.artio.demo"}}{{.Path}}{{.Args}}' "$NAME" | grep -c artio-demo)" = 0 ]; then
  stop "there is a container called $NAME that is not this demo. Rename or remove it, and run the same command again."
fi

case ${1:-} in
  stop|remove)
    [ "$state" = none ] || { docker stop -t 60 "$NAME" >/dev/null 2>&1; docker rm -f -v "$NAME" >/dev/null 2>&1; }
    if [ "$1" = stop ]; then say "stopped. The same command without \"stop\" starts it again."
    else
      docker volume rm "$VOLUME" >/dev/null 2>&1
      say "stopped, and its data and downloads are removed. What is left is this image: docker rmi ghcr.io/xogtatech/artio-demo"
    fi
    exit 0 ;;
  all) shift; set -- "$@" ;;
  "") # shellcheck disable=SC2086 # the options, one word each
    set -- $QUICK ;;
  -*) ;;
  *) stop "\"$1\" is not one of: all, stop, remove, or an option such as --sources (--help lists them)." ;;
esac

follow() { # shows the demo's lines from its start until it is ready, or has ended
  docker logs -f "$NAME" 2>&1 &
  lines=$!
  trap 'kill $lines 2>/dev/null; echo; say "it goes on by itself. The same command shows it again, and with stop it ends."; exit 0' INT TERM
  while [ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" = true ]; do
    docker logs --tail 3 "$NAME" 2>&1 | grep -q '^artio-demo: ready' && break
    sleep 2
  done
  sleep 1; kill $lines 2>/dev/null
  docker logs "$NAME" 2>&1 | grep -q '^  every step passed'
}

if [ "$state" = running ]; then
  say "it is here already. This is that run; for a new one, add the word stop first."
  follow; exit $?
fi
[ "$state" = none ] || docker rm -f -v "$NAME" >/dev/null

# Can it run here?
case $(docker info -f '{{.SecurityOptions}}') in *rootless*) stop "this Docker runs without root, and the demo needs a Docker that has it (it runs a Docker of its own)." ;; esac
mem=$(( $(docker info -f '{{.MemTotal}}') / 1048576 ))
if [ "$mem" -lt 7150 ]; then
  say "Docker has $mem MB of memory, and the demo needs 8 GB; 12 GB is better. Give it more, and run the same command again:" >&2
  echo "  Docker Desktop: Settings > Resources > Memory" >&2
  echo "  Docker Desktop or Docker in WSL 2, on Windows: memory=12GB under [wsl2] in %UserProfile%\\.wslconfig, then wsl --shutdown" >&2
  echo "  Colima: colima stop && colima start --cpu 4 --memory 12 --disk 100" >&2
  exit 1
fi
need=15; docker volume inspect "$VOLUME" >/dev/null 2>&1 && need=6
[ "$*" = "$QUICK" ] || need=0 # run-all.sh reckons it for what was chosen
free=$(df -Pk / | awk 'NR == 2 {print int($4 / 1048576)}')
[ "$free" -ge "$need" ] || stop "Docker has $free GB of disk free, and this run needs $need GB. Free some (docker image ls shows what is there; on Docker Desktop, Settings > Resources > Disk), and run the same command again."

# Ports: the usual one, or one that nothing on this machine answers at.
taken() { # a container, or a program on the machine itself, as Docker's host name reaches it
  case " ${ARTIO_TAKEN:-} " in *" $1 "*) return 0 ;; esac # what demo.sh or demo.ps1 saw
  docker ps --format '{{.Ports}}' | grep -q ":$1->" && return 0
  python3 -c 'import socket, sys
try: socket.create_connection((sys.argv[1], int(sys.argv[2])), 2).close()
except OSError: sys.exit(1)' "${HOST_NAME:-host.docker.internal}" "$1"
}
given=" "; ports=""; moved=""
pick() { # <variable> <port>: into ports, and what moved into moved
  p=$2
  while case $given in *" $p "*) true ;; *) taken "$p" ;; esac; do
    [ "$p" = "$2" ] && p=$((p + 10000)) || p=$((p + 1)) # 3000 becomes 13000, and its neighbours stay
  done
  given="$given$p "; ports="$ports -e $1=$p -p 127.0.0.1:$p:$p"
  [ "$p" = "$2" ] || moved="$moved $2->$p"
}
image=$(docker inspect -f '{{.Image}}' "$(hostname)" 2>/dev/null) || image=ghcr.io/xogtatech/artio-demo
try=0; skip=0
while :; do
  given=" "; ports=""; moved=""
  for e in ARTIO_INGEST_UI_PORT:5173 ARTIO_ORCHESTRA_UI_PORT:5174 ARTIO_ETL_UI_PORT:5175 ARTIO_GRAFANA_PORT:3000 ARTIO_MARQUEZ_WEB_PORT:3001; do
    pick "${e%:*}" $((${e#*:} + skip))
  done
  # shellcheck disable=SC2086 # one word each
  if err=$(docker run -d --privileged --name "$NAME" --label io.xogtatech.artio.demo=artio-demo -v "$VOLUME:/var/lib/docker" $ports -e ARTIO_DEMO_ONE_COMMAND=1 "$image" "$@" 2>&1); then break; fi
  docker rm -f -v "$NAME" >/dev/null 2>&1
  # Held by something that answers nobody: Docker says so, and all five move.
  try=$((try + 1))
  case $err in *port*|*address*in*use*) [ $try -le 5 ] && { skip=$((skip + 100)); continue; } ;; esac
  stop "Docker could not start it: $err"
done
[ -z "$moved" ] || say "ports in use here, so moved:$moved"
say "started. It takes about 15 minutes, longer on a slow connection: most of the first run is downloads."
follow
rc=$?
[ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" = true ] || rc=1
exit $rc
