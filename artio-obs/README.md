# artio-obs

The observability every process in the platform carries, with no
dependencies beyond the standard library (`go.mod` requires nothing).

| package | what |
|---|---|
| `reqid` | a request id: minted, validated on the way in, carried in the context, echoed on the way out as `X-Request-Id` |
| `metrics` | a Prometheus registry: counters, gauges, histograms, the text format, a Pushgateway push (`Registry.Push`) and an atomic textfile write (`Registry.WriteFile`); `metrics.NewHTTP` holds the request counters the middleware fills |
| `trace` | spans with W3C `traceparent` propagation (headers, and the `TRACEPARENT` variable through `ParentFromEnv`) and an OTLP/HTTP JSON exporter built by `trace.FromEnv` |
| `logx` | a JSON `slog` handler that stamps `request_id`, `trace_id` and `span_id` from the context; `logx.FromEnv` reads the variables below |
| `health` | `/live` that checks nothing and `/ready` that names its components |
| `obs` (root) | one middleware that applies all of the above with a single context copy, an admin listener (`Admin`, `ServeAdmin`), and `Runtime` to bootstrap a service |

artio-run uses `logx`, `metrics` and `trace` directly: a single-run tool has
no port to scrape, so it writes `metrics.prom` into the run directory and
pushes to a Pushgateway when asked (see the root README). artio-ingest-api has its
own Python equivalent (`artio_ingest_api/obs.py`) that emits the same header and
metric names, on `/v1/live`, `/v1/ready` and `/metrics`.

## Why not the official clients

Two of the services this serves, artio-custody's core and keyring's core,
forbid third-party code, because a key-holding process with a small import
graph is one whose supply chain can be reviewed. What Prometheus and an
OTLP collector need from a process is small enough to write: a text format
on a GET, and a JSON document on a POST. Everything emitted is standard, so
any Prometheus and any OTLP receiver accept it.

Artio Custody's and Artio Keyring's services require this module by version
and import it. They used to carry copies (`core/obs`, `core/reqid`) on the
reasoning that their cores could not depend on anything; since this module
depends on nothing itself, a requirement on it costs their import graph no
third-party code, and there is one copy to keep correct instead of three.
A change here reaches them when they re-pin (`go get …/artio-obs@<commit>`).

## One middleware, not three

`net/http.ServeMux` writes the matched pattern onto the `*Request` it
dispatches, and `Request.WithContext` returns a copy. A middleware that
attaches a context and then reads `r.Pattern` from its own variable reads
an empty string. `obs.Middleware` attaches the context once and reads the
pattern from the request the mux actually saw, so metrics
(`http_requests_total`, `http_request_duration_seconds`,
`http_requests_in_flight`) are labelled by route (`POST /v1/tokenize`) and
never by path (`/v1/subject/1234`).

## Configuration

`Runtime` reads the same variables in every service, and the services built
on it (keyring's `artio-keyringd`, custody's `tokenize`) expose the first three
as flags:

| variable | flag | effect |
|---|---|---|
| `LOG_LEVEL` | `-log-level` | `debug`, `info`, `warn`, `error` |
| `LOG_FORMAT` | `-log-format` | `json` (default) or `text` |
| `ADMIN_ADDR` | `-admin-addr` | where `/metrics`, `/live`, `/ready` and `/debug/pprof/` are served; empty disables |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | | base URL of an OTLP/HTTP collector; unset means no traces (logged once at startup). `https`, or `http` (below) |
| `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` | | full traces URL, overriding the above |
| `OTEL_EXPORTER_OTLP_HEADERS` | | `k=v,k=v` sent with every export; values percent-decoded. A credential is read from `OTEL_EXPORTER_OTLP_HEADERS_FILE` (below) |
| `OTEL_EXPORTER_OTLP_TRACES_HEADERS` | | the same, for traces; wins over the above for a header both name |
| `OTEL_SERVICE_NAME` | | overrides the service name |
| `OTEL_SDK_DISABLED` | | `true` turns tracing off even with an endpoint |
| `TRACEPARENT` | | for a command-line tool: the parent span to continue |
| `HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY` | | the OTLP export, the Pushgateway push and `trace.Transport` over a nil base go through the proxy, as every Artio HTTPS client does (`internal/egress`, the rule in [docs/PROXY.md](../docs/PROXY.md)): loopback, link-local and cloud metadata and the in-cluster Kubernetes API always direct; a malformed value fails the export or push, naming the variable; a proxy in use is warned once, redacted |

`artio-ingest/deploy/observability` has the stack that receives all of it.

### Collector and Pushgateway addresses

An OTLP collector and a Pushgateway are the customer's observability
infrastructure, not Artio's own services, so they are on the customer side
of the boundary in artio-etl `docs/adr/0004`: how they are reached is the
owner's choice, made visible rather than refused. What is Artio's own rule
is what it does with what it sends:

- The address must be `http` or `https` and name a host; anything else
  leaves tracing off (`trace.FromEnv` returns why) or fails the push, naming
  the variable and not echoing the address.
- User info in the address (`https://user:pass@...`) is refused: a
  credential is never put in a URL. Send it as a header from a `_FILE`
  variable.
- Plain `http` to a host other than this one is allowed and warned once
  per process on stderr, naming the origin and never the path. `artio-run`
  records each telemetry destination's origin and transport (`tls` or
  `plaintext`) under `telemetry` in `run.json`. Plain `http` to a loopback
  address (an agent on the host) is not warned.
- Headers that carry a credential (below) are sent over `http` only to a
  loopback address. A collector on another host reached over `http` with
  such a header leaves tracing off, and the error says to use `https`.
- A redirect is followed only to the same scheme, host and port, so the
  export's headers and the push's body are never replayed to another host.

### Exporter headers are a secret when they carry a credential

The headers are how a collector or a vendor authenticates the exporter, and
artio-obs reads them itself, so they follow the rule every Artio secret does
(`artio-secrets/secretenv`). A header carries a credential when its name,
ignoring case, contains `auth`, `key`, `token`, `secret`, `password`,
`passwd`, `credential`, `cookie`, `session`, `signature` or `dsn`, or is
`x-honeycomb-team`, or when its value starts with `Bearer ` or `Basic `. So
`Authorization`, `api-key`, `dd-api-key`, `x-sf-token`,
`lightstep-access-token` and `uptrace-dsn` count, and `x-scope-orgid` and
`x-honeycomb-dataset` do not.

- A variable whose headers carry a credential is read from the owner-only
  file `OTEL_EXPORTER_OTLP_HEADERS_FILE` (or `..._TRACES_HEADERS_FILE`)
  names, in the same `k=v,k=v` form. From the plain variable it is accepted
  only with `-allow-env-secrets` or `ARTIO_ALLOW_ENV_SECRETS=1`, and is
  warned about once.
- Not opted in, the plain variable is refused. Tracing is then off, no header
  is sent, and `trace.FromEnv` returns the refusal, which names the `_FILE`
  variable and never the value. The commands log it as "tracing is off".
- Headers with no credential stay in the plain variable.
- Both the variable and its `_FILE` is refused.

`OTEL_EXPORTER_OTLP_METRICS_HEADERS` and `OTEL_EXPORTER_OTLP_LOGS_HEADERS`
are not read. artio-obs exports no metrics or logs over OTLP (metrics are
scraped or pushed to a Pushgateway, and logs go to stderr). No command in
this repository links an OpenTelemetry OTLP exporter that would read any of
these variables for itself. The OpenTelemetry SDK packages that the cloud
SDKs bring in do not read `OTEL_EXPORTER_OTLP_*`.
