"""The retail-bank debit schema, in one place: the bank's counterpart to emr_schema.

Sixteen tables of a debit-card bank: customers and their accounts, the cards
on those accounts and every card transaction, ATM withdrawals, direct debits
and their mandates, disputes, fees, statements and fraud alerts. Card numbers
are cardholder data and go to Artio Custody for a token; account numbers,
identity numbers and contact details are personal data and are enciphered with
format-preserving encryption; names are classified and carried in the clear.

Same shape as emr_schema, so make_sources and the loaders take it unchanged
(SCALE_SCHEMA=bank_schema): every table has a single integer primary key, and
a table whose rows change carries updated_ts, which an incremental load reads.
A table without it (fees, statements, the reference lists) is a daily snapshot.
"""

from __future__ import annotations

import random

NAME = "bank"

# (name, sql_type, cobol_pic, classification or None); classification is
# (class, mode), and mode "none" means classified and carried in the clear.
TABLES: dict[str, list[tuple]] = {
    "customer": [
        ("customer_id", "INT", "9(10)", None),
        ("cif_number", "VARCHAR(12)", "X(12)", ("pii", "fpe")),
        ("first_name", "VARCHAR(30)", "X(30)", ("pii", "none")),
        ("last_name", "VARCHAR(30)", "X(30)", ("pii", "none")),
        ("dob", "VARCHAR(10)", "X(10)", ("pii", "fpe")),
        # No format-preserving encryption for an SSN: one shared key would
        # expose every customer's, and nobody's could be erased alone. It is
        # sealed under the customer's own Artio Keyring key instead.
        ("ssn", "VARCHAR(11)", "X(11)", ("pii", "encrypt")),
        ("email", "VARCHAR(60)", "X(60)", ("pii", "fpe")),
        ("phone", "VARCHAR(20)", "X(20)", ("pii", "fpe")),
        ("address_line", "VARCHAR(60)", "X(60)", ("pii", "none")),
        ("postal_code", "VARCHAR(10)", "X(10)", None),
        ("kyc_status", "VARCHAR(12)", "X(12)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "account": [
        ("account_id", "INT", "9(10)", None),
        ("customer_id", "INT", "9(10)", None),
        ("account_number", "VARCHAR(12)", "X(12)", ("pii", "fpe")),
        ("product_code", "VARCHAR(12)", "X(12)", None),
        ("branch_code", "VARCHAR(6)", "X(06)", None),
        ("opened_dt", "VARCHAR(10)", "X(10)", None),
        ("account_status", "VARCHAR(10)", "X(10)", None),
        ("currency", "VARCHAR(3)", "X(03)", None),
        ("current_balance", "DECIMAL(14,2)", "9(12)V99", None),
        ("available_balance", "DECIMAL(14,2)", "9(12)V99", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "debit_card": [
        ("card_id", "INT", "9(10)", None),
        ("account_id", "INT", "9(10)", None),
        ("customer_id", "INT", "9(10)", None),
        ("card_number", "VARCHAR(19)", "X(19)", ("pci", "vault-token")),
        ("card_status", "VARCHAR(10)", "X(10)", None),
        ("issued_dt", "VARCHAR(10)", "X(10)", None),
        ("expiry_dt", "VARCHAR(10)", "X(10)", None),
        ("daily_limit", "DECIMAL(10,2)", "9(08)V99", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "card_txn": [
        ("txn_id", "INT", "9(10)", None),
        ("card_id", "INT", "9(10)", None),
        ("account_id", "INT", "9(10)", None),
        ("merchant_id", "INT", "9(10)", None),
        ("card_number", "VARCHAR(19)", "X(19)", ("pci", "vault-token")),
        ("txn_ts", "VARCHAR(19)", "X(19)", None),
        ("amount", "DECIMAL(12,2)", "9(10)V99", None),
        ("currency", "VARCHAR(3)", "X(03)", None),
        ("mcc", "VARCHAR(4)", "X(04)", None),
        ("channel", "VARCHAR(12)", "X(12)", None),
        ("auth_code", "VARCHAR(6)", "X(06)", None),
        ("response_code", "VARCHAR(2)", "X(02)", None),
        ("posting_status", "VARCHAR(10)", "X(10)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "merchant": [
        ("merchant_id", "INT", "9(10)", None),
        ("merchant_name", "VARCHAR(40)", "X(40)", None),
        ("mcc", "VARCHAR(4)", "X(04)", None),
        ("city", "VARCHAR(30)", "X(30)", None),
        ("country", "VARCHAR(2)", "X(02)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "atm": [
        ("atm_id", "INT", "9(10)", None),
        ("location_name", "VARCHAR(40)", "X(40)", None),
        ("city", "VARCHAR(30)", "X(30)", None),
        ("postal_code", "VARCHAR(10)", "X(10)", None),
        ("branch_code", "VARCHAR(6)", "X(06)", None),
    ],
    "atm_withdrawal": [
        ("withdrawal_id", "INT", "9(10)", None),
        ("card_id", "INT", "9(10)", None),
        ("account_id", "INT", "9(10)", None),
        ("atm_id", "INT", "9(10)", None),
        ("amount", "DECIMAL(10,2)", "9(08)V99", None),
        ("withdrawal_ts", "VARCHAR(19)", "X(19)", None),
        ("withdrawal_status", "VARCHAR(10)", "X(10)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "branch": [
        ("branch_id", "INT", "9(10)", None),
        ("branch_code", "VARCHAR(6)", "X(06)", None),
        ("branch_name", "VARCHAR(40)", "X(40)", None),
        ("city", "VARCHAR(30)", "X(30)", None),
        ("manager_name", "VARCHAR(60)", "X(60)", ("pii", "none")),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "direct_debit": [
        ("debit_id", "INT", "9(10)", None),
        ("account_id", "INT", "9(10)", None),
        ("mandate_id", "INT", "9(10)", None),
        ("originator_name", "VARCHAR(40)", "X(40)", None),
        ("amount", "DECIMAL(12,2)", "9(10)V99", None),
        ("effective_dt", "VARCHAR(10)", "X(10)", None),
        ("sec_code", "VARCHAR(3)", "X(03)", None),
        ("debit_status", "VARCHAR(10)", "X(10)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "mandate": [
        ("mandate_id", "INT", "9(10)", None),
        ("account_id", "INT", "9(10)", None),
        ("creditor_name", "VARCHAR(40)", "X(40)", None),
        ("mandate_ref", "VARCHAR(20)", "X(20)", None),
        ("signed_dt", "VARCHAR(10)", "X(10)", None),
        ("mandate_status", "VARCHAR(10)", "X(10)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "payee": [
        ("payee_id", "INT", "9(10)", None),
        ("customer_id", "INT", "9(10)", None),
        ("payee_name", "VARCHAR(60)", "X(60)", ("pii", "none")),
        ("payee_account", "VARCHAR(12)", "X(12)", ("pii", "fpe")),
        ("routing_number", "VARCHAR(9)", "X(09)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "dispute": [
        ("dispute_id", "INT", "9(10)", None),
        ("txn_id", "INT", "9(10)", None),
        ("customer_id", "INT", "9(10)", None),
        ("reason", "VARCHAR(60)", "X(60)", ("pii", "none")),
        ("amount", "DECIMAL(12,2)", "9(10)V99", None),
        ("opened_dt", "VARCHAR(10)", "X(10)", None),
        ("dispute_status", "VARCHAR(14)", "X(14)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "fraud_alert": [
        ("alert_id", "INT", "9(10)", None),
        ("txn_id", "INT", "9(10)", None),
        ("card_id", "INT", "9(10)", None),
        ("score", "INT", "9(05)", None),
        ("rule_code", "VARCHAR(12)", "X(12)", None),
        ("alert_ts", "VARCHAR(19)", "X(19)", None),
        ("disposition", "VARCHAR(12)", "X(12)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "fee": [
        ("fee_id", "INT", "9(10)", None),
        ("account_id", "INT", "9(10)", None),
        ("fee_type", "VARCHAR(16)", "X(16)", None),
        ("amount", "DECIMAL(8,2)", "9(06)V99", None),
        ("posted_dt", "VARCHAR(10)", "X(10)", None),
        ("waived", "VARCHAR(1)", "X(01)", None),
    ],
    "statement": [
        ("statement_id", "INT", "9(10)", None),
        ("account_id", "INT", "9(10)", None),
        ("period_end_dt", "VARCHAR(10)", "X(10)", None),
        ("opening_balance", "DECIMAL(14,2)", "9(12)V99", None),
        ("closing_balance", "DECIMAL(14,2)", "9(12)V99", None),
        ("txn_count", "INT", "9(05)", None),
    ],
    "product": [
        ("product_id", "INT", "9(10)", None),
        ("product_code", "VARCHAR(12)", "X(12)", None),
        ("product_name", "VARCHAR(40)", "X(40)", None),
        ("monthly_fee", "DECIMAL(8,2)", "9(06)V99", None),
        ("overdraft_limit", "DECIMAL(10,2)", "9(08)V99", None),
    ],
}

FILE_TYPES: list[str] = []   # the bank set is onboarded from databases only
DB_TYPES = ["postgres", "mysql", "mariadb", "sqlite", "sqlserver", "oracle", "db2", "sybase", "hana", "mongodb"]

# Distinct from emr_schema's, so the bank's tables sit beside the EHR set's in
# the same engines without either load dropping the other's.
PREFIX = {
    "postgres": "bpg", "mysql": "bmy", "mariadb": "bmd", "sqlite": "bsl",
    "sqlserver": "bms", "oracle": "bor", "db2": "bdb", "sybase": "bsy", "hana": "bhn",
    "mongodb": "bmg",
}


def primary_key(table: str) -> str:
    return TABLES[table][0][0]


def classified(table: str) -> list[tuple[str, str, str]]:
    """(column, class, mode) for every classified column in the table."""
    return [(name, cls, mode) for name, _, _, c in TABLES[table]
            if c for cls, mode in [c]]


def pipeline_name(source_type: str, table: str) -> str:
    return f"{PREFIX[source_type]}-{table.replace('_', '-')}"


def target_table(source_type: str, table: str) -> str:
    return f"bank.{PREFIX[source_type]}_{table}"


# ── values ────────────────────────────────────────────────────────────────
# make_sources asks value() first for every column that is not a key; what it
# returns UNHANDLED for falls through to the generator's own rules (names,
# dates, timestamps, decimals), which the EHR set uses unchanged.

UNHANDLED = object()

STREETS = ["MAIN", "OAK", "PINE", "MAPLE", "CEDAR", "ELM", "LAKE", "HILL"]
CITIES = ["SPRINGFIELD", "RIVERTON", "FAIRVIEW", "MADISON", "GEORGETOWN", "SALEM", "FRANKLIN"]
MERCHANTS = ["CORNER GROCERY", "FUEL STOP", "CITY TRANSIT", "BOOK NOOK", "CAFE ROMA",
             "HOME SUPPLY", "PHARMA PLUS", "STREAM TV", "AIRLINE CO", "HOTEL ONE"]
MCC = ["5411", "5541", "4111", "5942", "5812", "5200", "5912", "4899", "4511", "7011"]
ORIGINATORS = ["CITY WATER", "POWER CO", "MOBILE TEL", "GYM CLUB", "INSURE ALL", "MORTGAGE CO"]
PRODUCTS = ["CHK-BASIC", "CHK-PLUS", "CHK-STUDENT", "SAV-STD", "SAV-HIGH"]


FIRST = ["ANA", "BEN", "CARA", "DEV", "EMMA", "FARID", "GIA", "HANK", "IRIS", "JUN"]
LAST = ["SMITH", "NG", "PATEL", "GARCIA", "OKAFOR", "KIM", "ROSSI", "DUBE", "WONG"]


def value(table: str, column: str, coltype: str, i: int, rnd: random.Random, rows: int):
    if column in ("manager_name", "payee_name"):
        return f"{rnd.choice(FIRST)} {rnd.choice(LAST)}"
    if column == "cif_number":
        return f"C{100001 + i:011d}"
    if column in ("account_number", "payee_account"):
        return str(rnd.randrange(10**11, 10**12))
    if column == "routing_number":
        return str(rnd.randrange(10**8, 10**9))
    if column == "address_line":
        return f"{rnd.randrange(1, 9999)} {rnd.choice(STREETS)} ST"
    if column == "postal_code":
        return f"{rnd.randrange(10000, 99999)}"
    if column == "city":
        return rnd.choice(CITIES)
    if column == "country":
        return "US"
    if column == "currency":
        return "USD"
    if column == "branch_code":
        return f"BR{rnd.randrange(1, 60):03d}"
    if column == "product_code":
        return PRODUCTS[i % len(PRODUCTS)] if table == "product" else rnd.choice(PRODUCTS)
    if column == "product_name":
        return PRODUCTS[i % len(PRODUCTS)].replace("-", " ") + f" {i}"
    if column == "merchant_name":
        return f"{rnd.choice(MERCHANTS)} {i}"
    if column == "originator_name" or column == "creditor_name":
        return rnd.choice(ORIGINATORS)
    if column == "mcc":
        return rnd.choice(MCC)
    if column == "channel":
        return rnd.choice(["POS", "ECOM", "CONTACTLESS", "ATM"])
    if column == "auth_code":
        return "".join(rnd.choice("ABCDEFGHJKLMNPQRSTUVWXYZ0123456789") for _ in range(6))
    if column == "response_code":
        return rnd.choice(["00", "00", "00", "05", "51", "54"])
    if column == "sec_code":
        return rnd.choice(["PPD", "WEB", "TEL", "CCD"])
    if column == "mandate_ref":
        return f"MND{rnd.randrange(10**9, 10**10)}"
    if column == "kyc_status":
        return rnd.choice(["VERIFIED", "VERIFIED", "PENDING", "REVIEW"])
    if column in ("account_status", "card_status", "mandate_status"):
        return rnd.choice(["ACTIVE", "ACTIVE", "ACTIVE", "BLOCKED", "CLOSED"])
    if column in ("posting_status", "withdrawal_status", "debit_status"):
        return rnd.choice(["POSTED", "POSTED", "PENDING", "REVERSED"])
    if column == "dispute_status":
        return rnd.choice(["OPEN", "INVESTIGATING", "RESOLVED", "REJECTED"])
    if column == "disposition":
        return rnd.choice(["CONFIRMED", "FALSE_POS", "PENDING"])
    if column == "rule_code":
        return rnd.choice(["VELOCITY", "GEO_JUMP", "HIGH_AMT", "NEW_MCC"])
    if column == "reason":
        return rnd.choice(["NOT RECOGNISED", "DUPLICATE CHARGE", "GOODS NOT RECEIVED",
                           "WRONG AMOUNT", "CANCELLED SUBSCRIPTION"])
    if column == "fee_type":
        return rnd.choice(["OVERDRAFT", "ATM_OUT_NETWORK", "MONTHLY", "FX"])
    if column == "waived":
        return rnd.choice("NNNY")
    if column == "location_name":
        return f"{rnd.choice(CITIES)} {rnd.choice(['MALL', 'STATION', 'BRANCH', 'MARKET'])} {i}"
    if column == "branch_name":
        return f"{rnd.choice(CITIES)} BRANCH {i}"
    if column == "score":
        return rnd.randrange(1, 1000)
    if column == "txn_count":
        return rnd.randrange(0, 400)
    if column == "expiry_dt":
        return f"20{rnd.randrange(27, 32)}-{rnd.randrange(1, 13):02d}-28"
    return UNHANDLED
