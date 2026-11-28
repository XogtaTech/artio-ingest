"""Observability for the authoring API: request ids, JSON logs, health, metrics.

The Go services carry a request id on every request and log JSON with it,
so an investigator can pull one request's story from every service with a
single query. This control plane is where those requests begin — a schema
sample, a contract publish — so it has to speak the same way or the story
starts one hop late.

Metrics are exposed in the Prometheus text format without a client library:
the surface needed here is a handful of counters and a latency histogram,
and the format is a few lines of text.
"""
from __future__ import annotations

import json
import logging
import os
import re
import secrets
import sys
import threading
import time
from collections.abc import Callable
from typing import Any

from fastapi import FastAPI, Request, Response
from starlette.middleware.base import BaseHTTPMiddleware
from starlette.responses import JSONResponse, PlainTextResponse

REQUEST_ID_HEADER = "X-Request-Id"
_REQUEST_ID = re.compile(r"^[0-9a-f]{32}$")
_request_id: "threading.local" = threading.local()


def new_request_id() -> str:
    """A fresh 32-hex id, the width the Go services use."""
    return secrets.token_hex(16)


def request_id_from(headers: Any) -> str:
    """Keep a well-formed inbound id so a caller can correlate its own logs;
    replace anything else, because the value lands in log lines."""
    got = headers.get(REQUEST_ID_HEADER, "")
    return got if _REQUEST_ID.match(got or "") else new_request_id()


def current_request_id() -> str:
    return getattr(_request_id, "value", "")


# ---------------------------------------------------------------- logging --

class JSONFormatter(logging.Formatter):
    """One JSON object per line, with the request id when one is in scope."""

    def __init__(self, service: str) -> None:
        super().__init__()
        self.service = service

    def format(self, record: logging.LogRecord) -> str:  # noqa: A003
        line: dict[str, Any] = {
            "time": time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(record.created))
            + f".{int(record.msecs):03d}Z",
            "level": record.levelname,
            "service": self.service,
            "logger": record.name,
            "msg": record.getMessage(),
        }
        rid = current_request_id()
        if rid:
            line["request_id"] = rid
        for key, value in getattr(record, "fields", {}).items():
            line[key] = value
        if record.exc_info:
            line["error"] = self.formatException(record.exc_info)
        return json.dumps(line, default=str)


def configure_logging(service: str = "artio-ingest-api") -> logging.Logger:
    """JSON to stderr by default; LOG_FORMAT=text keeps the plain form and
    LOG_LEVEL sets the threshold. Idempotent, so tests can call it freely."""
    root = logging.getLogger()
    level = getattr(logging, (os.environ.get("LOG_LEVEL") or "INFO").upper(), logging.INFO)
    root.setLevel(level)
    handler = logging.StreamHandler(sys.stderr)
    if (os.environ.get("LOG_FORMAT") or "json").lower() == "text":
        handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(name)s: %(message)s"))
    else:
        handler.setFormatter(JSONFormatter(service))
    for old in list(root.handlers):
        if getattr(old, "_artio_obs", False):
            root.removeHandler(old)
    handler._artio_obs = True  # type: ignore[attr-defined]
    root.addHandler(handler)
    return logging.getLogger(service)


# ---------------------------------------------------------------- metrics --

_DEF_BUCKETS = (0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10)


class Registry:
    """Counters, gauges and histograms rendered in the Prometheus text format."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._families: dict[str, dict[str, Any]] = {}

    def _family(self, name: str, kind: str, help_: str, labels: tuple[str, ...]) -> dict[str, Any]:
        with self._lock:
            fam = self._families.get(name)
            if fam is None:
                fam = {"kind": kind, "help": help_, "labels": labels, "series": {}}
                self._families[name] = fam
            elif fam["kind"] != kind or fam["labels"] != labels:
                raise ValueError(f"metric {name} already registered as {fam['kind']}{fam['labels']}")
            return fam

    def counter(self, name: str, help_: str = "", *labels: str) -> "_Counter":
        return _Counter(self, self._family(name, "counter", help_, labels))

    def gauge(self, name: str, help_: str = "", *labels: str) -> "_Gauge":
        return _Gauge(self, self._family(name, "gauge", help_, labels))

    def histogram(self, name: str, help_: str = "", *labels: str, buckets=_DEF_BUCKETS) -> "_Histogram":
        fam = self._family(name, "histogram", help_, labels)
        fam.setdefault("buckets", tuple(sorted(buckets)))
        return _Histogram(self, fam)

    def render(self) -> str:
        out: list[str] = []
        with self._lock:
            for name, fam in self._families.items():
                if not fam["series"]:
                    continue
                out.append(f"# HELP {name} {fam['help']}")
                out.append(f"# TYPE {name} {fam['kind']}")
                for values, s in fam["series"].items():
                    lbl = _labels(fam["labels"], values)
                    if fam["kind"] == "histogram":
                        cum = 0
                        for i, ub in enumerate(fam["buckets"]):
                            cum += s["buckets"][i]
                            out.append(f"{name}_bucket{_labels(fam['labels'], values, 'le', _fmt(ub))} {cum}")
                        out.append(f"{name}_bucket{_labels(fam['labels'], values, 'le', '+Inf')} {s['count']}")
                        out.append(f"{name}_sum{lbl} {_fmt(s['sum'])}")
                        out.append(f"{name}_count{lbl} {s['count']}")
                    else:
                        out.append(f"{name}{lbl} {_fmt(s['value'])}")
        return "\n".join(out) + ("\n" if out else "")


def _fmt(x: float) -> str:
    if x == float("inf"):
        return "+Inf"
    return repr(float(x)) if x != int(x) else str(int(x))


def _esc(v: str) -> str:
    return v.replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def _labels(names: tuple[str, ...], values: tuple[str, ...], extra_k: str = "", extra_v: str = "") -> str:
    parts = [f'{n}="{_esc(v)}"' for n, v in zip(names, values)]
    if extra_k:
        parts.append(f'{extra_k}="{extra_v}"')
    return "{" + ",".join(parts) + "}" if parts else ""


class _Series:
    def __init__(self, reg: Registry, fam: dict[str, Any]) -> None:
        self._reg, self._fam = reg, fam

    def _get(self, values: tuple[str, ...], init: Callable[[], dict[str, Any]]) -> dict[str, Any]:
        if len(values) != len(self._fam["labels"]):
            raise ValueError(f"wanted {len(self._fam['labels'])} label values, got {len(values)}")
        with self._reg._lock:
            return self._fam["series"].setdefault(values, init())


class _Counter(_Series):
    def inc(self, *values: str, by: float = 1) -> None:
        if by < 0:
            raise ValueError("counter decreased")
        s = self._get(values, lambda: {"value": 0.0})
        with self._reg._lock:
            s["value"] += by


class _Gauge(_Series):
    def set(self, *values: str, to: float) -> None:  # noqa: A003
        s = self._get(values, lambda: {"value": 0.0})
        with self._reg._lock:
            s["value"] = to

    def add(self, *values: str, by: float) -> None:
        s = self._get(values, lambda: {"value": 0.0})
        with self._reg._lock:
            s["value"] += by


class _Histogram(_Series):
    def observe(self, *values: str, x: float) -> None:
        b = self._fam["buckets"]
        s = self._get(values, lambda: {"buckets": [0] * len(b), "count": 0, "sum": 0.0})
        with self._reg._lock:
            for i, ub in enumerate(b):
                if x <= ub:
                    s["buckets"][i] += 1
                    break
            s["count"] += 1
            s["sum"] += x


registry = Registry()
CONTENT_TYPE = "text/plain; version=0.0.4; charset=utf-8"


# ------------------------------------------------------------- middleware --

class RequestIDMiddleware(BaseHTTPMiddleware):
    """Attach a request id, echo it, and record the request metrics."""

    def __init__(self, app: Any, reg: Registry = registry) -> None:
        super().__init__(app)
        self.requests = reg.counter("http_requests_total",
                                    "HTTP requests served, by method, route and status code.",
                                    "method", "route", "code")
        self.duration = reg.histogram("http_request_duration_seconds",
                                      "HTTP request latency in seconds, by method and route.",
                                      "method", "route")
        self.inflight = reg.gauge("http_requests_in_flight", "HTTP requests currently being served.")

    async def dispatch(self, request: Request, call_next: Callable) -> Response:
        rid = request_id_from(request.headers)
        _request_id.value = rid
        request.state.request_id = rid
        self.inflight.add(by=1)
        start = time.perf_counter()
        code = 500
        try:
            response = await call_next(request)
            code = response.status_code
            response.headers[REQUEST_ID_HEADER] = rid
            return response
        finally:
            self.inflight.add(by=-1)
            route = request.scope.get("route")
            pattern = getattr(route, "path", None) or "unmatched"
            self.requests.inc(request.method, pattern, str(code))
            self.duration.observe(request.method, pattern, x=time.perf_counter() - start)
            _request_id.value = ""


# ------------------------------------------------------------------ health --

Check = Callable[[], None]
_checks: dict[str, Check] = {}


def add_check(name: str, check: Check) -> None:
    """Register a readiness component. The check raises to report failure."""
    _checks[name] = check


def run_checks() -> dict[str, Any]:
    components: dict[str, Any] = {}
    failing: list[str] = []
    for name in sorted(_checks):
        start = time.perf_counter()
        try:
            _checks[name]()
            components[name] = {"ok": True}
        except Exception as exc:  # noqa: BLE001 - the whole point is to report it
            components[name] = {"ok": False, "error": str(exc)}
            failing.append(name)
        components[name]["latency_ms"] = round((time.perf_counter() - start) * 1000, 3)
    report: dict[str, Any] = {"ready": not failing, "components": components}
    if failing:
        report["not_ready_because"] = failing
    return report


def install(app: FastAPI, service: str = "artio-ingest-api") -> logging.Logger:
    """Wire logging, the middleware and the three operational routes."""
    log = configure_logging(service)
    app.add_middleware(RequestIDMiddleware)

    @app.get("/v1/live", tags=["ops"], include_in_schema=False)
    def live() -> dict:
        return {"status": "alive"}

    @app.get("/v1/ready", tags=["ops"], include_in_schema=False)
    def ready() -> JSONResponse:
        report = run_checks()
        return JSONResponse(report, status_code=200 if report["ready"] else 503,
                            headers={"Cache-Control": "no-store"})

    @app.get("/metrics", include_in_schema=False)
    def metrics() -> PlainTextResponse:
        return PlainTextResponse(registry.render(), media_type=CONTENT_TYPE)

    return log
