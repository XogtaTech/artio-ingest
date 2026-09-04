#!/bin/sh
# Stop the Vault. Its data stays in .state/vault; `estate.sh purge` removes it.
docker stop snook-vault >/dev/null 2>&1 && echo "  stopped snook-vault" || true
