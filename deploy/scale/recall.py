"""How much of the personal data did the classifier actually find?

The schema knows which columns are personal data, because a person wrote it
down. The classifier does not get to see that. Running both over 180 tables
gives the one number a classification feature can be judged on: of the columns
that are personal data, how many were proposed — and of the columns proposed,
how many were not.

Recall is the number that matters here. A missed PII column is unprotected data
nobody knows about; a false positive is an argument at review time. The design
notes have said all along that this is a helper and a human vets it, and this is
the measurement that either supports that claim or embarrasses it.
"""

from __future__ import annotations

import collections
import json
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import emr_schema as S

CONTRACTS = pathlib.Path.home() / ".snook" / "scale" / "out" / "contracts"


def declared(table: str) -> set[str]:
    """Columns the schema says are personal data."""
    return {name for name, _, _, c in S.TABLES[table] if c}


def proposed(contract_path: pathlib.Path) -> set[str]:
    """Columns the classifier proposed, read out of the rendered contract."""
    import yaml
    doc = yaml.safe_load(contract_path.read_text()) or {}
    tok = doc.get("tokenization") or {}
    return {c["name"] for c in tok.get("columns", [])}


def main():
    hits = misses = extras = 0
    per_column_missed = collections.Counter()
    per_column_extra = collections.Counter()
    tables_seen = 0

    for path in sorted(CONTRACTS.glob("*.yaml")):
        stem = path.stem              # e.g. pqt-lab-result
        prefix, _, rest = stem.partition("-")
        table = rest.replace("-", "_")
        if table not in S.TABLES:
            continue
        tables_seen += 1
        want = declared(table)
        got = proposed(path)
        hits += len(want & got)
        for c in want - got:
            misses += 1
            per_column_missed[c] += 1
        for c in got - want:
            extras += 1
            per_column_extra[c] += 1

    total = hits + misses
    if not total:
        print("no contracts to measure yet")
        return

    print(f"contracts measured: {tables_seen}")
    print(f"declared personal-data columns: {total}")
    print(f"  found by the classifier: {hits}  ({hits / total * 100:.1f}% recall)")
    print(f"  missed:                  {misses}")
    print(f"  proposed but not declared: {extras}")
    print()
    if per_column_missed:
        print("most-missed columns:")
        for col, n in per_column_missed.most_common(10):
            print(f"  {col:<20} missed in {n} contracts")
    if per_column_extra:
        print()
        print("proposed but not in the schema's own list:")
        for col, n in per_column_extra.most_common(10):
            print(f"  {col:<20} proposed in {n} contracts")


if __name__ == "__main__":
    main()
