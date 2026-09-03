#!/bin/sh
cd "$(dirname "$0")"
docker rm -f snook-vault >/dev/null 2>&1 || true
rm -rf .state
echo "vault removed"
