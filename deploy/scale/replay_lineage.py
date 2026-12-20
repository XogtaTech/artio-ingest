"""Replay every lineage document the scale run wrote into Marquez.

artio-run only transmits when it is given a collector URL; otherwise the events
are written beside the run manifest and go no further. This run was launched
without OPENLINEAGE_URL set, so nothing reached Marquez — and nothing was lost
either, because the events are on disk exactly as they would have been sent.

Posting them afterwards is the same operation, which is the point: the file is
the record, and transmission is a delivery detail.
"""

from __future__ import annotations

import json
import pathlib
import sys
import urllib.error
import urllib.request

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import lineage_check as L

STATE = pathlib.Path.home() / ".artio" / "scale" / "state"
# nosemgrep: python.lang.security.audit.insecure-transport.urllib.insecure-request-object.insecure-request-object -- plain http to Marquez on localhost:5051, the loopback lineage collector the scale run used
MARQUEZ = "http://localhost:5051/api/v1/lineage"


def post(event: dict) -> tuple[bool, str]:
    body = json.dumps(event).encode()
    # nosemgrep: python.lang.security.audit.insecure-transport.urllib.insecure-request-object.insecure-request-object -- plain http to the MARQUEZ constant on localhost:5051 (loopback)
    req = urllib.request.Request(
        MARQUEZ, data=body, method="POST",
        headers={"content-type": "application/json"})
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- MARQUEZ is the constant http://localhost:5051/api/v1/lineage; body is an openlineage.json the scale run wrote
        with urllib.request.urlopen(req, timeout=30) as r:  # nosec B310 -- MARQUEZ is the constant http://localhost:5051/api/v1/lineage; body is an openlineage.json the scale run wrote
            return 200 <= r.status < 300, str(r.status)
    except urllib.error.HTTPError as e:
        return False, f"{e.code}: {e.read()[:200].decode(errors='replace')}"
    except Exception as exc:  # noqa: BLE001
        return False, f"{type(exc).__name__}: {exc}"


def main():
    files = sorted(STATE.glob("*/runs/*/openlineage.json"))
    sent = failed = 0
    first_error = ""
    for path in files:
        for ev in L.events(path):
            ok, detail = post(ev)
            if ok:
                sent += 1
            else:
                failed += 1
                if not first_error:
                    first_error = detail
    print(f"lineage documents: {len(files)}")
    print(f"events posted: {sent}, failed: {failed}")
    if first_error:
        print(f"first error: {first_error}")


if __name__ == "__main__":
    main()
