"""Photograph the touchpoints that are not a form to fill in.

The authoring UI and Artio Orchestra's console are photographed by ui/journey.py and
artio-orchestra/console.py as they are driven. What is left is what a reader wants to
see afterwards: rows of the tables as a downstream reader sees them, the
metrics, the traces, and the lineage graph Marquez draws from every run's
OpenLineage events.

    .venv/bin/python evidence.py tables  <dir> <csv>...      one page per CSV, as rendered tables
    .venv/bin/python evidence.py observability <dir>         Grafana dashboard, Prometheus, Pushgateway, a Tempo trace
    .venv/bin/python evidence.py lineage <dir> [dataset...]  Marquez: the namespaces, each dataset's graph and columns

(the Python is the demo's own, ehr/.venv, which carries Playwright.)
"""
import csv
import html
import os
import sys
import urllib.request
import json

from playwright.sync_api import sync_playwright

def _port(name, default):
    # A host port as ports.sh recorded it (.state/ports.env), unless this
    # shell says otherwise.
    if os.environ.get(name):
        return os.environ[name]
    kept = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".state", "ports.env")
    if os.path.exists(kept):
        for line in open(kept):
            if line.startswith(name + "="):
                return line.split("=", 1)[1].strip()
    return default


GRAFANA = "http://127.0.0.1:" + _port("ARTIO_GRAFANA_PORT", "3000")
PROM = "http://127.0.0.1:" + _port("ARTIO_PROMETHEUS_PORT", "9090")
PUSHGW = "http://127.0.0.1:" + _port("ARTIO_PUSHGATEWAY_PORT", "9093")
MARQUEZ_WEB = "http://127.0.0.1:" + _port("ARTIO_MARQUEZ_WEB_PORT", "3001")
MARQUEZ_API = "http://127.0.0.1:" + _port("ARTIO_MARQUEZ_API_PORT", "5051")
TEMPO = "http://127.0.0.1:" + _port("ARTIO_TEMPO_PORT", "3200")


def page(p, width=1400, height=900):
    b = p.chromium.launch(
            # Headless on Linux (WSL included) with no GPU: without these the
            # page never settles and every click or screenshot waits it out,
            # as onboard-journey.mjs found first. Nothing drawn here needs one.
            args=["--disable-gpu", "--disable-software-rasterizer"] if sys.platform.startswith("linux") else [])
    return b, b.new_page(viewport={"width": width, "height": height})


def shot(pg, path, full=True):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    pg.screenshot(path=path, full_page=full)
    print("[evidence]", path, flush=True)


def tables(out, files):
    with sync_playwright() as p:
        b, pg = page(p, 1500, 600)
        for f in files:
            name = os.path.splitext(os.path.basename(f))[0]
            with open(f, newline="") as fh:
                rows = list(csv.reader(fh))
            head, body = rows[0], rows[1:12]
            cells = "".join(f"<th>{html.escape(c)}</th>" for c in head)
            trs = "".join("<tr>" + "".join(f"<td>{html.escape(c[:38])}</td>" for c in r) + "</tr>" for r in body)
            doc = f"""<html><head><style>
              body{{font:13px/1.4 -apple-system,Helvetica,Arial;margin:24px;color:#1b1b1b}}
              h1{{font-size:16px;margin:0 0 4px}} p{{margin:0 0 12px;color:#555}}
              table{{border-collapse:collapse}} th,td{{border:1px solid #ccc;padding:4px 8px;text-align:left;white-space:nowrap;font-family:Menlo,monospace;font-size:12px}}
              th{{background:#f3f3f3}}</style></head><body>
              <h1>{html.escape(name)}</h1><p>{len(rows)-1} rows sampled · {len(head)} columns · {html.escape(os.path.relpath(f))}</p>
              <table><tr>{cells}</tr>{trs}</table></body></html>"""
            pg.set_content(doc)
            shot(pg, f"{out}/table-{name}.png")
        b.close()


def observability(out):
    with sync_playwright() as p:
        b, pg = page(p, 1600, 1000)
        pg.goto(f"{GRAFANA}/d/artio-platform?orgId=1&from=now-6h&to=now&kiosk", wait_until="networkidle"); pg.wait_for_timeout(6000)
        shot(pg, f"{out}/grafana-artio-platform.png")
        pg.goto(f"{GRAFANA}/d/artio-etl-pipelines?orgId=1&from=now-6h&to=now&kiosk", wait_until="networkidle"); pg.wait_for_timeout(6000)
        shot(pg, f"{out}/grafana-artio-etl-pipelines.png")
        # Prometheus and the Pushgateway keep a connection open, so "network
        # idle" never comes; "load" plus a pause is what a person would do.
        pg.goto(f"{PROM}/query?g0.expr=artio_run_last_succeeded&g0.tab=table", wait_until="load"); pg.wait_for_timeout(4000)
        shot(pg, f"{out}/prometheus-artio-run-last-succeeded.png")
        pg.goto(f"{PROM}/targets", wait_until="load"); pg.wait_for_timeout(3000)
        shot(pg, f"{out}/prometheus-targets.png")
        pg.goto(f"{PUSHGW}/", wait_until="load"); pg.wait_for_timeout(2500)
        shot(pg, f"{out}/pushgateway-groups.png")
        # One trace, found through Tempo's search so the screenshot is of a real run.
        try:
            # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- TEMPO is http://127.0.0.1:$ARTIO_TEMPO_PORT (_port, ports.env); fixed search query
            res = json.load(urllib.request.urlopen(TEMPO + "/api/search?tags=service.name%3Dartio-run&limit=1", timeout=10))  # nosec B310 -- TEMPO is http://127.0.0.1:$ARTIO_TEMPO_PORT (_port, ports.env); fixed search query
            tid = res["traces"][0]["traceID"]
            pg.goto(f"{GRAFANA}/explore?schemaVersion=1&panes=%7B%22t%22:%7B%22datasource%22:%22tempo%22,%22queries%22:%5B%7B%22refId%22:%22A%22,%22datasource%22:%7B%22type%22:%22tempo%22,%22uid%22:%22tempo%22%7D,%22queryType%22:%22traceql%22,%22query%22:%22{tid}%22%7D%5D%7D%7D&orgId=1", wait_until="load"); pg.wait_for_timeout(8000)
            shot(pg, f"{out}/tempo-trace-artio-run.png")
        except Exception as e:  # a missing trace is reported, not hidden
            print("[evidence] no trace screenshot:", e, flush=True)
        b.close()


def lineage(out, datasets):
    """Marquez's own pages, driven as a person would: the search box, then
    the dataset it finds, then the graph that opens. The address bar is not
    used for a dataset page — the web app splits a URL-typed namespace on
    its slashes when given one there."""
    with sync_playwright() as p:
        b, pg = page(p, 1600, 1000)
        pg.goto(f"{MARQUEZ_WEB}/", wait_until="load"); pg.wait_for_timeout(4000)
        shot(pg, f"{out}/marquez-home.png")
        names = []
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- MARQUEZ_API is http://127.0.0.1:$ARTIO_MARQUEZ_API_PORT (_port, ports.env); fixed namespaces route
        for n in json.load(urllib.request.urlopen(f"{MARQUEZ_API}/api/v1/namespaces"))["namespaces"]:  # nosec B310 -- MARQUEZ_API is http://127.0.0.1:$ARTIO_MARQUEZ_API_PORT (_port, ports.env); fixed namespaces route
            if n["name"] == "default":
                continue
            # Page through: the EHR and bank sets put hundreds of tables in the
            # lake's namespace, and the banking day's were past the first 50.
            offset = 0
            while True:
                # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- MARQUEZ_API is a loopback URL; namespace is urllib.parse.quote()d, offset an int counter
                page_ = json.load(urllib.request.urlopen(  # nosec B310 -- MARQUEZ_API is a loopback URL; namespace is urllib.parse.quote()d, offset an int counter
                    f"{MARQUEZ_API}/api/v1/namespaces/{urllib.parse.quote(n['name'], safe='')}/datasets?limit=100&offset={offset}"))["datasets"]
                names.extend(d["name"] for d in page_)
                if len(page_) < 100:
                    break
                offset += 100
        for name in names:
            if datasets and name not in datasets:
                continue
            pg.goto(f"{MARQUEZ_WEB}/", wait_until="load"); pg.wait_for_timeout(2000)
            short = name.rsplit("/", 1)[-1]
            box = pg.locator("#searchBar")
            box.click(); box.fill(short); pg.wait_for_timeout(2500)
            shot(pg, f"{out}/marquez-search-{short}.png", full=False)
            # The result row shows the table's own name under its namespace
            # group ("raw" / "branch"), so that is what is clicked.
            leaf = short.split(".")[-1]
            pg.get_by_text(leaf, exact=True).first.click(); pg.wait_for_timeout(7000)
            shot(pg, f"{out}/marquez-lineage-{short}.png", full=False)
        b.close()


if __name__ == "__main__":
    import urllib.parse
    cmd, out = sys.argv[1], sys.argv[2]
    {"tables": lambda: tables(out, sys.argv[3:]),
     "observability": lambda: observability(out),
     "lineage": lambda: lineage(out, sys.argv[3:])}[cmd]()
