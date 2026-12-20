"""Drop the data, leave the evidence and the machine as it was found.

Removes the Iceberg tables the run created, the synthetic sources, the
warehouse files and the containers it started. Deliberately narrow: only the
`emr` namespace and only the containers named artio-scale-*, because a teardown
that reaches wider than the thing it set up is how somebody loses a database
they were using.
"""

from __future__ import annotations

import json
import pathlib
import shutil
import subprocess
import urllib.error
import urllib.request

CATALOG = "http://localhost:8181"
ROOT = pathlib.Path.home() / ".artio" / "scale"
WAREHOUSE = pathlib.Path.home() / ".artio" / "warehouse" / "emr"
CONTAINERS = ["artio-scale-mysql", "artio-scale-maria"]


def catalog(method: str, path: str):
    req = urllib.request.Request(CATALOG + path, method=method)
    # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- CATALOG is the constant http://localhost:8181; emr-namespace routes, table names from the catalog's own listing
    with urllib.request.urlopen(req, timeout=30) as r:  # nosec B310 -- CATALOG is the constant http://localhost:8181; emr-namespace routes, table names from the catalog's own listing
        body = r.read()
        return json.loads(body) if body else None


def main():
    dropped = failed = 0
    try:
        listing = catalog("GET", "/v1/namespaces/emr/tables")
        for ident in listing.get("identifiers", []):
            name = ident["name"]
            try:
                catalog("DELETE", f"/v1/namespaces/emr/tables/{name}?purgeRequested=true")
                dropped += 1
            except urllib.error.HTTPError:
                failed += 1
    except Exception as exc:  # noqa: BLE001
        print(f"catalog: {exc}")
    print(f"iceberg tables dropped: {dropped} (failed {failed})")

    for path, label in ((ROOT / "data", "synthetic sources"),
                        (ROOT / "state", "run state"),
                        (WAREHOUSE, "warehouse files")):
        if path.exists():
            size = sum(f.stat().st_size for f in path.rglob("*") if f.is_file())
            shutil.rmtree(path, ignore_errors=True)
            print(f"removed {label}: {size / 1e6:.1f} MB")

    for name in CONTAINERS:
        r = subprocess.run(["docker", "rm", "-f", name],
                           capture_output=True, text=True)
        print(f"container {name}: {'removed' if r.returncode == 0 else 'not present'}")

    print()
    print("kept: contracts, run manifests, lineage documents, results and the report "
          "under deploy/scale/artifacts")


if __name__ == "__main__":
    main()
