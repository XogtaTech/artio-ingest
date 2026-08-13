"""Roll the per-pipeline results into something readable."""

from __future__ import annotations

import collections
import json
import pathlib
import sys

RESULTS = pathlib.Path.home() / ".snook" / "scale" / "out" / "results"


def load(tag: str) -> list[dict]:
    path = RESULTS / f"{tag}.jsonl"
    if not path.exists():
        return []
    out = []
    for line in path.read_text().splitlines():
        if line.strip():
            out.append(json.loads(line))
    return out


def latest(rows: list[dict]) -> list[dict]:
    """Keep only the last attempt for each pipeline.

    A pipeline can appear more than once: the SQL drift bug was found, fixed,
    and the affected pipelines re-run. The later attempt is the true state, and
    the earlier one is evidence the fix worked — so it stays in the file and is
    simply not counted twice.
    """
    seen = {}
    for r in rows:
        seen[r["pipeline"]] = r
    return list(seen.values())


def main():
    tag = sys.argv[1] if len(sys.argv) > 1 else "full"
    raw = load(tag)
    rows = latest(raw)
    superseded = len(raw) - len(rows)
    if not rows:
        print(f"no results yet for {tag}")
        return

    ok = [r for r in rows if r.get("ok")]
    # A recorded platform gap is not a run failure. The pipeline was authored
    # end to end and there is simply nowhere for it to execute; counting it as
    # a failure would bury the real ones.
    gaps = [r for r in rows if not r.get("ok") and r.get("execution_gap")]
    bad = [r for r in rows if not r.get("ok") and not r.get("execution_gap")]
    print(f"{tag}: {len(ok)} ran, {len(gaps)} authored-but-unrunnable, "
          f"{len(bad)} failed, of {len(rows)}"
          + (f"  ({superseded} superseded by a re-run)" if superseded else ""))
    print()

    by_type = collections.defaultdict(lambda: [0, 0, 0])
    for r in rows:
        slot = 0 if r.get("ok") else (1 if r.get("execution_gap") else 2)
        by_type[r["source_type"]][slot] += 1
    print(f"{'SOURCE TYPE':<12} {'RAN':>4} {'GAP':>4} {'FAIL':>5}")
    for stype, (good, gap, fail) in sorted(by_type.items()):
        print(f"{stype:<12} {good:>4} {gap:>4} {fail:>5}")

    if gaps:
        seen = {}
        for r in gaps:
            seen.setdefault(r["execution_gap"], []).append(r["source_type"])
        print()
        print("authored but unrunnable:")
        for gap, types in seen.items():
            print(f"  [{len(types)}] {gap}")

    if bad:
        print()
        print("failures, grouped by cause:")
        causes = collections.defaultdict(list)
        for r in bad:
            cause = r.get("error") or ""
            if not cause:
                err = (r["steps"].get("stderr") or "").strip().splitlines()
                cause = err[-1][:160] if err else f"exit {r['steps'].get('exit_code')}"
            # Collapse the pipeline-specific parts so like groups with like.
            key = cause
            for token in (r["pipeline"], r["table"], r["target"]):
                key = key.replace(token, "<name>")
            causes[key].append(r["pipeline"])
        for cause, pipes in sorted(causes.items(), key=lambda kv: -len(kv[1])):
            print(f"\n  [{len(pipes)}] {cause}")
            print(f"      e.g. {', '.join(pipes[:5])}")

    if ok:
        secs = sorted(r["seconds"] for r in ok)
        print()
        print(f"timing: median {secs[len(secs)//2]:.1f}s  "
              f"p90 {secs[int(len(secs)*0.9)]:.1f}s  max {secs[-1]:.1f}s  "
              f"total {sum(r['seconds'] for r in rows)/60:.1f} min")
        classified = sum(r["steps"].get("classified_columns", 0) for r in ok)
        fields = sum(r["steps"].get("discovered_fields", 0) for r in ok)
        print(f"columns: {fields} discovered, {classified} classified")


if __name__ == "__main__":
    main()
