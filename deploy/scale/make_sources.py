"""Materialise the EMR schema into every source type the platform reads.

The same rows land in all ten, so a difference downstream is a difference in the
platform rather than in the data. Row counts are modest on purpose: this run is
about breadth — 180 pipelines through the real authoring and execution path —
not about volume, which the earlier liverun already covered at 100k rows.
"""

from __future__ import annotations

import csv
import json
import os
import pathlib
import random
import struct
import subprocess
import sys
import zlib

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import importlib

# The schema to materialise: the EMR set's by default, the bank's with
# SCALE_SCHEMA=bank_schema. Both have the same shape.
# nosemgrep: python.lang.security.audit.non-literal-import.non-literal-import -- module name is SCALE_SCHEMA (emr_schema or bank_schema) set by whoever runs this generator; resolves beside this script (sys.path[0])
S = importlib.import_module(os.environ.get("SCALE_SCHEMA", "emr_schema"))

ROOT = pathlib.Path(os.environ.get("SCALE_ROOT", pathlib.Path.home() / ".artio" / "scale"))
DATA = ROOT / "data"
ROWS = int(os.environ.get("SCALE_ROWS", "2000"))

FIRST = ["ANA", "BEN", "CARA", "DEV", "EMMA", "FARID", "GIA", "HANK", "IRIS", "JUN",
         "KAI", "LENA", "MO", "NIA", "OMAR", "PRIYA", "QUINN", "RAV", "SOFIA", "TOM"]
LAST = ["SMITH", "NG", "PATEL", "GARCIA", "OKAFOR", "KIM", "ROSSI", "DUBE", "WONG",
        "OSEI", "HAIDER", "LOPEZ", "MURPHY", "SATO", "IVANOV"]
# Test card numbers — the published Luhn-valid samples, so a DLP scan has
# something real to find without any actual PAN existing anywhere.
CARDS = ["4111111111111111", "5555555555554444", "378282246310005",
         "6011111111111117", "3530111333300000"]
DX = ["E11.9", "I10", "J45.909", "M54.5", "F41.1", "K21.9", "N39.0", "Z00.00"]
CPT = ["99213", "99214", "80053", "85025", "93000", "71046"]
LOINC = ["2345-7", "718-7", "4544-3", "2160-0", "2951-2"]

# Clinical free text, written here: short plausible phrases, some carrying a
# name, a date or a phone number the way real notes do. These columns used to
# hold "ROUTINE 17", which no classifier could find health content in, so the
# recall measured over them measured the generator rather than the classifier.
COMPLAINTS = ["Chest pain on exertion for 2 days", "Shortness of breath at night",
              "Lower back pain after lifting", "Headache and blurred vision",
              "Fever and productive cough", "Rash on both forearms",
              "Dizziness when standing", "Abdominal pain after meals",
              "Swollen left ankle after fall", "Sore throat and ear pain",
              "Palpitations since {D}", "Burning on urination",
              "Anxiety and poor sleep", "Knee pain, worse on stairs"]
REASONS = ["Follow-up of hypertension", "Diabetes review, A1c due",
           "Annual physical", "Medication refill", "Post-op wound check",
           "Asthma review", "Referral to cardiology for murmur",
           "Prenatal visit, 28 weeks", "Depression follow-up",
           "Physio for rotator cuff tear", "Skin lesion check",
           "Seen by Dr {L} on {D}, review results", "Hearing loss, left ear"]
SUBSTANCES = ["Penicillin", "Amoxicillin", "Sulfa drugs", "Peanuts", "Shellfish",
              "Latex", "Codeine", "Ibuprofen", "Bee venom", "Eggs", "Aspirin",
              "Contrast dye", "Tree nuts", "No known allergies"]
REACTIONS = ["Hives", "Anaphylaxis", "Rash", "Nausea and vomiting",
             "Swelling of lips and tongue", "Wheezing", "Itching", "Diarrhea",
             "Shortness of breath", "Facial flushing"]
NOTE_TEMPLATES = [
    "Pt reports {C}. Exam unremarkable. Plan: recheck in 2 weeks.",
    "BP 142/90 today. Continue lisinopril 10 mg daily. Discussed salt intake.",
    "Daughter {N} present, can be reached on {P} for updates.",
    "Wound healing well, sutures removed. No signs of infection.",
    "Pt seen with spouse {N}. Labs from {D} reviewed, A1c 7.9.",
    "Called pt at {P} re results; left voicemail.",
    "Hx of asthma. Inhaler technique reviewed. Peak flow improved.",
    "Referred to Dr {L} for colonoscopy. Pt agrees with plan.",
    "Mood low since job loss. PHQ-9 score 14. Started sertraline 50 mg.",
    "Pt {N} DOB {B} identified by two identifiers before procedure.",
]
SIGS = ["Take 1 tablet by mouth daily", "Take 1 capsule twice daily with food",
        "Inhale 2 puffs every 4-6 hours as needed", "Apply thin layer to rash twice daily",
        "Take 1 tablet at bedtime", "Inject 10 units subcutaneously each morning"]
DX_TEXT = ["Type 2 diabetes mellitus without complications", "Essential hypertension",
           "Asthma, unspecified", "Low back pain", "Generalized anxiety disorder",
           "Gastro-esophageal reflux disease", "Urinary tract infection",
           "Routine general medical examination"]
PROC_TEXT = ["Office visit, established patient", "Comprehensive metabolic panel",
             "Complete blood count", "Electrocardiogram", "Chest X-ray, 2 views",
             "Office visit, extended"]


def _clinical(template: str, rnd: random.Random) -> str:
    """Fill a clinical template's placeholders. Names, dates and phone numbers
    come out mixed case and punctuated, the way they are typed into a note."""
    first, last = rnd.choice(FIRST).title(), rnd.choice(LAST).title()
    return (template
            .replace("{N}", f"{first} {last}")
            .replace("{L}", last)
            .replace("{C}", (lambda c: c[0].lower() + c[1:])(rnd.choice(COMPLAINTS)))
            .replace("{D}", f"{rnd.randrange(1, 13):02d}/{rnd.randrange(1, 29):02d}/2026")
            .replace("{B}", f"{rnd.randrange(1, 13):02d}/{rnd.randrange(1, 29):02d}/19{rnd.randrange(40, 99)}")
            .replace("{P}", f"({rnd.randrange(201, 989)}) {rnd.randrange(201, 999)}-{rnd.randrange(1000, 9999)}"))


def _width(coltype: str, default: int = 12) -> int:
    if "(" in coltype:
        try:
            return int(coltype.split("(")[1].split(")")[0].split(",")[0])
        except ValueError:
            pass
    return default


def value(table: str, column: str, coltype: str, i: int, rnd: random.Random):
    """One cell. Deterministic per (table, column, row) given the seed."""
    if column.endswith("_id") and column == S.primary_key(table):
        return 100001 + i
    if column.endswith("_id"):
        return 100001 + rnd.randrange(ROWS)
    # A schema may name values of its own; the EMR schema has none.
    hook = getattr(S, "value", None)
    if hook is not None:
        v = hook(table, column, coltype, i, rnd, ROWS)
        if v is not S.UNHANDLED:
            return v
    if column == "member_id":
        return f"M{100001 + i:09d}"
    if column in ("first_name",):
        return rnd.choice(FIRST)
    if column in ("last_name",):
        return rnd.choice(LAST)
    if column == "full_name":
        return f"{rnd.choice(FIRST)} {rnd.choice(LAST)}"
    if column == "dob":
        return f"19{rnd.randrange(40, 99):02d}-{rnd.randrange(1, 13):02d}-{rnd.randrange(1, 29):02d}"
    if column == "gender":
        return rnd.choice("MFU")
    if column == "ssn":
        return f"{rnd.randrange(100, 999)}-{rnd.randrange(10, 99)}-{rnd.randrange(1000, 9999)}"
    if column == "email":
        return f"{rnd.choice(FIRST).lower()}.{rnd.choice(LAST).lower()}{i}@example.org"
    if column == "phone":
        return f"+1-{rnd.randrange(200, 999)}-{rnd.randrange(200, 999)}-{rnd.randrange(1000, 9999)}"
    if column == "card_number":
        return rnd.choice(CARDS)
    if column in ("policy_number", "group_number"):
        return f"{rnd.choice('ABCDEFGH')}{rnd.randrange(10**6, 10**7)}"
    if column.endswith("_npi") or column == "npi":
        return str(rnd.randrange(10**9, 10**10))
    if column == "diagnosis_cd" or column == "icd10_cd":
        return rnd.choice(DX)
    if column in ("chief_complaint", "reason", "substance", "reaction", "note_text",
                  "sig", "description"):
        pool = {"chief_complaint": COMPLAINTS, "reason": REASONS, "substance": SUBSTANCES,
                "reaction": REACTIONS, "note_text": NOTE_TEMPLATES, "sig": SIGS,
                "description": DX_TEXT if table == "diagnosis" else PROC_TEXT}[column]
        return _clinical(rnd.choice(pool), rnd)[:_width(coltype)]
    if column == "cpt_cd":
        return rnd.choice(CPT)
    if column == "loinc_cd":
        return rnd.choice(LOINC)
    if column.endswith("_dt"):
        return f"2026-{rnd.randrange(1, 13):02d}-{rnd.randrange(1, 29):02d}"
    if column.endswith("_ts"):
        return (f"2026-{rnd.randrange(1, 13):02d}-{rnd.randrange(1, 29):02d}"
                f"T{rnd.randrange(0, 24):02d}:{rnd.randrange(0, 60):02d}:00")
    if coltype.startswith("DECIMAL"):
        return round(rnd.uniform(1, 9999), 2)
    if coltype == "INT":
        return rnd.randrange(1, 500)
    # Everything else is a bounded string of the declared width.
    width = _width(coltype)
    word = rnd.choice(["ROUTINE", "FOLLOWUP", "STABLE", "ACUTE", "REVIEW", "NORMAL",
                       "PENDING", "COMPLETE", "REFERRED", "OBSERVED"])
    return (word + f" {i}")[:width]


def rows_for(table: str, seed: int = 4451) -> list[dict]:
    # crc32, not hash(): Python salts str hashes per process, so each run of
    # this file (one per source kind, as platform-demo/ehr does it) drew
    # different rows, and "the same rows land in all ten" held only within one.
    rnd = random.Random(seed + zlib.crc32(table.encode()) % 10000)
    cols = S.TABLES[table]
    return [{c[0]: value(table, c[0], c[1], i, rnd) for c in cols} for i in range(ROWS)]


# ── file writers ──────────────────────────────────────────────────────────

def write_csv(table: str, rows: list[dict], out: pathlib.Path):
    cols = [c[0] for c in S.TABLES[table]]
    with out.open("w", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=cols)
        w.writeheader()
        w.writerows(rows)


def write_jsonl(table: str, rows: list[dict], out: pathlib.Path):
    with out.open("w") as fh:
        for r in rows:
            fh.write(json.dumps(r) + "\n")


def write_parquet(table: str, rows: list[dict], out: pathlib.Path):
    import pyarrow as pa
    import pyarrow.parquet as pq
    cols = [c[0] for c in S.TABLES[table]]
    arrays = {c: pa.array([str(r[c]) for r in rows]) for c in cols}
    pq.write_table(pa.table(arrays), out)


def write_avro(table: str, rows: list[dict], out: pathlib.Path):
    import fastavro
    cols = [c[0] for c in S.TABLES[table]]
    schema = {"type": "record", "name": table,
              "fields": [{"name": c, "type": "string"} for c in cols]}
    with out.open("wb") as fh:
        fastavro.writer(fh, fastavro.parse_schema(schema),
                        [{c: str(r[c]) for c in cols} for r in rows])


def copybook_text(table: str) -> str:
    """A COBOL copybook for the table, one PIC per column."""
    lines = [f"       01  {table.upper().replace('_', '-')}-RECORD."]
    for name, _, pic, _ in S.TABLES[table]:
        field = name.upper().replace("_", "-")
        lines.append(f"           05  {field:<22} PIC {pic}.")
    return "\n".join(lines) + "\n"


def field_width(pic: str) -> int:
    """Bytes a DISPLAY field of this PIC occupies."""
    if pic.startswith("X("):
        return int(pic[2:pic.index(")")])
    total = 0
    body = pic
    if "V" in body:
        left, right = body.split("V", 1)
    else:
        left, right = body, ""
    for part in (left, right):
        i = 0
        while i < len(part):
            if part[i] == "9":
                if i + 1 < len(part) and part[i + 1] == "(":
                    close = part.index(")", i)
                    total += int(part[i + 2:close])
                    i = close + 1
                else:
                    total += 1
                    i += 1
            else:
                i += 1
    return total


def fixed_record(table: str, row: dict, pad: str = " ") -> str:
    out = []
    for name, _, pic, _ in S.TABLES[table]:
        width = field_width(pic)
        raw = str(row[name])
        if pic.startswith("X("):
            out.append(raw[:width].ljust(width, pad))
        else:
            digits = "".join(ch for ch in raw if ch.isdigit())
            out.append(digits[-width:].rjust(width, "0"))
    return "".join(out)


def write_fixed(table: str, rows: list[dict], out: pathlib.Path, ebcdic: bool):
    body = "".join(fixed_record(table, r) for r in rows)
    if ebcdic:
        out.write_bytes(body.encode("cp037"))
    else:
        out.write_bytes(body.encode("ascii", errors="replace"))


# ── relational loaders ────────────────────────────────────────────────────

def sql_create(table: str, prefix: str, engine: str) -> str:
    cols = []
    for name, coltype, _, _ in S.TABLES[table]:
        t = coltype
        if engine == "sqlite":
            t = "INTEGER" if coltype == "INT" else "TEXT"
        cols.append(f"{name} {t}")
    pk = S.primary_key(table)
    return (f"CREATE TABLE IF NOT EXISTS {prefix}_{table} "
            f"({', '.join(cols)}, PRIMARY KEY ({pk}))")


def load_sqlite(path: pathlib.Path, prefix: str):
    import sqlite3
    con = sqlite3.connect(path)
    for table in S.TABLES:
        # nosemgrep: python.lang.security.audit.formatted-sql-query.formatted-sql-query, python.sqlalchemy.security.sqlalchemy-execute-raw-query.sqlalchemy-execute-raw-query -- prefix_table from the schema module's PREFIX/TABLES constants, not data
        con.execute(f"DROP TABLE IF EXISTS {prefix}_{table}")
        con.execute(sql_create(table, prefix, "sqlite"))
        cols = [c[0] for c in S.TABLES[table]]
        marks = ",".join("?" * len(cols))
        con.executemany(
            f"INSERT INTO {prefix}_{table} VALUES({marks})",  # nosec B608 -- table name from the schema's PREFIX/TABLES constants; values are bound as ? parameters
            [tuple(r[c] for c in cols) for r in rows_for(table)])
    con.commit()
    con.close()


def load_via_dsn(dsn: str, prefix: str, engine: str):
    """Create and populate every table over a DSN."""
    if engine == "postgres":
        import psycopg
        conn = psycopg.connect(dsn)
    else:
        import pymysql
        # dsn: mysql://user:pass@host:port/db
        rest = dsn.split("://", 1)[1]
        creds, hostpart = rest.split("@", 1)
        user, password = creds.split(":", 1)
        hostport, db = hostpart.split("/", 1)
        host, port = hostport.split(":")
        # The database is made if this engine has not got it yet: the bank
        # set keeps its tables in a database of its own beside the EHR set's.
        boot = pymysql.connect(host=host, port=int(port), user=user, password=password)
        with boot.cursor() as c:
            # nosemgrep: python.lang.security.audit.formatted-sql-query.formatted-sql-query, python.sqlalchemy.security.sqlalchemy-execute-raw-query.sqlalchemy-execute-raw-query -- db is the database segment of a literal local DSN from load_dbs.py TARGETS or ehr.py
            c.execute(f"CREATE DATABASE IF NOT EXISTS `{db}`")
        boot.close()
        conn = pymysql.connect(host=host, port=int(port), user=user,
                               password=password, database=db, autocommit=False)
    cur = conn.cursor()
    for table in S.TABLES:
        # nosemgrep: python.lang.security.audit.formatted-sql-query.formatted-sql-query, python.sqlalchemy.security.sqlalchemy-execute-raw-query.sqlalchemy-execute-raw-query -- prefix_table from the schema module's PREFIX/TABLES constants, not data
        cur.execute(f"DROP TABLE IF EXISTS {prefix}_{table}")
        cur.execute(sql_create(table, prefix, engine))
        cols = [c[0] for c in S.TABLES[table]]
        mark = "%s"
        marks = ",".join([mark] * len(cols))
        cur.executemany(
            f"INSERT INTO {prefix}_{table} VALUES({marks})",  # nosec B608 -- table name from the schema's PREFIX/TABLES constants; values are bound as %s parameters
            [tuple(r[c] for c in cols) for r in rows_for(table)])
    conn.commit()
    conn.close()


def main():
    DATA.mkdir(parents=True, exist_ok=True)
    made = {}

    for ftype in S.FILE_TYPES:
        d = DATA / ftype
        d.mkdir(parents=True, exist_ok=True)
        for table in S.TABLES:
            rows = rows_for(table)
            prefix = S.PREFIX[ftype]
            stem = f"{prefix}_{table}"
            if ftype == "csv":
                write_csv(table, rows, d / f"{stem}.csv")
            elif ftype == "jsonl":
                write_jsonl(table, rows, d / f"{stem}.jsonl")
            elif ftype == "parquet":
                write_parquet(table, rows, d / f"{stem}.parquet")
            elif ftype == "avro":
                write_avro(table, rows, d / f"{stem}.avro")
            elif ftype in ("ebcdic", "fixed"):
                (d / f"{stem}.cpy").write_text(copybook_text(table))
                write_fixed(table, rows, d / f"{stem}.dat", ebcdic=(ftype == "ebcdic"))
        made[ftype] = len(S.TABLES)
        print(f"  {ftype:<9} {len(S.TABLES)} tables x {ROWS} rows")

    print(json.dumps(made))


if __name__ == "__main__":
    main()
