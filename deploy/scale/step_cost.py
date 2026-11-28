"""What the multi-step shape actually costs, measured.

The manifests and the custody chain were written for a pipeline whose stages
ran on different machines. On one machine the staging round-trip is pure
overhead in principle — extract writes a Parquet file and hashes it, load reads
it back and verifies the hash — so the question is how much, in seconds and in
bytes, against what it buys.
"""

from __future__ import annotations

import collections
import datetime
import json
import pathlib

STATE = pathlib.Path.home() / ".artio" / "scale" / "state"


def parse(ts: str) -> datetime.datetime:
    return datetime.datetime.fromisoformat(ts.replace("Z", "+00:00"))


def main():
    per_step = collections.defaultdict(list)
    totals = []
    staged_bytes = 0
    landed_rows = 0
    flows = collections.Counter()

    for run in sorted(STATE.glob("*/runs/*/run.json")):
        try:
            doc = json.loads(run.read_text())
        except json.JSONDecodeError:
            continue
        if doc.get("outcome") != "succeeded":
            continue
        flows[doc.get("flow", "?")] += 1
        steps = doc.get("steps") or []
        for s in steps:
            try:
                dt = (parse(s["completed_at"]) - parse(s["started_at"])).total_seconds()
            except Exception:  # noqa: BLE001
                continue
            per_step[s["name"]].append(dt)
        try:
            total = (parse(doc["completed_at"]) - parse(doc["started_at"])).total_seconds()
            totals.append(total)
        except Exception:  # noqa: BLE001
            pass

        # The staged file extract writes and load reads back.
        for parquet in run.parent.glob("extract.parquet"):
            staged_bytes += parquet.stat().st_size
        ingest = run.parent / "ingest.manifest.json"
        if ingest.exists():
            try:
                landed_rows += json.loads(ingest.read_text()).get("rows", 0) or 0
            except json.JSONDecodeError:
                pass

    print(f"successful runs analysed: {len(totals)}   flows: {dict(flows)}")
    print()
    print(f"{'STEP':<12} {'RUNS':>5} {'MEDIAN':>8} {'TOTAL':>9}")
    for name, xs in sorted(per_step.items(), key=lambda kv: -sum(kv[1])):
        xs = sorted(xs)
        print(f"{name:<12} {len(xs):>5} {xs[len(xs)//2]:>7.2f}s {sum(xs):>8.1f}s")

    if totals:
        t = sorted(totals)
        print()
        print(f"end-to-end median {t[len(t)//2]:.2f}s, total {sum(t):.0f}s")
        step_total = sum(sum(xs) for xs in per_step.values())
        print(f"time inside steps: {step_total:.0f}s "
              f"({step_total / sum(t) * 100:.0f}% of run wall clock)")
        print(f"orchestration overhead: {sum(t) - step_total:.0f}s "
              f"({(sum(t) - step_total) / sum(t) * 100:.0f}%) — process spawn, drift "
              f"check, DQ, manifest and lineage writes")

    print()
    print(f"staged parquet written then read back: {staged_bytes / 1e6:.1f} MB")
    print(f"rows landed: {landed_rows:,}")
    if landed_rows:
        print(f"staging cost per row: {staged_bytes / landed_rows:.0f} bytes written "
              f"to disk purely to hand between two processes on one machine")


if __name__ == "__main__":
    main()
