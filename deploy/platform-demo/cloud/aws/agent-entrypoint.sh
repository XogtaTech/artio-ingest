#!/bin/sh
# The agent image's entrypoint: the bus's CA, which the chart passes as the
# variable ARTIO_ORCHESTRA_BUS_CA_PEM (extraEnvFrom, Secret artio-orchestra-bus-ca),
# written where the agent's DSN names it (sslrootcert), then the agent. Without
# the variable no file is written and a verify-full DSN refuses to connect.
set -eu
if [ -n "${ARTIO_ORCHESTRA_BUS_CA_PEM:-}" ]; then
  ( umask 022; printf '%s\n' "$ARTIO_ORCHESTRA_BUS_CA_PEM" > "${ARTIO_ORCHESTRA_BUS_CA_FILE:-/tmp/artio-orchestra-bus-ca.pem}" )
fi
exec "$@"
