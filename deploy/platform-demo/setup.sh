#!/bin/sh
# Everything the demo runs that is not a container, made once on a fresh
# machine: the command-line tools, the two Python environments and the three
# consoles' packages. Safe to run again: what is already there and working is
# kept, and an environment that no longer runs (moved or half-built) is made
# again.
#
#   ./setup.sh               # tools into ~/.artio/bin
#   ARTIO_BIN=/some/dir ./setup.sh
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
INGEST=$(cd ../.. && pwd); ESTATE=$(cd "$INGEST/.." && pwd)
BIN=${ARTIO_BIN:-$HOME/.artio/bin}
PY=${PYTHON:-python3}

need() { command -v "$1" >/dev/null 2>&1 || { echo "setup.sh: $1 is not on PATH; $2" >&2; exit 2; }; }
need "$PY" "install Python 3.9 or later"
need npm "install Node.js (it brings npm)"
missing=""
for r in artio-etl artio-orchestra artio-keyring artio-custody artio-dr mainframego mainframeconv thriftsasl; do [ -d "$ESTATE/$r" ] || missing="$missing $r"; done
[ -z "$missing" ] || { echo "setup.sh: missing beside artio-ingest in $ESTATE:$missing; clone them there" >&2; exit 2; }

# Docker: the estate's services run in its VM. Phase 2 (Oracle and Artio
# Keyring) is the largest at about 7 GB, so a smaller VM is stopped here
# rather than half way through a day.
need docker "install Colima (brew install colima docker docker-compose) or Docker Desktop"
docker info >/dev/null 2>&1 || { echo "setup.sh: Docker is installed but not running; start it (colima start --cpu 4 --memory 8, or open Docker Desktop)" >&2; exit 2; }
docker compose version >/dev/null 2>&1 || command -v docker-compose >/dev/null 2>&1 ||
  { echo "setup.sh: Docker Compose is missing; brew install docker-compose, or use Docker Desktop" >&2; exit 2; }
mem=$(docker info --format '{{.MemTotal}}' 2>/dev/null || echo 0)
if [ "$mem" -lt 7500000000 ]; then
  echo "setup.sh: Docker's VM has $((mem / 1048576)) MiB; the demo needs 8 GB. Colima: colima stop && colima start --cpu 4 --memory 8. Docker Desktop: Settings > Resources > Memory" >&2
  exit 2
fi

if [ "${ARTIO_SKIP_TOOLS:-0}" != 1 ]; then
  need go "install Go, or install a release with release/install.sh and set ARTIO_SKIP_TOOLS=1"
  echo "tools, into $BIN"
  mkdir -p "$BIN"
  for t in artio-ingest/artio-decode:artio-decode artio-ingest/artio-extract:artio-extract artio-ingest/artio-ship:artio-ship \
           artio-ingest/artio-load:artio-load artio-ingest/artio-run:artio-run artio-etl:artio-etl \
           artio-dr/artio-drd:artio-drd mainframeconv:mainframeconv; do
    dir=${t%%:*}; tool=${t##*:}
    printf '  %-30s' "$tool"
    ( cd "$ESTATE/$dir" && go build -trimpath -o "$BIN/$tool" "./cmd/$tool" )
    echo ok
  done
  # The out-of-process connectors: artio-extract finds them in
  # ARTIO_CONNECTORS_DIR (~/.artio/connectors), not compiled into it, so each
  # is its own program. Installed from its published release, the way a user
  # adds one to a released platform.
  CONN=${ARTIO_CONNECTORS_DIR:-$HOME/.artio/connectors}
  mkdir -p "$CONN"
  for c in github.com/xogtatech/artio-connector-mongodb@v0.1.0; do
    printf '  %-30s' "$(basename "${c%@*}")"
    GOBIN="$CONN" go install -trimpath "$c"
    echo ok
  done
  # Db2, for the EHR set's db2 kind: artio-extract built against IBM's CLI
  # driver, which IBM publishes for both Mac architectures and this fetches
  # into ~/.artio/db2 (accepting IBM's licence for it is yours to do).
  if [ "${ARTIO_WITH_DB2:-0}" = 1 ]; then
    H="$HOME/.artio/db2/clidriver"
    if [ ! -f "$H/lib/libdb2.dylib" ] && [ ! -f "$H/lib/libdb2.so" ]; then
      echo "  IBM Db2 clidriver, into $HOME/.artio/db2"
      mkdir -p "$HOME/.artio/db2"
      # go list names a module's directory only once it is downloaded, which
      # on a fresh machine it is not yet.
      ( cd "$ESTATE/artio-ingest/artio-extract" && go mod download github.com/ibmdb/go_ibm_db &&
        setup=$(go list -m -f '{{.Dir}}' github.com/ibmdb/go_ibm_db)/installer/setup.go &&
        cp "$setup" "$HOME/.artio/db2/setup.go" && chmod u+w "$HOME/.artio/db2/setup.go" &&
        cd "$HOME/.artio/db2" && go run setup.go "$HOME/.artio/db2" >/dev/null )
    fi
    printf '  %-30s' "artio-extract (with Db2)"
    ( cd "$ESTATE/artio-ingest/artio-extract" &&
      CGO_ENABLED=1 CGO_CFLAGS="-I$H/include" CGO_LDFLAGS="-L$H/lib -Wl,-rpath,$H/lib" \
        go build -tags db2sql -trimpath -o "$BIN/artio-extract" ./cmd/artio-extract 2>/dev/null )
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
venv "$INGEST/deploy/platform-demo/ehr/.venv" "python -c import yaml, pyarrow, fastavro, psycopg, pymysql, oracledb, pymssql, pymongo" -r "$INGEST/deploy/platform-demo/ehr/requirements.txt"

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
deps=""; [ "$(uname -s)" = Linux ] && deps="--with-deps"
if ( cd "$INGEST/artio-ingest-ui" && npx --no-install playwright install $deps chromium >/dev/null 2>&1 ); then echo "ready"
elif [ -n "$deps" ]; then echo "not installed; as root: cd $INGEST/artio-ingest-ui && npx playwright install --with-deps chromium (the UI journeys need it)"
else echo "not installed (the UI journeys will not run)"; fi
echo "ready: ./estate.sh 1, then artio-orchestra/register.py (GUIDE.md section 1)"
