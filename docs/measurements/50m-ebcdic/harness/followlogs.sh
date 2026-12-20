#!/bin/zsh
# shellcheck disable=SC1071 # a zsh script, which ShellCheck does not parse
# Follow the snook-custody stack's logs for the whole measurement.
#
# Rate limiting, backpressure and retries are server-side events. The client
# sees a slower run and reports nothing, so a log kept only on this side records
# the symptom and none of the cause.
cd /home/artio/.claude/jobs/886f1786/tmp
mkdir -p svclogs
for c in tok-batch-proxy tok-tokenize tok-vaultsvc tok-gateway tok-hmac tok-pg-primary tok-pg; do
  docker logs -f --timestamps --since 2m "$c" >> "svclogs/$c.log" 2>&1 &
done
wait
