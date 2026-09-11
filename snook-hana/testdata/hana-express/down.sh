#!/bin/sh
# Remove the HANA Express container and everything it wrote.
set -eu
name=snook-hana-express
docker rm -f "$name" 2>/dev/null || true
rm -rf "$HOME/.snook-hana-express"
echo "removed $name and $HOME/.snook-hana-express"
