#!/bin/sh
# Bring the qualification rig up, down, or away.
#
# The data lives on the host rather than inside Docker's disk. See the comment
# in compose.yaml: the internal disk filled and MinIO began refusing writes with
# a 507, which reached the platform as "table does not exist" and took a while
# to recognise for what it was.
set -eu

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
data=${ARTIO_QUAL_DATA:-$HOME/.artio/qualification-data}
export ARTIO_QUAL_DATA="$data"

compose() {
	if command -v docker-compose >/dev/null 2>&1; then
		docker-compose -f "$here/compose.yaml" "$@"
	else
		docker compose -f "$here/compose.yaml" "$@"
	fi
}

case ${1:-up} in
up)
	mkdir -p "$data"
	# The free space that matters is the host's, which is why the data is here.
	echo "data:  $data"
	df -h "$data" | tail -1
	compose up -d minio minio-init source catalog catalog-mirror

	# Wait for both catalogs rather than sleeping a guess: a fixture that is
	# still starting answers a connection refused, which reads like a
	# configuration error and is not one.
	printf 'source: '
	i=0
	while [ "$i" -lt 60 ]; do
		if docker exec qual-source pg_isready -U postgres -d source >/dev/null 2>&1; then
			echo ready
			break
		fi
		i=$((i + 1))
		sleep 1
	done
	[ "$i" -lt 60 ] || { echo "did not come up"; exit 1; }

	for port in 8282 8283; do
		printf 'catalog on %s: ' "$port"
		i=0
		while [ "$i" -lt 60 ]; do
			if curl -fsS -o /dev/null "http://127.0.0.1:$port/v1/config?warehouse=s3://warehouse/" 2>/dev/null; then
				echo ready
				break
			fi
			i=$((i + 1))
			sleep 1
		done
		[ "$i" -lt 60 ] || { echo "did not come up"; exit 1; }
	done
	;;
down)
	compose down
	echo "data kept in $data"
	;;
clean)
	compose down -v
	rm -rf "$data"
	echo "data removed from $data"
	;;
*)
	echo "usage: rig.sh [up|down|clean]" >&2
	exit 2
	;;
esac
