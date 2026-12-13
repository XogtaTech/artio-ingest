"""Held-out evaluation set 1: mainframe copybook naming.

HELD OUT. This file was written, labelled and committed before the classifier's
column-name dictionary was written, and the dictionary is not tuned on it
afterwards (CLASSIFIER-RECALL-2026-12.md records the protocol). Changing a
dictionary term because of a miss here turns this set into a training set and
its number into a flattering one.

Two kinds of table:

  fixture   field names copied verbatim from the repo's own copybooks
            (artio-decode testdata and examples, the 50m/100m harnesses, the
            testbed and platform-demo generators, blogstack's genhard), named
            in FIXTURE below
  authored  field names written here in the same convention: hyphenated,
            upper case, abbreviated the way COBOL shops abbreviate (CUST-FNAME,
            BRTH-DT, ACCT-NO, SOC-SEC-NO). The repo's fixtures are thin on
            personal data, so on their own they would test very little

Labelling policy (the same for every held-out set). Personal data is what
identifies or describes a natural person: names, contact details, government
identifiers, externally issued customer, account, policy and member numbers,
birth dates, street addresses, health information about a patient, pay, age,
and cardholder data (PAN, expiry, the name on the card). Not personal: a
table's own surrogate key, organisation and merchant data, the date of an
event, transaction amounts, a postal code on its own (as bank_schema labels
it), and a provider's NPI (as emr_schema labels it: a published registry
identifier of a professional acting as one).

Values are decoded and trimmed, as artio-decode hands them to the classifier,
and upper case, as mainframe data usually is.
"""

from __future__ import annotations

import random
import zlib

import synth as Y

NAME = "mainframe"
PII_NONE = ("pii", "none")
PII_FPE = ("pii", "fpe")
PCI = ("pci", "vault-token")

# (field, label) — label is (class, mode) or None
TABLES: dict[str, list[tuple[str, tuple | None]]] = {
    # artio-decode/examples/customer.cpy
    "customer_example": [
        ("CUST-ID", None), ("CUST-NAME", PII_NONE), ("BALANCE", None),
        ("TXN-COUNT", None), ("STATUS-FLAG", None),
    ],
    # docs/measurements/50m-ebcdic/harness/cust.cpy (first fields of each kind)
    "customer_harness": [
        ("CUST-ID", None), ("CARD-NUMBER", PCI), ("SSN", PII_FPE), ("PHONE", PII_FPE),
        ("TXT-01", None), ("TXT-02", None), ("NUM-01", None), ("AMT-01", None),
    ],
    # deploy/testbed/make_sources.py LAYOUT
    "customer_testbed": [
        ("CUSTOMER-ID", None), ("FIRST-NAME", PII_NONE), ("LAST-NAME", PII_NONE),
        ("CARD-NUMBER", PCI), ("SIN", PII_FPE), ("PHONE", PII_FPE), ("EMAIL", PII_FPE),
        ("BRANCH-CODE", None), ("NOTES", PII_NONE), ("UPDATED-TS", None),
    ],
    # deploy/platform-demo/gen-txn/main.go layout (a subset)
    "card_txn": [
        ("TXN-ID", None), ("TXN-DATE", None), ("CUSTOMER-ID", None),
        ("CARD-NUMBER", PCI), ("CARD-EXPIRY", PCI), ("ACCOUNT-ID", None),
        ("TXN-AMOUNT", None), ("MERCHANT-NAME", None), ("MERCHANT-CITY", None),
        ("MERCHANT-POSTAL", None), ("TERMINAL-ID", None), ("AUTH-CODE", None),
        ("REASON-CD", None), ("CHANNEL", None),
    ],
    # artio-decode/testdata/ms.cpy, its two REDEFINES shapes as two tables
    "ms_company": [("MS-TYPE", None), ("MS-CNAME", None), ("MS-CID", None)],
    "ms_person": [("MS-TYPE", None), ("MS-PNAME", PII_NONE), ("MS-PAGE", PII_NONE)],
    # artio-decode/testdata/occurs_group.cpy
    "occurs_group": [("OG-ID", None), ("OG-STREET", PII_NONE), ("OG-ZIP", None),
                     ("OG-CODES", None)],
    # deploy/blogstack/genhard/main.go
    "txn_record": [
        ("CUST-ID", None), ("CARD-NUMBER", PCI), ("SSN", PII_FPE), ("PHONE", PII_FPE),
        ("CUST-NAME", PII_NONE), ("BRANCH-CD", None), ("TXN-COUNT", None),
        ("TXN-DATE", None), ("TXN-AMOUNT", None), ("TXN-CODE", None),
    ],

    # ── authored in the same convention ────────────────────────────────────
    "custmast": [
        ("CUST-ID", None), ("CIF-NO", PII_FPE), ("CUST-FNAME", PII_NONE),
        ("CUST-LNAME", PII_NONE), ("CUST-MI", PII_NONE), ("BRTH-DT", PII_FPE),
        ("SOC-SEC-NO", PII_FPE), ("HOME-PHN", PII_FPE), ("CELL-PHN", PII_FPE),
        ("EMAIL-ADDR", PII_FPE), ("ADDR-LN1", PII_NONE), ("ADDR-LN2", PII_NONE),
        ("CITY-NM", PII_NONE), ("ST-CD", None), ("ZIP-CD", None), ("OPEN-DT", None),
        ("CR-LMT", None), ("RISK-CD", None), ("LAST-MAINT-TS", None),
    ],
    "acctmast": [
        ("ACCT-KEY", None), ("ACCT-NO", PII_FPE), ("ACCT-TYP", None), ("BR-NO", None),
        ("ACCT-OPEN-DT", None), ("CUR-BAL", None), ("AVL-BAL", None),
        ("OD-LMT", None), ("STMT-CYC", None),
    ],
    "crdmast": [
        ("CRD-KEY", None), ("CRD-NO", PCI), ("CRD-EXP-DT", PCI), ("CRD-HLDR-NM", PCI),
        ("EMBOSS-NM", PCI), ("CRD-STAT", None), ("CRD-TYP", None), ("ISS-DT", None),
    ],
    "polmast": [
        ("POL-KEY", None), ("POL-NO", PII_FPE), ("INSD-NM", PII_NONE),
        ("INSD-DOB", PII_FPE), ("BENEF-NM", PII_NONE), ("PREM-AMT", None),
        ("EFF-DT", None), ("EXP-DT", None), ("AGT-CD", None), ("CLM-CNT", None),
    ],
    "empmast": [
        ("EMP-KEY", None), ("EMP-NM", PII_NONE), ("SIN-NO", PII_FPE),
        ("HIRE-DT", None), ("BANK-TRANSIT", None), ("BANK-ACCT-NO", PII_FPE),
        ("SAL-AMT", PII_NONE), ("DEPT-CD", None), ("JOB-CD", None),
    ],
    "ptntmast": [
        ("PTNT-KEY", None), ("MRN-NO", PII_FPE), ("PTNT-NM", PII_NONE),
        ("PTNT-DOB", PII_FPE), ("ADMIT-DT", None), ("DX-CD", PII_NONE),
        ("ATTND-PHYS-NPI", None), ("RM-NO", None), ("DISCH-DISP", None),
    ],
}

FIXTURE = {
    "customer_example": "artio-decode/examples/customer.cpy",
    "customer_harness": "docs/measurements/50m-ebcdic/harness/cust.cpy",
    "customer_testbed": "deploy/testbed/make_sources.py",
    "card_txn": "deploy/platform-demo/gen-txn/main.go",
    "ms_company": "artio-decode/testdata/ms.cpy",
    "ms_person": "artio-decode/testdata/ms.cpy",
    "occurs_group": "artio-decode/testdata/occurs_group.cpy",
    "txn_record": "deploy/blogstack/genhard/main.go",
}

MERCHANTS = ["MAPLE GROCERS", "NORTHERN FUEL", "LAKEVIEW PHARMACY", "SUMMIT HARDWARE",
             "HARBOUR CAFE", "PRAIRIE AIRLINES", "COASTAL HOTELS", "RIVER BOOKS"]
COMPANIES = ["ACME", "GLOBEX", "INITEC", "UMBRCO", "HOOLI", "VEHCO"]
WORDS = ["ALPHA", "BRAVO", "DELTA", "OMEGA", "SIGMA", "KAPPA", "THETA", "ZETA"]
NOTES = [
    "CUST CALLED RE STATEMENT", "ADDR CHANGE REQUESTED", "CARD REISSUED",
    "SPOKE WITH {N} RE LIMIT", "CALL BACK ON {P}", "FEE WAIVED PER MGR",
    "TRAVEL NOTICE FILED", "{N} REPORTED CARD LOST",
]
DX = ["E119", "I10", "J45909", "M545", "F411", "K219", "N390", "Z0000"]


def value(table: str, col: str, i: int, rnd: random.Random) -> str:
    if col.endswith(("-ID", "-KEY")):
        return str(100001 + i)
    if col == "SAL-AMT":
        return f"{rnd.randrange(30000, 180000)}.00"
    U = True
    if col in ("CUST-NAME", "MS-PNAME", "EMP-NM", "PTNT-NM", "INSD-NM", "BENEF-NM",
               "CRD-HLDR-NM", "EMBOSS-NM"):
        return Y.full_name(rnd, U) if col != "MS-PNAME" else Y.first(rnd, U)[:4]
    if col in ("FIRST-NAME", "CUST-FNAME"):
        return Y.first(rnd, U)
    if col in ("LAST-NAME", "CUST-LNAME"):
        return Y.last(rnd, U)
    if col == "CUST-MI":
        return rnd.choice("ABCDEFGHJKLMNPRSTW")
    if col in ("CARD-NUMBER", "CRD-NO"):
        return Y.card(rnd)
    if col in ("CARD-EXPIRY",):
        return f"{rnd.randrange(1, 13):02d}{rnd.randrange(27, 32)}"
    if col == "CRD-EXP-DT":
        return f"20{rnd.randrange(27, 32)}{rnd.randrange(1, 13):02d}"
    if col in ("SSN", "SOC-SEC-NO"):
        return Y.ssn(rnd, dashed=False)
    if col in ("SIN", "SIN-NO"):
        return Y.sin(rnd)
    if col in ("PHONE", "HOME-PHN", "CELL-PHN"):
        return Y.digits_phone(rnd)
    if col in ("EMAIL", "EMAIL-ADDR"):
        return Y.email(rnd, i).upper()
    if col in ("BRTH-DT", "INSD-DOB", "PTNT-DOB"):
        return Y.date(rnd, 1935, 2005, "yyyymmdd")
    if col.endswith(("-DT", "-DATE")) or col == "ISS-DT":
        return Y.date(rnd, 2015, 2027, "yyyymmdd")
    if col.endswith("-TS"):
        return Y.timestamp(rnd)
    if col in ("OG-STREET", "ADDR-LN1"):
        return Y.street(rnd, U)
    if col == "ADDR-LN2":
        return rnd.choice(["APT ", "UNIT ", "STE "]) + str(rnd.randrange(1, 999))
    if col in ("CITY-NM",):
        return Y.city(rnd, U)
    if col in ("ST-CD",):
        return rnd.choice(["NY", "CA", "TX", "ON", "BC", "IL"])
    if col in ("OG-ZIP", "ZIP-CD", "MERCHANT-POSTAL"):
        return f"{rnd.randrange(10000, 99999)}"
    if col == "CIF-NO":
        return f"C{100001 + i:011d}"
    if col in ("ACCT-NO", "BANK-ACCT-NO"):
        return str(rnd.randrange(10**9, 10**12))
    if col == "BANK-TRANSIT":
        return f"{rnd.randrange(10000, 99999)}{rnd.randrange(1, 999):03d}"
    if col == "POL-NO":
        return f"{rnd.choice('ABCHLP')}{rnd.randrange(10**7, 10**8)}"
    if col == "MRN-NO":
        return f"{rnd.randrange(10**7, 10**8)}"
    if col == "DX-CD":
        return rnd.choice(DX)
    if col == "ATTND-PHYS-NPI":
        return str(rnd.randrange(10**9, 10**10))
    if col == "MS-PAGE":
        return str(rnd.randrange(18, 95))
    if col == "MS-CNAME":
        return rnd.choice(COMPANIES)
    if col == "MS-TYPE":
        return rnd.choice("CP")
    if col == "MS-CID":
        return str(rnd.randrange(1000, 9999))
    if col == "MERCHANT-NAME":
        return rnd.choice(MERCHANTS)
    if col == "MERCHANT-CITY":
        return rnd.choice(["TORONTO,ON", "MONTREAL,QC", "VANCOUVER,BC", "CALGARY,AB"])
    if col == "NOTES":
        n = rnd.choice(NOTES)
        return n.replace("{N}", Y.full_name(rnd, U)).replace("{P}", Y.us_phone(rnd, 1))
    if col.startswith("TXT-"):
        return " ".join(rnd.choice(WORDS) for _ in range(2))
    if col.startswith(("NUM-", "AMT-")) or col.endswith(("-AMT", "-BAL", "-LMT", "BALANCE",
                                                         "AMOUNT", "-CNT", "COUNT")):
        return f"{rnd.uniform(0, 99999):.2f}" if "AMT" in col or "BAL" in col else str(rnd.randrange(0, 999))
    if col == "STATUS-FLAG":
        return rnd.choice("AIC")
    return rnd.choice(["A1", "B2", "C3", "D4", "X9", "PND", "ACT", "CLS", "POS", "ECM"])


def rows(table: str, n: int, seed: int = 7301) -> list[dict]:
    rnd = random.Random(seed + zlib.crc32(table.encode()) % 10000)
    return [{c: value(table, c, i, rnd) for c, _ in TABLES[table]} for i in range(n)]


def declared(table: str) -> dict[str, tuple]:
    return {c.upper(): lab for c, lab in TABLES[table] if lab}
