"""Keep the evidence, drop the data.

Run manifests and lineage documents are the point of the run — they are what a
later question gets answered from. The rows are not: they were synthetic, and
2,000 of them per table proved the path works.

Manifests are copied rather than summarised. A summary of a chain of custody is
not a chain of custody, and the digests only mean anything in full.
"""

from __future__ import annotations

import json
import pathlib
import shutil

ROOT = pathlib.Path.home() / ".snook" / "scale"
STATE = ROOT / "state"
DEST = pathlib.Path(__file__).parent / "artifacts"


def main():
    manifests = DEST / "manifests"
    lineage = DEST / "lineage"
    for d in (manifests, lineage):
        d.mkdir(parents=True, exist_ok=True)

    runs = kept = events = 0
    for run in sorted(STATE.glob("*/runs/*/run.json")):
        pipeline = run.parts[-4]
        stamp = run.parts[-2]
        runs += 1
        # One directory per pipeline run, flattened so the name carries the
        # provenance without needing the tree.
        for name in ("run.json", "extract.manifest.json", "ingest.manifest.json"):
            src = run.parent / name
            if src.exists():
                shutil.copy2(src, manifests / f"{pipeline}__{stamp}__{name}")
                kept += 1
        ol = run.parent / "openlineage.json"
        if ol.exists():
            shutil.copy2(ol, lineage / f"{pipeline}__{stamp}.json")
            try:
                events += len(json.loads(ol.read_text()).get("openlineage_events") or [])
            except json.JSONDecodeError:
                pass

    size = sum(f.stat().st_size for f in DEST.rglob("*") if f.is_file())
    print(f"runs preserved: {runs}")
    print(f"manifest files: {kept}")
    print(f"lineage documents: {len(list(lineage.glob('*.json')))} "
          f"holding {events} events")
    print(f"artifacts total: {size / 1e6:.1f} MB")


if __name__ == "__main__":
    main()
