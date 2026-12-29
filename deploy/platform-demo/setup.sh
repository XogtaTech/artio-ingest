#!/bin/sh
# Everything the demo runs that is not a container, made once on a fresh
# machine: the command-line tools, the two Python environments and the three
# consoles' packages. Safe to run again: what is already there and working is
# kept, and an environment that no longer runs (moved or half-built) is made
# again.
#
#   ./setup.sh                      # tools into ~/.artio/bin
#   ARTIO_BIN=/some/dir ./setup.sh
#   ./setup.sh --reassign-ports     # with the estate stopped (./estate.sh 0):
#                                   # move any recorded port another program
#                                   # has taken since
#
# First it chooses the host ports (ports.sh): every port the demo publishes
# or listens on is checked, one this machine already uses is moved to the
# next free one, and the choices are kept in .state/ports.env, which every
# later step reads.
#
# Needs Go, Python 3.9 or later, Node with npm, Docker (Colima or Docker
# Desktop, with at least 8 GB for its VM), and the platform's nine checkouts
# side by side in one directory, as the artio repository's submodules lay them
# out: artio-ingest (this repository), artio-etl, artio-orchestra,
# artio-keyring, artio-custody, artio-dr, mainframego (the mainframe decoding
# library artio-extract, artio-decode, artio-etl and mainframeconv build
# against), mainframeconv and thriftsasl (artio-dr's metastore transport).
#
# The tools are the six release/package.sh ships, so a demo built from source
# runs what a customer installs, and artio-drd and mainframeconv, which the
# demo's DR stage (dr/dr.sh) and the EHR set's EBCDIC check run. With a release installed instead
# (release/install.sh), set ARTIO_SKIP_TOOLS=1: register.py finds the tools on
# PATH, or in ARTIO_BIN.
set -eu
cd "$(dirname "$0")"
REASSIGN=""
for a in "$@"; do
  case "$a" in
    --reassign-ports) REASSIGN=--reassign ;;
    *) echo "setup.sh: unknown argument $a (the only one is --reassign-ports)" >&2; exit 2 ;;
  esac
done
INGEST=$(cd ../.. && pwd); ESTATE=$(cd "$INGEST/.." && pwd)
BIN=${ARTIO_BIN:-$HOME/.artio/bin}
PY=${PYTHON:-python3}

need() { command -v "$1" >/dev/null 2>&1 || { echo "setup.sh: $1 is not on PATH; $2" >&2; exit 2; }; }
need "$PY" "install Python 3.9 or later"
need npm "install Node.js 20 or later (it brings npm)"
# Playwright, which the UI journeys click with, needs Node 20; Ubuntu 24.04's
# own package is 18. Said here, before anything is built, not at the end.
node_major=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
if [ "$node_major" -lt 20 ]; then
  echo "setup.sh: Node.js $(node --version 2>/dev/null) is too old; the demo needs 20 or later (nodejs.org, or nvm; no root needed)" >&2
  exit 2
fi
missing=""
for r in artio-etl artio-orchestra artio-keyring artio-custody artio-dr mainframego mainframeconv thriftsasl; do [ -d "$ESTATE/$r" ] || missing="$missing $r"; done
[ -z "$missing" ] || { echo "setup.sh: missing beside artio-ingest in $ESTATE:$missing; clone them there" >&2; exit 2; }

# ARTIO_IMAGE_BUILD=1 is the demo image being built (docker/Dockerfile): no
# Docker engine runs there, and the ports are the running container's to
# choose, so both are left to the setup.sh the container runs when it starts.
if [ "${ARTIO_IMAGE_BUILD:-0}" != 1 ]; then
# Docker: the estate's services run in its VM. Phase 2 (Oracle and Artio
# Keyring) is the largest at about 7 GB, so a smaller VM is stopped here
# rather than half way through a day.
need docker "install Colima (brew install colima docker docker-compose) or Docker Desktop"
docker info >/dev/null 2>&1 || { echo "setup.sh: Docker is installed but not running; start it (colima start --cpu 4 --memory 8, or open Docker Desktop)" >&2; exit 2; }
docker compose version >/dev/null 2>&1 || command -v docker-compose >/dev/null 2>&1 ||
  { echo "setup.sh: Docker Compose is missing; brew install docker-compose, or use Docker Desktop" >&2; exit 2; }
# Without buildx docker build falls back to the old builder, which reads every
# file beside a Dockerfile and ends at one that is not ours to read, half way through day 1.
docker buildx version >/dev/null 2>&1 ||
  { echo "setup.sh: Docker's buildx is missing. Ubuntu: sudo apt install docker-buildx. Mac: brew install docker-buildx, then mkdir -p ~/.docker/cli-plugins && ln -sfn \"\$(brew --prefix)/opt/docker-buildx/bin/docker-buildx\" ~/.docker/cli-plugins/. Docker Desktop has it" >&2; exit 2; }
mem=$(docker info --format '{{.MemTotal}}' 2>/dev/null || echo 0)
if [ "$mem" -lt 7500000000 ]; then
  echo "setup.sh: Docker's VM has $((mem / 1048576)) MiB; the demo needs 8 GB. Colima: colima stop && colima start --cpu 4 --memory 8. Docker Desktop: Settings > Resources > Memory" >&2
  exit 2
fi

# Disk, inside Docker's VM or engine: the images, the engines' data and the
# lake took about 32 GB on the run that measured it, and a disk that fills
# half way through fails far from the cause (Sybase's DISK INIT, Msg 5123).
free_gb=$(docker run --rm alpine df -Pk / 2>/dev/null | awk 'NR == 2 {print int($4 / 1048576)}')
if [ -n "$free_gb" ] && [ "$free_gb" -lt "${ARTIO_MIN_DOCKER_DISK_GB:-20}" ] && [ "${ARTIO_SKIP_DISK_CHECK:-0}" != 1 ]; then
  echo "setup.sh: Docker has ${free_gb} GB of disk free; this run needs about ${ARTIO_MIN_DOCKER_DISK_GB:-20} GB (the images it has still to pull, for the databases chosen, and their data). Every database from nothing is about 45 GB; run-all.sh --sources picks fewer." >&2
  echo "  Colima: colima stop && colima start --disk 100. Docker Desktop: Settings > Resources > Disk. Linux: free space where Docker keeps its data (/var/lib/docker)." >&2
  echo "  Unused images (docker image ls) are often the space. ARTIO_SKIP_DISK_CHECK=1 to go on anyway." >&2
  exit 2
fi
echo "docker: $((mem / 1048576)) MiB of memory, ${free_gb:-?} GB of disk free"

# The host ports, before anything is started on them.
D=$(pwd)
echo "ports"
. ./ports.sh
artio_ports_resolve $REASSIGN
set -a; . ./.state/ports.env; set +a
printf '  %s recorded in %s\n' "$(grep -c = .state/ports.env)" "$D/.state/ports.env"
printf '  consoles: authoring http://localhost:%s  orchestra http://localhost:%s  etl http://localhost:%s\n' \
  "$ARTIO_INGEST_UI_PORT" "$ARTIO_ORCHESTRA_UI_PORT" "$ARTIO_ETL_UI_PORT"
[ -z "$REASSIGN" ] || { echo "ports reassigned; nothing else done"; exit 0; }
fi

if [ "${ARTIO_SKIP_TOOLS:-0}" != 1 ]; then
  need go "install Go, or install a release with release/install.sh and set ARTIO_SKIP_TOOLS=1"
  echo "tools, into $BIN"
  mkdir -p "$BIN"
  for t in artio-ingest/artio-decode:artio-decode artio-ingest/artio-extract:artio-extract artio-ingest/artio-ship:artio-ship \
           artio-ingest/artio-load:artio-load artio-ingest/artio-run:artio-run artio-etl:artio-etl \
           artio-dr/artio-drd:artio-drd mainframeconv:mainframeconv artio-keyring/custodian:artio-keyring \
           artio-custody/core:envtool; do
    dir=${t%%:*}; tool=${t##*:}
    printf '  %-30s' "$tool"
    ( cd "$ESTATE/$dir" && go build -trimpath -ldflags "-s -w" -o "$BIN/$tool" "./cmd/$tool" )
    echo ok
  done
  # The demo's own data generators (the card feed, the event stream, the
  # profile), built here once rather than by day.sh every business day.
  for g in gen-txn gen-events gen-customers; do
    printf '  %-30s' "$g"
    ( cd "$INGEST/deploy/platform-demo" && go build -trimpath -ldflags "-s -w" -o "$BIN/$g" "./$g" )
    echo ok
  done
  # The out-of-process connectors: artio-extract finds them in
  # ARTIO_CONNECTORS_DIR (~/.artio/connectors), not compiled into it, so each
  # is its own program. Installed from its published release, the way a user
  # adds one to a released platform.
  CONN=${ARTIO_CONNECTORS_DIR:-$HOME/.artio/connectors}
  mkdir -p "$CONN"
  # shellcheck disable=SC2043 # one connector today; the list is where another is added
  for c in github.com/xogtatech/artio-connector-mongodb@v0.6.0; do
    printf '  %-30s' "$(basename "${c%@*}")"
    GOBIN="$CONN" go install -trimpath -ldflags "-s -w" "$c"
    echo ok
  done
fi
# Db2, for the EHR set's db2 kind: artio-extract built against IBM's CLI
# driver. Apart from the other tools, because it is the one that cannot be
# built ahead of time for someone (a release, the demo image): it fetches
# IBM's driver, whose licence is the person's own to accept.
# IBM publishes it for Linux and both Mac architectures; it lands in
# ~/.artio/db2.
  if [ "${ARTIO_WITH_DB2:-0}" = 1 ]; then
    need go "install Go: the Db2 build of artio-extract is compiled here, against IBM's driver"
    mkdir -p "$BIN"
    H="$HOME/.artio/db2/clidriver"
    if [ ! -f "$H/lib/libdb2.dylib" ] && [ ! -f "$H/lib/libdb2.so" ]; then
      echo "  IBM Db2 clidriver, into $HOME/.artio/db2"
      mkdir -p "$HOME/.artio/db2"
      # From IBM's own ibmdb/db2drivers repository at a pinned commit
      # (v12.1.4): public.dhe.ibm.com refuses scripted downloads (403), and a
      # commit cannot change under the digest each archive is checked
      # against. DB2_CLIDRIVER_URL names another, with DB2_CLIDRIVER_SHA256.
      case "$(uname -s)/$(uname -m)" in
        Darwin/arm64) cli=macarm64_odbc_cli.tar.gz sum=188adacc6a6efd2381f5315bac16b42f0c719ea8c2fce0a1f7a8950e68f84011 ;;
        Darwin/x86_64) cli=macos64_odbc_cli.tar.gz sum=8422b3ec74564ab737fc7a3caf173ab378d4654d1f2093bfca7db0a93ce154d8 ;;
        Linux/x86_64) cli=linuxx64_odbc_cli.tar.gz sum=77b754d19be2cd5c55f6feb8bd951c2b17aa6646289944855612c5a2ac555f55 ;;
        *) echo "IBM publishes no CLI driver for $(uname -s)/$(uname -m) that this setup knows" >&2; exit 1 ;;
      esac
      url=https://raw.githubusercontent.com/ibmdb/db2drivers/357e6081de0b2f794f18b5490e6cab6b1b84340a/clidriver/$cli
      if [ -n "${DB2_CLIDRIVER_URL:-}" ]; then
        url=$DB2_CLIDRIVER_URL
        sum=${DB2_CLIDRIVER_SHA256:?DB2_CLIDRIVER_URL is set: give DB2_CLIDRIVER_SHA256, the sha256 of that archive}
      fi
      sum=${DB2_CLIDRIVER_SHA256:-$sum}
      part="$HOME/.artio/db2/$cli.part"
      curl -fsSL -C - --connect-timeout 20 --retry 5 -o "$part" "$url" ||
        { echo "could not fetch IBM's CLI driver from $url" >&2; exit 1; }
      got=$( (sha256sum "$part" 2>/dev/null || shasum -a 256 "$part") | awk '{print $1}')
      if [ "$got" != "$sum" ]; then
        rm -f "$part"
        echo "IBM's CLI driver from $url has sha256 $got, not $sum; not installed" >&2
        exit 1
      fi
      tar -xzf "$part" -C "$HOME/.artio/db2" && rm -f "$part"
    fi
    printf '  %-30s' "artio-extract (with Db2)"
    ( cd "$ESTATE/artio-ingest/artio-extract" &&
      CGO_ENABLED=1 CGO_CFLAGS="-I$H/include" CGO_LDFLAGS="-L$H/lib -Wl,-rpath,$H/lib" \
        go build -tags db2sql -trimpath -ldflags "-s -w" -o "$BIN/artio-extract" ./cmd/artio-extract 2>/dev/null )
    # On Linux the rpath above finds libdb2.so. On a Mac IBM's library names
    # itself bare (libdb2.dylib), and macOS drops DYLD_LIBRARY_PATH for the
    # shells the jobs run in, so the binary is told where it is, and signed
    # again after the edit.
    if [ "$(uname -s)" = Darwin ]; then
      install_name_tool -change libdb2.dylib "$H/lib/libdb2.dylib" "$BIN/artio-extract" 2>/dev/null
      codesign -s - -f "$BIN/artio-extract" 2>/dev/null
    fi
    echo ok
  fi

# A venv is kept only if its launcher still runs: one moved with its
# directory keeps launchers that point at the old path, and fails only when
# the demo starts.
venv() {  # <dir> <check: a launcher, or python -c '<imports>'> <pip arguments...>
  dir=$1 check=$2; shift 2
  ok() { case "$check" in *" "*) "$dir/bin/python" -c "${check#python -c }" ;; *) "$dir/bin/$check" --version ;; esac >/dev/null 2>&1; }
  printf '  %-30s' "$(basename "$(dirname "$dir")")"
  if ok; then echo "kept"; return; fi
  rm -rf "$dir"
  "$PY" -m venv "$dir"
  "$dir/bin/python" -m pip install -q --upgrade pip
  "$dir/bin/python" -m pip install -q "$@"
  ok || { echo "setup.sh: $dir was made but does not work ($check)" >&2; exit 1; }
  echo "made"
}
echo "python environments"
venv "$ESTATE/artio-orchestra/.venv" uvicorn -e "$ESTATE/artio-orchestra"
venv "$INGEST/artio-ingest-api/.venv" uvicorn -r "$INGEST/artio-ingest-api/requirements.txt"
venv "$INGEST/deploy/platform-demo/ehr/.venv" "python -c import yaml, pyarrow, fastavro, psycopg, pymysql, oracledb, pymssql, pymongo, playwright" -r "$INGEST/deploy/platform-demo/ehr/requirements.txt"
# The evidence scripts' browser, for the Python Playwright (the consoles' own
# journeys use the Node one, below): into the user's cache, no root.
printf '  %-30s' "evidence browser"
"$INGEST/deploy/platform-demo/ehr/.venv/bin/python" -m playwright install --only-shell chromium >/dev/null 2>&1 && echo "ready" ||
  echo "not installed (the evidence step will not run)"
# The classifier's language model (spaCy's en_core_web_lg, about 560 MB),
# which Presidio would otherwise fetch on the first proposal anyone asks
# for, and a page waiting on that proposal times out on a slow line first.
printf '  %-30s' "classifier model"
API_PY="$INGEST/artio-ingest-api/.venv/bin/python"
if "$API_PY" -c 'import spacy, sys; sys.exit(0 if spacy.util.is_package("en_core_web_lg") else 1)' 2>/dev/null; then echo "kept"
else "$API_PY" -m spacy download en_core_web_lg >/dev/null 2>&1 || { echo "setup.sh: could not download spaCy's en_core_web_lg for the classifier" >&2; exit 1; }; echo "made"; fi

echo "console packages"
for d in "$INGEST/artio-ingest-ui" "$ESTATE/artio-orchestra/ui" "$ESTATE/artio-etl/ui"; do
  printf '  %-30s' "$(basename "$(dirname "$d")")/$(basename "$d")"
  if [ -x "$d/node_modules/.bin/vite" ]; then echo "kept"; else ( cd "$d" && npm ci --no-audit --no-fund --loglevel=error >/dev/null ); echo "made"; fi
done
# The browser the UI journeys click with (ui/onboard-journey.mjs stands in for
# a tester at the Onboard schema page). The version Playwright pins, so a
# browser cached for another version is not mistaken for this one. On Linux
# the browser also needs system libraries (libnspr4, libnss3 and the like) that
# a server install lacks; Playwright installs them with the package manager,
# which needs root. A Mac has them already.
printf '  %-30s' "playwright browser"
# The browser is fetched into the user's cache, which needs no root; whether
# it then starts is what decides. A Linux machine with a desktop already has
# its libraries, a server may not, and only then is root asked for.
browser_runs() { ( cd "$INGEST/artio-ingest-ui" && node -e 'require("playwright").chromium.launch().then(b => b.close()).catch(() => process.exit(1))' ) >/dev/null 2>&1; }
if ( cd "$INGEST/artio-ingest-ui" && npx --no-install playwright install --only-shell chromium >/dev/null 2>&1 ) && browser_runs; then echo "ready"
elif [ "$(uname -s)" = Linux ]; then echo "installed, but it cannot start: its system libraries are missing. Run once, as yourself (it asks for sudo): cd $INGEST/artio-ingest-ui && npx playwright install-deps chromium (the UI journeys need it)"
else echo "not installed (the UI journeys will not run)"; fi
echo "ready: ./estate.sh 1, then artio-orchestra/register.py (GUIDE.md section 1)"
