#!/usr/bin/env python3
"""Generate the five file-format sources for the end-to-end test.

    python3 deploy/testbed/make_sources.py

Produces, from one row generator so every format holds identical data:

    customers.csv          delimited text
    customers.parquet      columnar, snappy
    customers.avro         row-oriented, deflate
    customers.ebcdic       EBCDIC cp037 fixed-width + a COBOL copybook
    customers.fixed        ASCII fixed-width + a copybook

Identical content across formats is the point: any difference the pipeline shows
downstream is the pipeline's, not the fixture's. Classification results in
particular should agree, and where they do not the decoder is the suspect.

# EBCDIC and fixed-width

Both are laid out from the same COBOL copybook, so the record length and field
offsets are shared and only the encoding differs. That isolates the code-page
handling: if `snook-decode` reads the ASCII one correctly and the EBCDIC one
wrongly, the fault is in the translation, not in the layout.

Every field is PIC X (display) — no packed decimal or COMP-3 here. Those are
worth testing and are a separate exercise; this fixture is about getting five
formats through the pipeline, not about exercising every numeric encoding.
"""

import argparse
import csv
import io
import json
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from generate import rows  # noqa: E402  the shared row generator

# name, width. Order is the physical record layout, shared by both fixed formats.
LAYOUT = [
    ("CUSTOMER-ID", 10),
    ("FIRST-NAME", 20),
    ("LAST-NAME", 20),
    ("CARD-NUMBER", 19),
    ("SIN", 9),
    ("PHONE", 20),
    ("EMAIL", 40),
    ("BRANCH-CODE", 10),
    ("NOTES", 60),
    ("UPDATED-TS", 19),
]
RECLEN = sum(w for _, w in LAYOUT)

FIELD_OF = {
    "CUSTOMER-ID": "customer_id", "FIRST-NAME": "first_name", "LAST-NAME": "last_name",
    "CARD-NUMBER": "card_number", "SIN": "sin", "PHONE": "phone", "EMAIL": "email",
    "BRANCH-CODE": "branch_code", "NOTES": "notes", "UPDATED-TS": "updated_ts",
}

COLUMNS = ["customer_id", "first_name", "last_name", "card_number", "sin",
           "phone", "email", "branch_code", "notes", "updated_ts"]


def copybook() -> str:
    lines = ["       01  CUSTOMER-RECORD."]
    for name, width in LAYOUT:
        lines.append(f"           05  {name:<14} PIC X({width:03d}).")
    return "\n".join(lines) + "\n"


def fixed_record(row: dict) -> str:
    out = []
    for name, width in LAYOUT:
        v = str(row[FIELD_OF[name]])[:width]
        out.append(v.ljust(width))
    return "".join(out)


def write_csv(path, data):
    with path.open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=COLUMNS)
        w.writeheader()
        for r in data:
            w.writerow(r)


def write_parquet(path, data):
    import pyarrow as pa
    import pyarrow.parquet as pq
    table = pa.table({c: pa.array([str(r[c]) for r in data]) for c in COLUMNS})
    pq.write_table(table, path, compression="snappy")


def write_avro(path, data):
    import fastavro
    schema = {
        "type": "record", "name": "Customer", "namespace": "com.xogtatech.snook",
        "fields": [{"name": c, "type": "string"} for c in COLUMNS],
    }
    with path.open("wb") as f:
        fastavro.writer(f, fastavro.parse_schema(schema),
                        [{c: str(r[c]) for c in COLUMNS} for r in data],
                        codec="deflate")


def write_fixed(path, data, encoding: str):
    """Fixed-width. encoding is 'ascii' or 'cp037' (EBCDIC)."""
    with path.open("wb") as f:
        for r in data:
            f.write(fixed_record(r).encode(encoding))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--rows", type=int, default=2000)
    ap.add_argument("--seed", type=int, default=4451)
    ap.add_argument("--out", type=pathlib.Path,
                    default=pathlib.Path("deploy/testbed/data"))
    args = ap.parse_args()

    args.out.mkdir(parents=True, exist_ok=True)
    data = list(rows(args.rows, args.seed))

    (args.out / "customers.cpy").write_text(copybook())
    write_csv(args.out / "customers.csv", data)
    write_parquet(args.out / "customers.parquet", data)
    write_avro(args.out / "customers.avro", data)
    write_fixed(args.out / "customers.fixed", data, "ascii")
    write_fixed(args.out / "customers.ebcdic", data, "cp037")

    # JSONL kept for the API's file reader.
    with (args.out / "customers.jsonl").open("w") as f:
        for r in data:
            f.write(json.dumps({c: str(r[c]) for c in COLUMNS}) + "\n")

    print(f"record length: {RECLEN} bytes, {len(LAYOUT)} fields")
    for name in ("customers.csv", "customers.parquet", "customers.avro",
                 "customers.fixed", "customers.ebcdic", "customers.jsonl",
                 "customers.cpy"):
        p = args.out / name
        print(f"  {name:<22} {p.stat().st_size:>10,} bytes")

    # The EBCDIC file must not be readable as ASCII, or the fixture is not
    # actually testing the code page.
    raw = (args.out / "customers.ebcdic").read_bytes()[:RECLEN]
    if b"ANA" in raw or b"SMITH" in raw:
        print("EBCDIC file contains ASCII text — encoding did not apply", file=sys.stderr)
        return 1
    if raw.decode("cp037")[10:13].strip() == "":
        print("EBCDIC record does not decode back to a name", file=sys.stderr)
        return 1
    print(f"\nEBCDIC check: first record decodes to "
          f"{raw.decode('cp037')[10:30].strip()!r} and is not ASCII-readable")
    return 0


if __name__ == "__main__":
    sys.exit(main())
