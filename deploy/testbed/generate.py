#!/usr/bin/env python3
"""Generate ingestion sources with data that is actually worth classifying.

The existing live-run harness (tests/liverun_driver.py) populates PATIENT and
CLAIM tables of healthcare data. Useful for exercising extract and load, useless
for exercising *classification*: not one column in it is a PAN, a SIN or a phone
number, so a classifier run against it correctly finds nothing and proves
nothing.

This generates sources that have something to find:

    customers   card_number   Luhn-valid test PANs      -> pci, vault-token
                sin           Luhn-valid 9-digit        -> pii, fpe
                phone         North American format     -> pii, fpe
                email                                   -> pii, fpe
                branch_code   nothing sensitive         -> passthrough
                notes         free text, sometimes with a PAN hiding in it

The last column is the point of the DLP scan: a PAN in free text that nobody
declared. A classifier that only looks at declared columns misses it, which is
why secure-ingestion-design.md §6.2 has a Luhn scan over non-tokenized string
columns at all.

Everything here is synthetic. The PANs are the standard test numbers that every
payment sandbox uses and no issuer has ever issued; the SINs are Luhn-valid but
drawn from a range Canada does not assign. They are format-realistic, which is
what makes them classifiable — see ui-integration-design.md §5.2 — and they are
not anybody's data.
"""

import argparse
import json
import pathlib
import random
import sys

# Standard test PAN prefixes. Luhn-valid, universally recognised as test data.
TEST_PAN_PREFIXES = [
    "411111111111",  # Visa
    "550000555555",  # Mastercard
    "378282246310",  # Amex (15 digit)
    "601111111111",  # Discover
]

FIRST = ["ANA", "BEN", "CARA", "DEV", "EMMA", "FARID", "GIA", "HANK", "IRIS", "JUN",
         "KIRA", "LUC", "MEI", "NOAH", "OMAR", "PRIYA", "QUINN", "RAJ", "SARA", "TOM"]
LAST = ["SMITH", "NG", "PATEL", "GARCIA", "OKAFOR", "KIM", "ROSSI", "DUBE", "WONG",
        "OSEI", "TREMBLAY", "SINGH", "MARTIN", "CHEN", "ALI"]
BRANCHES = ["TOR-01", "MTL-04", "VAN-02", "CGY-07", "OTT-03", "HAL-01"]


def luhn_check_digit(payload: str) -> str:
    """Return the check digit that makes payload a valid Luhn number."""
    total = 0
    # The check digit sits at position 0 from the right, so payload digits are
    # at positions len(payload) down to 1.
    for i, ch in enumerate(payload):
        pos = len(payload) - i
        v = int(ch)
        if pos % 2 == 1:
            v *= 2
            if v > 9:
                v -= 9
        total += v
    return str((10 - total % 10) % 10)


def luhn_valid(number: str) -> bool:
    total = 0
    n = len(number)
    for i, ch in enumerate(number):
        pos = n - 1 - i
        v = int(ch)
        if pos % 2 == 1:
            v *= 2
            if v > 9:
                v -= 9
        total += v
    return total % 10 == 0


def make_pan(rng: random.Random) -> str:
    prefix = rng.choice(TEST_PAN_PREFIXES)
    width = 15 if prefix.startswith("37") else 16
    body = prefix + "".join(str(rng.randint(0, 9)) for _ in range(width - 1 - len(prefix)))
    return body + luhn_check_digit(body)


def make_sin(rng: random.Random) -> str:
    """A Luhn-valid 9-digit SIN in the RESERVED leading-8 range.

    Canada does not assign SINs beginning with 8, so these cannot be anyone's.
    That is deliberate and it has a consequence worth understanding: Presidio's
    CaSinRecognizer correctly refuses them, so value-based classification finds
    nothing in this column.

    That is not a defect in the test bed — it is the most valuable case in it.
    It reproduces exactly the situation ui-integration-design.md §5.2 warns
    about: a dev environment whose values classify clean while the column is
    genuinely sensitive. The `names` basis (§4.5) is what catches it, and this
    column is how you prove the backstop works.

    Generating assignable-range SINs would make the column classify at the cost
    of emitting numbers that collide with real ones — roughly 40 million of the
    10^8 valid values are issued. Not worth it for a fixture.
    """
    body = "8" + "".join(str(rng.randint(0, 9)) for _ in range(7))
    return body + luhn_check_digit(body)


def make_phone(rng: random.Random) -> str:
    # 555 exchange is reserved for fiction.
    return f"({rng.choice([416, 514, 604, 403, 613])}) 555-{rng.randint(1000, 9999):04d}"


def make_note(rng: random.Random, pan: str) -> str:
    """Free text. One in twenty hides a PAN, which is what the DLP scan is for."""
    base = rng.choice([
        "customer called about statement",
        "address change requested",
        "disputed transaction, escalated",
        "paperless billing enabled",
        "branch visit, ID verified",
    ])
    if rng.random() < 0.05:
        return f"{base} - card on file {pan}"
    return base


def rows(n: int, seed: int):
    rng = random.Random(seed)
    for i in range(1, n + 1):
        pan = make_pan(rng)
        yield {
            "customer_id": 100000 + i,
            "first_name": rng.choice(FIRST),
            "last_name": rng.choice(LAST),
            "card_number": pan,
            "sin": make_sin(rng),
            "phone": make_phone(rng),
            "email": f"{rng.choice(FIRST).lower()}.{rng.choice(LAST).lower()}{i}@example.com",
            "branch_code": rng.choice(BRANCHES),
            "notes": make_note(rng, pan),
            "updated_ts": f"2026-{rng.randint(1, 8):02d}-{rng.randint(1, 28):02d}T{rng.randint(0, 23):02d}:00:00",
        }


DDL = """CREATE TABLE IF NOT EXISTS customers (
    customer_id   integer PRIMARY KEY,
    first_name    varchar(50),
    last_name     varchar(50),
    card_number   varchar(19),
    sin           varchar(9),
    phone         varchar(20),
    email         varchar(120),
    branch_code   varchar(10),
    notes         varchar(500),
    updated_ts    timestamp NOT NULL
);
"""


def sql_literal(v) -> str:
    if isinstance(v, int):
        return str(v)
    return "'" + str(v).replace("'", "''") + "'"


def write_sql(path: pathlib.Path, n: int, seed: int) -> None:
    cols = ["customer_id", "first_name", "last_name", "card_number", "sin",
            "phone", "email", "branch_code", "notes", "updated_ts"]
    with path.open("w") as f:
        f.write(DDL)
        f.write("\n")
        for r in rows(n, seed):
            values = ", ".join(sql_literal(r[c]) for c in cols)
            f.write(f"INSERT INTO customers ({', '.join(cols)}) VALUES ({values});\n")  # nosec B608 -- writes a SQL file, executes nothing: columns are the literal cols list; values via sql_literal(), which doubles single quotes


def write_jsonl(path: pathlib.Path, n: int, seed: int) -> None:
    with path.open("w") as f:
        for r in rows(n, seed):
            f.write(json.dumps(r) + "\n")


def write_csv(path: pathlib.Path, n: int, seed: int) -> None:
    import csv
    cols = ["customer_id", "first_name", "last_name", "card_number", "sin",
            "phone", "email", "branch_code", "notes", "updated_ts"]
    with path.open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=cols)
        w.writeheader()
        for r in rows(n, seed):
            w.writerow(r)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--rows", type=int, default=2000)
    ap.add_argument("--seed", type=int, default=4451,
                    help="fixed by default: the same data every time, so a "
                         "classification result is reproducible")
    ap.add_argument("--out", type=pathlib.Path, default=pathlib.Path("deploy/testbed/data"))
    args = ap.parse_args()

    args.out.mkdir(parents=True, exist_ok=True)
    write_sql(args.out / "customers.sql", args.rows, args.seed)
    write_jsonl(args.out / "customers.jsonl", args.rows, args.seed)
    write_csv(args.out / "customers.csv", args.rows, args.seed)

    # Self-check. Generating PANs that fail Luhn would make the whole bed
    # useless: Presidio's CREDIT_CARD recogniser is Luhn-checked, so it would
    # find nothing and the failure would look like a classifier bug.
    bad = 0
    checked = 0
    for r in rows(min(args.rows, 500), args.seed):
        checked += 1
        if not luhn_valid(r["card_number"]):
            bad += 1
            print(f"NOT LUHN-VALID: {r['card_number']}", file=sys.stderr)
        if not luhn_valid(r["sin"]):
            bad += 1
            print(f"SIN NOT LUHN-VALID: {r['sin']}", file=sys.stderr)
    if bad:
        print(f"{bad} invalid values in {checked} rows", file=sys.stderr)
        return 1

    print(f"wrote {args.rows} rows to {args.out}/ (sql, jsonl, csv)")
    print(f"self-check: {checked} rows, all card_number and sin values Luhn-valid")
    return 0


if __name__ == "__main__":
    sys.exit(main())
