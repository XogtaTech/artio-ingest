#!/bin/sh
# run-job.sh etl against a stubbed artio-etl and catalog: each argument
# reaches artio-etl once and whole. A snapshot=@first-append is replaced by
# the table's first append snapshot (not passed on beside it), a value with
# spaces stays one argument, and a run parameter from Artio Orchestra's
# environment keeps its spaces.
#
#   deploy/platform-demo/artio-orchestra/test/run-job-test.sh
#
# Needs only sh and python3. Nothing outside a temporary directory is touched.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/demo/artio-orchestra" "$W/demo/etl" "$W/bin"
cp "$HERE/../run-job.sh" "$W/demo/artio-orchestra/run-job.sh"
printf 'ARTIO_CATALOGS_FILE=/catalogs.json\nARTIO_CATALOG_PORT=1\n' > "$W/demo/env.sh"
cat > "$W/bin/artio-etl" <<'STUB'
#!/bin/sh
for a in "$@"; do printf '[%s]' "$a"; done
echo
STUB
cat > "$W/bin/curl" <<'STUB'
#!/bin/sh
echo '{"metadata":{"snapshots":[{"timestamp-ms":2,"snapshot-id":7,"summary":{"operation":"overwrite"}},{"timestamp-ms":1,"snapshot-id":42,"summary":{"operation":"append"}}]}}'
STUB
chmod +x "$W/bin/artio-etl" "$W/bin/curl"

got=$(ARTIO_BIN="$W/bin" ARTIO_ORCHESTRA_PARAM_NOTE='a b  c' \
	sh "$W/demo/artio-orchestra/run-job.sh" etl p --param snapshot=@first-append --param 'x=one two' | tail -n 1)
want="[run][--file][p.pipeline.json][--connections-file][connections.json][--catalogs-file][/catalogs.json][--warehouse][$W/demo/.state/etl-warehouse][--manifest-dir][$W/demo/evidence/etl/p][--param][snapshot=42][--param][x=one two][--param][note=a b  c]"
if [ "$got" = "$want" ]; then
	echo "ok   run-job.sh etl passes each argument once and whole"
else
	echo "FAIL run-job.sh etl arguments"
	echo "     want $want"
	echo "     got  $got"
	exit 1
fi
