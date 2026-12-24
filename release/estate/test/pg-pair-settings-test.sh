#!/bin/sh
# A hot standby refuses to start when any of a handful of settings is lower
# than its primary's, and after a failover either side is the primary. So
# pg_tune (lib.sh) must write the same value for each of them on every host,
# whatever its cores: max_worker_processes followed nproc, and a pair of
# unequal machines could not be rebuilt after `estate.sh promote`.
#
#   release/estate/test/pg-pair-settings-test.sh
#
# Needs sh. Starts nothing.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is found at run time from this script's directory; CI lints without -x
. "$HERE/../lib.sh"

# pg_tune's settings for a machine of $1 cores and $2 MB, on stdout.
CORES=0 MEM=0
nproc() { echo "$CORES"; }
mem_mb() { echo "$MEM"; }
sysctl() { :; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
settings() {
	CORES=$1 MEM=$2
	PG_ETC=$T/$1 pg_tune pair standby >/dev/null
	grep -hE '^(max_connections|max_worker_processes|max_wal_senders|max_prepared_transactions|max_locks_per_transaction) ' \
		"$T/$1/$PG_VERSION/pair/conf.d/10-xogta.conf" | sort
}
small=$(settings 4 5000) large=$(settings 64 9000)
case $small in *max_worker_processes*) ;; *) echo "FAIL pg_tune wrote no max_worker_processes"; exit 1 ;; esac
if [ "$small" = "$large" ]; then echo "ok   4 cores and 64 write the same settings a standby is held to"
else printf 'FAIL these differ between 4 cores and 64:\n%s\n--\n%s\n' "$small" "$large"; exit 1; fi
