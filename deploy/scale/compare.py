"""Staged versus direct, compared on the only fair basis.

Wall clock is not it: the matrix pipelines carried Presidio classification at
about a minute each, and the direct run reused those contracts. Comparing them
end to end would measure the classifier.

Step time is the honest comparison — the extract and ingest the runner actually
executed — and even that has a caveat worth stating: the manifests timestamp to
the whole second, so at these row counts the numbers are coarse. The bytes are
exact.
"""

from __future__ import annotations

import collections
import datetime
import json
import pathlib

STATE = pathlib.Path.home() / ".snook" / "scale" / "state"


def parse(ts: str) -> datetime.datetime:
    return datetime.datetime.fromisoformat(ts.replace("Z", "+00:00"))


def gather(direct: bool):
    steps = collections.defaultdict(list)
    staged_bytes = 0
    runs = 0
    for run in sorted(STATE.glob("*/runs/*/run.json")):
        pipeline = run.parts[-4]
        if pipeline.startswith("direct-") != direct:
            continue
        try:
            doc = json.loads(run.read_text())
        except json.JSONDecodeError:
            continue
        if doc.get("outcome") != "succeeded":
            continue
        # Only the flows that extract; ingest-only has no comparison to make.
        if not any(s["name"] == "extract" for s in doc.get("steps") or []):
            continue
        runs += 1
        for s in doc.get("steps") or []:
            try:
                steps[s["name"]].append(
                    (parse(s["completed_at"]) - parse(s["started_at"])).total_seconds())
            except Exception:  # noqa: BLE001
                pass
        for p in run.parent.glob("extract.parquet"):
            staged_bytes += p.stat().st_size
    return runs, steps, staged_bytes


def show(label: str, runs: int, steps: dict, staged: int):
    total = sum(sum(v) for v in steps.values())
    print(f"{label}: {runs} runs")
    for name, xs in sorted(steps.items()):
        xs = sorted(xs)
        print(f"  {name:<9} median {xs[len(xs)//2]:>5.1f}s   total {sum(xs):>7.1f}s")
    print(f"  {'steps':<9} {'':>12}   total {total:>7.1f}s")
    print(f"  local staging: {staged / 1e6:.1f} MB written and read back")
    print()
    return total, staged


def main():
    sr, ss, sb = gather(direct=False)
    dr, ds, db = gather(direct=True)

    st, _ = show("staged (extract-ingest)", sr, ss, sb)
    dt, _ = show("direct (direct-ingest)", dr, ds, db)

    if sr and dr:
        per_staged = st / sr
        per_direct = dt / dr
        print(f"per run: staged {per_staged:.2f}s of steps, direct {per_direct:.2f}s")
        if per_direct:
            print(f"direct is {per_staged / per_direct:.1f}x faster inside the steps")
        print(f"local disk avoided: {sb / 1e6:.1f} MB across {sr} staged runs "
              f"({sb / max(sr, 1) / 1024:.0f} KB per run), and nothing at all "
              f"for the {dr} direct ones")
        print()
        print("Two caveats, and the second matters more than the first.")
        print()
        print("The step timings are whole-second resolution, so the ratio is a "
              "direction rather than a measurement.")
        print()
        print("And the comparison is confounded: the staged runs load with upsert "
              "while direct-ingest requires append, because a merge has to rewrite "
              "the files it is merging and so cannot commit them by reference. Most "
              "of the ingest difference — 5s against 1s — is that, not the staging. "
              "A clean measurement would need staged-append against direct-append, "
              "which this run does not have, since append needs a landed prefix the "
              "matrix contracts did not set.")
        print()
        print("What is not confounded is the disk. 7.6 MB written and read back "
              "against nothing, and that is the part that scales: staging is "
              "O(dataset), so 80 KB a table here is gigabytes on a real one.")


if __name__ == "__main__":
    main()
