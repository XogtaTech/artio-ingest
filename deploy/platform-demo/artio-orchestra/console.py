"""Drive Artio Orchestra's console in a real browser: switch to the project, photograph
the overview, jobs, environments and lineage, press Run now on a job, and
photograph the run as it lands.

    python3 console.py <shots dir> [job_id ...]
"""
import os
import json
import urllib.request
import sys
import time

from playwright.sync_api import sync_playwright

def _port(name, default):
    # A host port as ports.sh recorded it (.state/ports.env), unless this
    # shell says otherwise.
    if os.environ.get(name):
        return os.environ[name]
    kept = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), ".state", "ports.env")
    if os.path.exists(kept):
        for line in open(kept):
            if line.startswith(name + "="):
                return line.split("=", 1)[1].strip()
    return default


API = os.environ.get("ARTIO_ORCHESTRA_API", "http://127.0.0.1:" + _port("ARTIO_ORCHESTRA_PORT", "8080"))
UI = "http://127.0.0.1:" + _port("ARTIO_ORCHESTRA_UI_PORT", "5174") + "/"
PROJECT = "retail-banking"
OPERATOR = os.environ.get("USER") or "operator"


def _epoch(iso):
    from datetime import datetime, timezone
    return datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp()


def newest_run_status(job, since, timeout=7200):
    """The terminal status of the run of `job` created after `since`."""
    hdr = {"X-Artio-Orchestra-Project-ID": PROJECT, "X-Artio-Orchestra-Operator-ID": OPERATOR}
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            req = urllib.request.Request(API + f"/projects/{PROJECT}/runs?limit=50", headers=hdr)
            # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- API is ARTIO_ORCHESTRA_API or http://127.0.0.1:$ARTIO_ORCHESTRA_PORT; path is the fixed PROJECT runs route
            runs = json.load(urllib.request.urlopen(req, timeout=30))  # nosec B310 -- API is ARTIO_ORCHESTRA_API or http://127.0.0.1:$ARTIO_ORCHESTRA_PORT; path is the fixed PROJECT runs route
        except Exception:
            runs = []
        # Only a run that started after Run now was clicked counts: the
        # job's previous run may well have succeeded, and that is not the
        # answer to the question asked here.
        for r in sorted(runs, key=lambda r: r.get("started_at") or "", reverse=True):
            if r.get("job_id") != job:
                continue
            started = r.get("started_at") or ""
            if started and _epoch(started) < since - 5:
                break
            st = r.get("status") or ""
            if st in ("SUCCESS", "FAILED", "CANCELLED", "TIMEOUT", "SKIPPED"):
                return st
            break  # newest run of this job is still going
        time.sleep(5)
    return "TIMEOUT"


def main():
    shots = sys.argv[1]
    jobs = sys.argv[2:]
    n = [0]
    with sync_playwright() as p:
        b = p.chromium.launch(
            # Headless on Linux (WSL included) with no GPU: without these the
            # page never settles and every click or screenshot waits it out,
            # as onboard-journey.mjs found first. Nothing drawn here needs one.
            args=["--disable-gpu", "--disable-software-rasterizer"] if sys.platform.startswith("linux") else [])
        pg = b.new_page(viewport={"width": 1400, "height": 900})

        def shot(label):
            n[0] += 1
            pg.screenshot(path=f"{shots}/artio-orchestra-{n[0]:02d}-{label}.png", full_page=True)
            print(f"[artio-orchestra] {n[0]:02d} {label}", flush=True)

        def nav(name):
            pg.get_by_role("button", name=name).first.click(); pg.wait_for_timeout(1500)

        pg.goto(UI); pg.wait_for_timeout(2000)
        for i, v in ((0, PROJECT), (1, OPERATOR)):
            box = pg.locator("input").nth(i)
            box.fill(v); box.press("Enter"); box.blur(); pg.wait_for_timeout(500)
        pg.get_by_role("button", name="Refresh").click(); pg.wait_for_timeout(2500)
        head = pg.locator("body").inner_text()[:400].replace("\n", " ")
        print("[artio-orchestra] header:", head[:160])
        shot("overview")
        nav("Jobs"); shot("jobs")
        nav("Environments"); shot("environments")
        nav("Lineage"); pg.wait_for_timeout(1500); shot("lineage")
        if not jobs:
            # With nothing to start, the Runs page is the record of the day.
            nav("Runs"); pg.wait_for_timeout(2000); shot("runs")

        for spec in jobs:
            # job, or job@name=value,name=value — the run's parameters, typed
            # into the console's field beside Run now.
            job, _, params = spec.partition("@")
            started = time.time()
            nav("Jobs")
            row = pg.locator("tr", has_text=job).first
            if params:
                row.get_by_label(f"Run parameters for {job}").fill(params)
                pg.wait_for_timeout(300)
            row.get_by_role("button", name="Run now").click()
            pg.wait_for_timeout(1500)
            shot(f"run-now-{job}")
            nav("Runs")
            # The run was started from the page; its outcome is read from the
            # Master API rather than scraped, because the Runs page shows a
            # bounded list and a busy day pushes the newest run off it. The
            # page is refreshed and photographed once the run is terminal.
            status = newest_run_status(job, started)
            pg.get_by_role("button", name="Refresh").click(); pg.wait_for_timeout(2500)
            shot(f"runs-{job}-{status.lower()}")
            print(f"[artio-orchestra] {job}: {status}", flush=True)
        b.close()


if __name__ == "__main__":
    main()
