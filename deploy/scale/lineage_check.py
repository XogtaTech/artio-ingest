"""What the run actually published as lineage.

The events live in an openlineage_events array inside one document. Reading
the file as JSONL yields strings instead of objects and fails on the first
attribute access, which is easy to misread as "no lineage was emitted".
"""

from __future__ import annotations

import collections
import json
import pathlib

STATE = pathlib.Path.home() / ".snook" / "scale" / "state"


def events(path: pathlib.Path):
    """Yield each OpenLineage event in the file.

    snook-run writes a document with an openlineage_events array rather than
    one event per line, so reading it as JSONL yields strings and fails
    confusingly on the first .get().
    """
    try:
        doc = json.loads(path.read_text())
    except json.JSONDecodeError:
        return
    if isinstance(doc, dict):
        yield from doc.get("openlineage_events") or []
    elif isinstance(doc, list):
        yield from doc


def main():
    files = sorted(STATE.glob("*/runs/*/openlineage.json"))
    totals = collections.Counter()
    masked_cols = collections.Counter()
    per_pipeline = {}

    for path in files:
        pipeline = path.parts[-4]
        for ev in events(path):
            totals[ev.get("eventType", "?")] += 1
            for out in ev.get("outputs") or []:
                facets = out.get("facets") or {}
                cl = (facets.get("columnLineage") or {}).get("fields") or {}
                schema = (facets.get("schema") or {}).get("fields") or []
                masked = sum(
                    1 for spec in cl.values()
                    for inp in (spec.get("inputFields") or [])
                    if inp.get("transformations") and any(
                        t.get("masking") for t in inp["transformations"]))
                # Older shape: masking flagged on the field spec itself.
                if not masked:
                    masked = sum(1 for spec in cl.values() if spec.get("masking"))
                per_pipeline[pipeline] = {
                    "columns": len(cl), "schema_fields": len(schema), "masked": masked,
                    "dataset": out.get("name"),
                }
                masked_cols[pipeline] = masked

    print(f"lineage files: {len(files)} across {len(per_pipeline)} pipelines")
    print("event types:", dict(totals))
    if per_pipeline:
        with_cl = [p for p, v in per_pipeline.items() if v["columns"]]
        print(f"pipelines with column lineage: {len(with_cl)}/{len(per_pipeline)}")
        total_cols = sum(v["columns"] for v in per_pipeline.values())
        total_masked = sum(v["masked"] for v in per_pipeline.values())
        print(f"column nodes: {total_cols}, masked: {total_masked}")
        sample = next(iter(per_pipeline.items()))
        print("sample:", sample[0], sample[1])


if __name__ == "__main__":
    main()
