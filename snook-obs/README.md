# snook-obs

The observability every process in the platform carries, with no
dependencies beyond the standard library.

| package | what |
|---|---|
| `reqid` | a request id: minted, validated on the way in, carried in the context, echoed on the way out |
| `metrics` | a Prometheus registry — counters, gauges, histograms, the text format, a Pushgateway push and an atomic textfile write |
| `trace` | spans with W3C `traceparent` propagation (headers and the `TRACEPARENT` variable) and an OTLP/HTTP JSON exporter |
| `logx` | a JSON `slog` handler that stamps `request_id`, `trace_id` and `span_id` from the context |
| `health` | `/live` that checks nothing and `/ready` that names its components |
| `obs` (root) | one middleware that applies all of the above with a single context copy, an admin listener, and `Runtime` to bootstrap a service |

## Why not the official clients

Two of the services this serves — snook-custody's core and keyring's core —
forbid third-party code, because a key-holding process with a small import
graph is one whose supply chain can be reviewed. What Prometheus and an
OTLP collector need from a process is small enough to write: a text format
on a GET, and a JSON document on a POST. Everything emitted is standard, so
any Prometheus and any OTLP receiver accept it.

The same code is copied into `snook-custody/core/obs` and `keyring/core/obs`
(and `reqid`) because those modules cannot depend on this one. Keep the
three identical; `git diff --no-index` between them should be empty apart
from import paths and the provenance line.

## One middleware, not three

`net/http.ServeMux` writes the matched pattern onto the `*Request` it
dispatches, and `Request.WithContext` returns a copy. A middleware that
attaches a context and then reads `r.Pattern` from its own variable reads
an empty string. `obs.Middleware` attaches the context once and reads the
pattern from the request the mux actually saw, so metrics are labelled by
route (`POST /v1/tokenize`) and never by path (`/v1/subject/1234`).

## Configuration

Every service reads the same variables, and takes the same flags:

| variable | flag | effect |
|---|---|---|
| `LOG_LEVEL` | `-log-level` | `debug`, `info`, `warn`, `error` |
| `LOG_FORMAT` | `-log-format` | `json` (default) or `text` |
| `ADMIN_ADDR` | `-admin-addr` | where `/metrics`, `/live`, `/ready` are served; empty disables |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | — | base URL of an OTLP/HTTP collector; unset means no traces |
| `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` | — | full traces URL, overriding the above |
| `OTEL_EXPORTER_OTLP_HEADERS` | — | `k=v,k=v` sent with every export |
| `OTEL_SERVICE_NAME` | — | overrides the service name |
| `TRACEPARENT` | — | for a command-line tool: the parent span to continue |

`snook/deploy/observability` has the stack that receives all of it.
