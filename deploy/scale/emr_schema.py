"""The EMR schema the scale run ingests, in one place.

Eighteen tables modelled on an ambulatory EMR — the same shape as the
patient/claim liverun that preceded this, widened until it covers the column
types that actually break ingestion: dates, decimals, free text, nullable
foreign keys, and the personal data that has to be classified.

Every table has a single integer primary key, because the local Iceberg path
loads with `upsert` and a merge needs a key. (`append` wants object storage,
which this run does not have.)

The classification is part of the schema rather than discovered per run: the
point of the scale test is to exercise the classification path deterministically
across 180 pipelines, not to re-litigate what a name column is.
"""

from __future__ import annotations

# (name, sql_type, cobol_pic, classification or None)
#
# classification is (class, mode) — mode "none" means classified and carried in
# the clear, which is the ordinary state of a person's name.
TABLES: dict[str, list[tuple]] = {
    "patient": [
        ("patient_id", "INT", "9(10)", None),
        ("member_id", "VARCHAR(20)", "X(20)", ("pii", "fpe")),
        ("first_name", "VARCHAR(30)", "X(30)", ("pii", "none")),
        ("last_name", "VARCHAR(30)", "X(30)", ("pii", "none")),
        ("dob", "VARCHAR(10)", "X(10)", ("pii", "fpe")),
        ("gender", "VARCHAR(1)", "X(01)", None),
        # Sealed under the patient's own Artio Keyring key, not format-preserving
        # encryption: one shared key would expose every patient's SSN, and
        # nobody's could be erased alone.
        ("ssn", "VARCHAR(11)", "X(11)", ("pii", "encrypt")),
        ("email", "VARCHAR(60)", "X(60)", ("pii", "fpe")),
        ("phone", "VARCHAR(20)", "X(20)", ("pii", "fpe")),
        ("plan_code", "VARCHAR(10)", "X(10)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "encounter": [
        ("encounter_id", "INT", "9(10)", None),
        ("patient_id", "INT", "9(10)", None),
        ("provider_npi", "VARCHAR(10)", "X(10)", None),
        ("encounter_dt", "VARCHAR(10)", "X(10)", None),
        ("encounter_type", "VARCHAR(20)", "X(20)", None),
        ("chief_complaint", "VARCHAR(80)", "X(80)", ("pii", "none")),
        ("disposition", "VARCHAR(20)", "X(20)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "claim": [
        ("claim_id", "INT", "9(10)", None),
        ("patient_id", "INT", "9(10)", None),
        ("provider_npi", "VARCHAR(10)", "X(10)", None),
        ("claim_amount", "DECIMAL(12,2)", "9(10)V99", None),
        ("diagnosis_cd", "VARCHAR(10)", "X(10)", None),
        ("service_dt", "VARCHAR(10)", "X(10)", None),
        ("status", "VARCHAR(1)", "X(01)", None),
        ("card_number", "VARCHAR(19)", "X(19)", ("pci", "vault-token")),
        ("claim_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "provider": [
        ("provider_id", "INT", "9(10)", None),
        ("npi", "VARCHAR(10)", "X(10)", None),
        ("full_name", "VARCHAR(60)", "X(60)", ("pii", "none")),
        ("specialty", "VARCHAR(30)", "X(30)", None),
        ("clinic_code", "VARCHAR(10)", "X(10)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "medication": [
        ("medication_id", "INT", "9(10)", None),
        ("rxnorm_cd", "VARCHAR(12)", "X(12)", None),
        ("drug_name", "VARCHAR(50)", "X(50)", None),
        ("form", "VARCHAR(20)", "X(20)", None),
        ("strength", "VARCHAR(20)", "X(20)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "prescription": [
        ("prescription_id", "INT", "9(10)", None),
        ("patient_id", "INT", "9(10)", None),
        ("medication_id", "INT", "9(10)", None),
        ("prescriber_npi", "VARCHAR(10)", "X(10)", None),
        ("written_dt", "VARCHAR(10)", "X(10)", None),
        ("sig", "VARCHAR(80)", "X(80)", None),
        ("refills", "INT", "9(03)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "lab_order": [
        ("lab_order_id", "INT", "9(10)", None),
        ("patient_id", "INT", "9(10)", None),
        ("ordering_npi", "VARCHAR(10)", "X(10)", None),
        ("loinc_cd", "VARCHAR(12)", "X(12)", None),
        ("ordered_dt", "VARCHAR(10)", "X(10)", None),
        ("priority", "VARCHAR(10)", "X(10)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "lab_result": [
        ("lab_result_id", "INT", "9(10)", None),
        ("lab_order_id", "INT", "9(10)", None),
        ("loinc_cd", "VARCHAR(12)", "X(12)", None),
        ("value_num", "DECIMAL(10,3)", "9(07)V999", None),
        ("units", "VARCHAR(15)", "X(15)", None),
        ("abnormal_flag", "VARCHAR(2)", "X(02)", None),
        ("resulted_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "allergy": [
        ("allergy_id", "INT", "9(10)", None),
        ("patient_id", "INT", "9(10)", None),
        ("substance", "VARCHAR(40)", "X(40)", ("pii", "none")),
        ("reaction", "VARCHAR(40)", "X(40)", ("pii", "none")),
        ("severity", "VARCHAR(10)", "X(10)", None),
        ("noted_dt", "VARCHAR(10)", "X(10)", None),
    ],
    "immunization": [
        ("immunization_id", "INT", "9(10)", None),
        ("patient_id", "INT", "9(10)", None),
        ("cvx_cd", "VARCHAR(8)", "X(08)", None),
        ("administered_dt", "VARCHAR(10)", "X(10)", None),
        ("lot_number", "VARCHAR(20)", "X(20)", None),
        ("site", "VARCHAR(20)", "X(20)", None),
    ],
    "diagnosis": [
        ("diagnosis_id", "INT", "9(10)", None),
        ("encounter_id", "INT", "9(10)", None),
        ("icd10_cd", "VARCHAR(10)", "X(10)", None),
        ("description", "VARCHAR(60)", "X(60)", None),
        ("rank_order", "INT", "9(03)", None),
        ("updated_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "procedure": [
        ("procedure_id", "INT", "9(10)", None),
        ("encounter_id", "INT", "9(10)", None),
        ("cpt_cd", "VARCHAR(8)", "X(08)", None),
        ("description", "VARCHAR(60)", "X(60)", None),
        ("performed_dt", "VARCHAR(10)", "X(10)", None),
        ("modifier", "VARCHAR(4)", "X(04)", None),
    ],
    "appointment": [
        ("appointment_id", "INT", "9(10)", None),
        ("patient_id", "INT", "9(10)", None),
        ("provider_npi", "VARCHAR(10)", "X(10)", None),
        ("scheduled_ts", "VARCHAR(19)", "X(19)", None),
        ("status", "VARCHAR(12)", "X(12)", None),
        ("reason", "VARCHAR(60)", "X(60)", ("pii", "none")),
    ],
    "insurance": [
        ("insurance_id", "INT", "9(10)", None),
        ("patient_id", "INT", "9(10)", None),
        ("payer_name", "VARCHAR(40)", "X(40)", None),
        ("policy_number", "VARCHAR(25)", "X(25)", ("pii", "fpe")),
        ("group_number", "VARCHAR(20)", "X(20)", None),
        ("effective_dt", "VARCHAR(10)", "X(10)", None),
    ],
    "billing": [
        ("billing_id", "INT", "9(10)", None),
        ("claim_id", "INT", "9(10)", None),
        ("billed_amount", "DECIMAL(12,2)", "9(10)V99", None),
        ("paid_amount", "DECIMAL(12,2)", "9(10)V99", None),
        ("card_number", "VARCHAR(19)", "X(19)", ("pci", "vault-token")),
        ("posted_dt", "VARCHAR(10)", "X(10)", None),
    ],
    "vitals": [
        ("vitals_id", "INT", "9(10)", None),
        ("encounter_id", "INT", "9(10)", None),
        ("height_cm", "DECIMAL(6,2)", "9(04)V99", None),
        ("weight_kg", "DECIMAL(6,2)", "9(04)V99", None),
        ("systolic", "INT", "9(03)", None),
        ("diastolic", "INT", "9(03)", None),
        ("recorded_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "note": [
        ("note_id", "INT", "9(10)", None),
        ("encounter_id", "INT", "9(10)", None),
        ("author_npi", "VARCHAR(10)", "X(10)", None),
        ("note_type", "VARCHAR(20)", "X(20)", None),
        ("note_text", "VARCHAR(120)", "X(120)", ("pii", "none")),
        ("signed_ts", "VARCHAR(19)", "X(19)", None),
    ],
    "referral": [
        ("referral_id", "INT", "9(10)", None),
        ("patient_id", "INT", "9(10)", None),
        ("from_npi", "VARCHAR(10)", "X(10)", None),
        ("to_npi", "VARCHAR(10)", "X(10)", None),
        ("reason", "VARCHAR(60)", "X(60)", ("pii", "none")),
        ("referred_dt", "VARCHAR(10)", "X(10)", None),
    ],
}

# Source types, and the prefix that keeps every contract, source and target
# name unique across the matrix. 180 pipelines share one catalog and one run
# state directory, so a collision would silently make two pipelines fight over
# the same table.
FILE_TYPES = ["csv", "jsonl", "parquet", "avro", "ebcdic", "fixed"]
# sqlserver is deliberately absent: artio-ingest-api has no SQL Server reader, so a
# contract for it cannot be authored through the platform at all. Recorded as a
# finding rather than worked around, since working around it would mean
# hand-authoring a contract and testing nothing.
DB_TYPES = ["postgres", "mysql", "mariadb", "sqlite",
            "sqlserver", "oracle", "db2"]

PREFIX = {
    "csv": "csv", "jsonl": "jsl", "parquet": "pqt", "avro": "avr",
    "ebcdic": "ebc", "fixed": "fxw",
    "postgres": "pg", "mysql": "myq", "mariadb": "mdb", "sqlite": "slt",
    "sqlserver": "mss", "oracle": "orc", "db2": "db2",
    # The platform demo's kinds only (platform-demo/ehr): the scale run's
    # matrix above, and its authored contracts, predate them.
    "sybase": "syb", "hana": "han", "mongodb": "mgo",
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
    return f"emr.{PREFIX[source_type]}_{table}"
