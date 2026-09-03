#!/bin/sh
# Bring the stack up, push a synthetic run and a span, and prove both landed.
set -eu
cd "$(dirname "$0")"
(docker compose version >/dev/null 2>&1 && docker compose up -d) || docker-compose up -d
printf 'waiting for prometheus, the pushgateway and the collector'
for _ in $(seq 1 90); do
  curl -sf http://127.0.0.1:9090/-/ready >/dev/null 2>&1 \
    && curl -sf http://127.0.0.1:9093/-/ready >/dev/null 2>&1 \
    && curl -s -o /dev/null http://127.0.0.1:4318/v1/traces 2>/dev/null \
    && break
  printf .; sleep 1
done
echo

# A run's push, exactly as snook-run does it: PUT, grouped by pipeline.
now=$(date +%s)
# Typed, as snook-run pushes them: the gateway holds one type per metric
# name across every group, and an untyped push here would make it refuse
# the real runs afterwards.
printf '# TYPE snook_run_last_succeeded gauge\nsnook_run_last_succeeded{pipeline="smoke"} 1\n# TYPE snook_run_last_started_timestamp_seconds gauge\nsnook_run_last_started_timestamp_seconds{pipeline="smoke"} %s\n# TYPE snook_run_last_duration_seconds gauge\nsnook_run_last_duration_seconds{pipeline="smoke"} 4.2\n' "$now" \
  | curl -sf -X PUT --data-binary @- http://127.0.0.1:9093/metrics/job/snook-run/pipeline/smoke
echo "pushed a run"

# One span, as snook-obs encodes it.
curl -sf -X POST -H 'Content-Type: application/json' http://127.0.0.1:4318/v1/traces -d '{
 "resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"smoke"}}]},
 "scopeSpans":[{"scope":{"name":"smoke"},"spans":[{"traceId":"4bf92f3577b34da6a3ce929d0e0e4736","spanId":"00f067aa0ba902b7",
 "name":"smoke","kind":1,"startTimeUnixNano":"'"${now}000000000"'","endTimeUnixNano":"'"${now}500000000"'","attributes":[],"status":{"code":1}}]}]}]}' >/dev/null
echo "sent a span"

sleep 20
v=$(curl -sf 'http://127.0.0.1:9090/api/v1/query?query=snook_run_last_succeeded%7Bpipeline%3D%22smoke%22%7D' | sed -n 's/.*"value":\[[0-9.]*,"\([0-9]*\)"\].*/\1/p')
[ "$v" = "1" ] && echo "prometheus has the run" || { echo "prometheus did not scrape the run (got '$v')"; exit 1; }
t=$(curl -sf http://127.0.0.1:3200/api/traces/4bf92f3577b34da6a3ce929d0e0e4736 | grep -c smoke || true)
[ "$t" -gt 0 ] && echo "tempo has the trace" || { echo "tempo did not store the trace"; exit 1; }
echo "ok: http://localhost:3000/d/snook-platform"
