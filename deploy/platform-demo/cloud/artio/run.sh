#!/bin/sh
# Replicate the lake from AWS to GCP: one pass with --once, else continuous.
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd)
. "$D/env.sh"
export PLATFORM_DEMO_STATE="$D/.state"
: "${AWS_ACCESS_KEY_ID:?}" "${GCP_PROJECT:?}" "${GOOGLE_APPLICATION_CREDENTIALS:?}"
exec "${HOME}/.snook/bin/artio-drd" iceberg "$D/cloud/artio/iceberg.yaml" "$@"
