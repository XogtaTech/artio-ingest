#!/bin/sh
cd "$(dirname "$0")" || exit 1
docker rm -f artio-vault >/dev/null 2>&1 || true
rm -rf .state
echo "vault removed"
