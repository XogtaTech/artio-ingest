#!/bin/sh
if [ "$1" = "catalog" ]; then t=""; while [ $# -gt 0 ]; do [ "$1" = "-table" ] && t="$2"; shift; done; printf '{"table":"%s","exists":true,"columns":[]}' "$t"; exit 0; fi
m=""; while [ $# -gt 0 ]; do [ "$1" = "-ingest-manifest" ] && m="$2"; shift; done; printf '{"stub":"artio-load"}\n' > "$m"
