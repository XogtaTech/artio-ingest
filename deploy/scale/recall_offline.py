"""Classifier recall and precision, offline: no databases, no API server.

recall.py measures what reached the rendered contracts of a scale run, which
needs the whole estate up. This measures the same thing one step earlier and
with nothing running: it generates each dataset's rows in-process, takes the
first --rows of each table (200, the API's default sample), and puts them
through Classifier.classify_table — the call the API's classify and onboard
endpoints make — then scores the proposals against the labels the dataset was
written with.

Four datasets:

  emr        emr_schema + make_sources      the development set: the
                                            dictionary was written against it
  bank       bank_schema + make_sources     held out (pre-existing)
  mainframe  heldout_mainframe              held out, copybook naming
  varied     heldout_varied                 held out, camelCase, abbreviations,
                                            French, Spanish, German

A column counts as found when the classifier proposes any class for it. Per
dataset it reports recall, precision, recall by signal (the proposal's basis:
values only, names only, both), every miss with what the classifier saw, and
every proposal the labels do not declare.

Run from the repo root with the artio-ingest-api venv, and PYTHONPATH naming
whichever classifier is under test:

    PYTHONPATH=artio-ingest-api/src artio-ingest-api/.venv/bin/python \\
        deploy/scale/recall_offline.py [--json out.json] [--datasets emr,bank]

It needs en_core_web_lg installed, as the API does.
"""

from __future__ import annotations

import argparse
import collections
import importlib
import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))


def _schema_dataset(schema: str):
    """A dataset materialised by make_sources from one of the scale schemas."""
    import make_sources as M
    # nosemgrep: python.lang.security.audit.non-literal-import.non-literal-import -- schema is emr_schema or bank_schema, chosen from the literal DATASETS table below
    S = importlib.import_module(schema)

    def tables():
        return list(S.TABLES)

    def rows(table, n):
        M.S = S                         # make_sources reads the schema from a global
        return M.rows_for(table)[:n]

    def declared(table):
        return {name.upper(): c for name, _, _, c in S.TABLES[table] if c}

    return tables, rows, declared


def _heldout_dataset(module: str):
    # nosemgrep: python.lang.security.audit.non-literal-import.non-literal-import -- module is heldout_mainframe or heldout_varied, chosen from the literal DATASETS table below
    H = importlib.import_module(module)
    return (lambda: list(H.TABLES)), H.rows, H.declared


DATASETS = {
    "emr": lambda: _schema_dataset("emr_schema"),
    "bank": lambda: _schema_dataset("bank_schema"),
    "mainframe": lambda: _heldout_dataset("heldout_mainframe"),
    "varied": lambda: _heldout_dataset("heldout_varied"),
}

# The regions a contract author would tick for each dataset. Region choice is
# the author's (regions.py says why there is no safe default), so it is fixed
# here per dataset rather than tuned: the jurisdictions the data spans.
REGIONS = {
    "emr": "CA,US", "bank": "CA,US", "mainframe": "CA,US",
    "varied": "CA,US,UK,ES,DE",
}


def evaluate(clf, name: str, n_rows: int) -> dict:
    tables, rows_of, declared_of = DATASETS[name]()
    found, misses, extras, class_mismatch = [], [], [], []
    by_basis = collections.Counter()
    declared_total = proposed_total = 0
    for table in tables():
        raw = rows_of(table, n_rows)
        rows = [{k: ("" if v is None else str(v)) for k, v in r.items()} for r in raw]
        want = declared_of(table)
        declared_total += len(want)
        for p in (q.to_dict() for q in clf.classify_table(rows)):
            col = p["column"].upper()
            seen = {"table": table, "column": p["column"], "entity": p["entity"],
                    "class": p["class"], "basis": p["basis"],
                    "hit_rate": p["hit_rate"], "free_text": p["free_text"],
                    "name_entities": p["name_entities"], "agreement": p["agreement"],
                    "note": p["note"]}
            if p["class"]:
                proposed_total += 1
            if col in want and p["class"]:
                found.append(seen)
                by_basis[p["basis"]] += 1
                if p["class"] != want[col][0]:
                    class_mismatch.append({**seen, "declared_class": want[col][0]})
            elif col in want:
                misses.append(seen)
            elif p["class"]:
                extras.append(seen)
    hits = len(found)
    return {
        "dataset": name, "rows_per_table": n_rows, "tables": len(tables()),
        "declared": declared_total, "found": hits,
        "recall": hits / declared_total if declared_total else None,
        "proposed": proposed_total,
        "precision": hits / proposed_total if proposed_total else None,
        "by_basis": {b: by_basis.get(b, 0) for b in ("values", "names", "both")},
        "misses": misses, "extras": extras, "class_mismatch": class_mismatch,
        "found_detail": found,
    }


def _pct(x):
    return "-" if x is None else f"{x * 100:.1f}%"


def show(r: dict) -> None:
    print(f"\n== {r['dataset']}: {r['tables']} tables, {r['rows_per_table']} rows each, "
          f"regions {r.get('regions')}")
    print(f"   recall    {r['found']}/{r['declared']} = {_pct(r['recall'])}")
    print(f"   precision {r['found']}/{r['proposed']} = {_pct(r['precision'])}")
    b = r["by_basis"]
    print(f"   found by: values only {b['values']}, names only {b['names']}, both {b['both']}")
    if r["class_mismatch"]:
        print("   wrong class:", ", ".join(f"{m['table']}.{m['column']} "
                                         f"({m['class']}, declared {m['declared_class']})"
                                         for m in r["class_mismatch"]))
    for m in r["misses"]:
        why = (f"entity={m['entity']} hit={m['hit_rate']} free_text={m['free_text']} "
               f"names={m['name_entities']}")
        print(f"   MISS  {m['table']}.{m['column']}: {why}")
    for e in r["extras"]:
        print(f"   EXTRA {e['table']}.{e['column']}: class={e['class']} basis={e['basis']} "
              f"entity={e['entity']} names={e['name_entities']}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--datasets", default=",".join(DATASETS))
    ap.add_argument("--rows", type=int, default=200)
    ap.add_argument("--regions", help="override every dataset's regions (default: REGIONS)")
    ap.add_argument("--json", help="write the full results here")
    args = ap.parse_args()

    from artio_ingest_api.classifier import Classifier
    import artio_ingest_api.classifier as C
    print(f"classifier: {C.__file__}")

    built: dict[str, Classifier] = {}
    results = []
    for d in (x for x in args.datasets.split(",") if x):
        regions = args.regions or REGIONS[d]
        if regions not in built:
            built[regions] = Classifier(regions=[r for r in regions.split(",") if r])
        r = evaluate(built[regions], d, args.rows)
        r["regions"] = regions
        results.append(r)
        show(r)
    if args.json:
        pathlib.Path(args.json).write_text(json.dumps(
            {"classifier": C.__file__, "results": results}, indent=1))


if __name__ == "__main__":
    main()
