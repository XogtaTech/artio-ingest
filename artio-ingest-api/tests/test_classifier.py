"""The classifier's decisions, without the NLP model.

Building a real Classifier loads en_core_web_lg, which CI does not install. The
decisions under test here — what a column name indicates, what counts as free
text, when a date is a birth date, how names and values combine — sit above the
analyzer, so the analyzer is replaced with one that answers from a table.
deploy/scale/recall_offline.py measures the real thing end to end.
"""

from types import SimpleNamespace

import pytest

from artio_ingest_api import classifier as C


class FakeAnalyzer:
    """Answers analyze() from {value: (entity, score)}; anything else is clean."""

    def __init__(self, table):
        self.table = table
        self.calls = []

    def analyze(self, text, language, context):
        self.calls.append(text)
        hit = self.table.get(text)
        return [SimpleNamespace(entity_type=hit[0], score=hit[1])] if hit else []


def fake(table=None, terms=None) -> C.Classifier:
    clf = C.Classifier.__new__(C.Classifier)
    clf.analyzer = FakeAnalyzer(table or {})
    clf.terms = terms or {}
    clf.regions = ["US"]
    clf.registered = []
    return clf


# ── names ─────────────────────────────────────────────────────────────────

@pytest.mark.parametrize("column,tokens", [
    ("CUST-FNAME", ["cust", "fname"]),
    ("custFirstName", ["cust", "first", "name"]),
    ("InsuredDOB", ["insured", "dob"]),
    ("ADDR-LN1", ["addr", "ln", "1"]),
    ("icd10_cd", ["icd", "10", "cd"]),
    ("HTTPServerName", ["http", "server", "name"]),
])
def test_tokenize_reads_every_convention(column, tokens):
    assert C.tokenize(column) == tokens


@pytest.mark.parametrize("column,label", [
    # person names, spelled out and abbreviated
    ("first_name", "PERSON"), ("fname", "PERSON"), ("first_nm", "PERSON"),
    ("given_name", "PERSON"), ("surname", "PERSON"), ("lname", "PERSON"),
    ("LastName", "PERSON"), ("full_name", "PERSON"),
    # a generic name with a person's qualifier, or none
    ("cust_name", "PERSON"), ("manager_name", "PERSON"), ("name", "PERSON"),
    # birth dates
    ("dob", "DATE_OF_BIRTH"), ("birth_dt", "DATE_OF_BIRTH"),
    ("date_of_birth", "DATE_OF_BIRTH"), ("dateOfBirth", "DATE_OF_BIRTH"),
    ("birthdate", "DATE_OF_BIRTH"),
    # identifiers issued to a person
    ("mrn", "PERSONAL_ID"), ("member_id", "PERSONAL_ID"),
    ("subscriber_id", "PERSONAL_ID"), ("policy_no", "PERSONAL_ID"),
    ("policy_number", "PERSONAL_ID"), ("medical_record_number", "PERSONAL_ID"),
    # national identifiers
    ("ssn", "NATIONAL_ID"), ("sin", "NATIONAL_ID"), ("nino", "NATIONAL_ID"),
    ("social_security_number", "NATIONAL_ID"), ("passport_no", "NATIONAL_ID"),
    # contact
    ("phone", "PHONE_NUMBER"), ("tel", "PHONE_NUMBER"), ("mobile", "PHONE_NUMBER"),
    ("home_phone_number", "PHONE_NUMBER"), ("email", "EMAIL_ADDRESS"),
    ("e_mail", "EMAIL_ADDRESS"), ("emailAddress", "EMAIL_ADDRESS"),
    ("email_addr", "EMAIL_ADDRESS"),
    # addresses
    ("addr", "LOCATION"), ("street", "LOCATION"), ("address_line_1", "LOCATION"),
    ("home_address", "LOCATION"),
    # cards and accounts
    ("card_number", "CREDIT_CARD"), ("pan", "CREDIT_CARD"), ("card_no", "CREDIT_CARD"),
    ("acct_no", "BANK_ACCOUNT"), ("account_number", "BANK_ACCOUNT"),
    ("payee_account", "BANK_ACCOUNT"), ("iban", "IBAN_CODE"),
    # health, a special category
    ("diagnosis", "HEALTH_DATA"), ("dx", "HEALTH_DATA"), ("diagnosis_cd", "HEALTH_DATA"),
    ("icd10_cd", "HEALTH_DATA"), ("chief_complaint", "HEALTH_DATA"),
    ("reason_for_visit", "HEALTH_DATA"), ("allergy", "HEALTH_DATA"),
    ("substance", "HEALTH_DATA"), ("reaction", "HEALTH_DATA"),
    ("medication", "HEALTH_DATA"), ("clinical_note", "HEALTH_DATA"),
    # free text
    ("notes", "FREE_TEXT"), ("note_text", "FREE_TEXT"), ("comments", "FREE_TEXT"),
])
def test_name_dictionary(column, label):
    assert C.name_labels(column)[0] == label


@pytest.mark.parametrize("column", [
    # a thing's name, not a person's
    "merchant_name", "product_name", "drug_name", "file_name", "payer_name",
    # about the thing, not the thing
    "note_type", "note_id", "diagnosis_id", "medication_id", "allergy_dt",
    "account_id", "account_status", "card_status", "phone_type", "address_id",
    # not personal, or not a match
    "ip_address", "email_server", "birth_place", "updated_ts", "provider_npi",
    "business_unit", "hotel_code", "company", "reason_code",
])
def test_name_dictionary_leaves_alone(column):
    assert C.name_labels(column) == []


def test_squashed_compounds_match_without_separators():
    assert C.name_labels("PATIENTDATEOFBIRTH") == ["DATE_OF_BIRTH"]
    assert C.name_labels("custfirstname") == ["PERSON"]


# ── free text ─────────────────────────────────────────────────────────────

def test_a_short_column_with_a_weak_recogniser_is_not_free_text():
    """FIRST_NAME, upper case, found PERSON in 42% of rows and was thrown away
    as free text. A one-word column is not free text however weak the match."""
    values = [f"NAME{i}" for i in range(100)]
    table = {v: ("PERSON", 0.85) for v in values[:42]}
    p = fake(table).classify_column("given", values)      # a name the dictionary misses
    assert not p.free_text
    assert p.entity == "PERSON" and p.data_class == "pii" and p.basis == "values"


def test_long_text_with_occasional_hits_is_a_dlp_finding_not_a_class():
    values = [f"customer called about the statement on day {i}" for i in range(100)]
    table = {values[3]: ("CREDIT_CARD", 1.0), values[7]: ("CREDIT_CARD", 1.0)}
    p = fake(table).classify_column("details", values)
    assert p.free_text and p.data_class is None
    assert "DLP" in p.note


def test_a_rare_hit_in_a_short_column_is_noise():
    values = [f"CODE{i}" for i in range(100)]
    table = {values[0]: ("PHONE_NUMBER", 0.9), values[1]: ("PHONE_NUMBER", 0.9)}
    p = fake(table).classify_column("status", values)
    assert p.entity is None and p.data_class is None and not p.free_text


def test_a_rare_hit_counts_when_the_name_agrees():
    values = [f"NAME{i}" for i in range(100)]
    table = {values[0]: ("PERSON", 0.85)}
    p = fake(table).classify_column("first_name", values)
    assert p.agreement == "agree" and p.data_class == "pii"


def test_named_free_text_is_proposed_with_its_text_note():
    values = [f"pt seen with spouse, call back on day {i} re results" for i in range(50)]
    table = {values[0]: ("PERSON", 0.85)}
    p = fake(table).classify_column("note_text", values)
    assert p.free_text and p.agreement == "agree"
    assert (p.data_class, p.mode) == ("pii", None) and "Free text" in p.note


# ── dates ─────────────────────────────────────────────────────────────────

def test_a_date_is_personal_only_under_a_birth_like_name():
    values = ["1980-01-01", "1975-06-30", "1990-12-12"]
    table = {v: ("DATE_TIME", 0.85) for v in values}
    dob = fake(table).classify_column("birth_dt", values)
    assert dob.entity == "DATE_TIME" and dob.agreement == "agree"
    assert (dob.data_class, dob.mode) == ("pii", "fpe")
    ts = fake(table).classify_column("updated_ts", values)
    assert ts.entity is None and ts.data_class is None


# ── names and values together ─────────────────────────────────────────────

def test_agreement_takes_the_value_entity():
    values = ["123-45-6789"] * 10
    p = fake({"123-45-6789": ("US_SSN", 0.85)}).classify_column("ssn", values)
    assert p.basis == "both" and p.agreement == "agree" and p.entity == "US_SSN"
    assert p.data_class == "pii" and p.note == ""


def test_disagreement_is_kept_for_a_person():
    values = ["4111111111111111"] * 10
    p = fake({"4111111111111111": ("CREDIT_CARD", 1.0)}).classify_column("phone", values)
    assert p.agreement == "disagree" and "A person has to decide" in p.note
    assert p.data_class == "pci"


def test_names_only_trusts_the_name_and_says_so():
    p = fake().classify_column("member_id", ["M000100001", "M000100002"])
    assert p.basis == "names" and p.agreement == "names-only"
    assert (p.data_class, p.mode) == ("pii", "fpe") and "masked" in p.note


def test_health_fields_carry_the_special_category_note():
    p = fake().classify_column("chief_complaint", ["Chest pain", "Fever"])
    assert (p.data_class, p.mode) == ("pii", None)
    assert p.name_entities == ["HEALTH_DATA"] and "special category" in p.note


def test_an_npi_that_looks_like_a_phone_number_is_not_proposed():
    values = ["1234567893"] * 10
    p = fake({"1234567893": ("PHONE_NUMBER", 0.75)}).classify_column("provider_npi", values)
    assert p.entity == "PHONE_NUMBER" and p.data_class is None
    assert p.agreement == "disagree" and "NPI" in p.note


def test_presidio_context_words_corroborate_but_do_not_propose():
    terms = {"US_ITIN": {"payer"}}
    alone = fake(terms=terms).classify_column("payer_ref", ["A1", "B2"])
    assert alone.name_entities == [] and alone.data_class is None
    values = ["912-70-1234"] * 5
    seen = fake({"912-70-1234": ("US_ITIN", 0.85)}, terms).classify_column("payer_ref", values)
    assert seen.name_entities == ["US_ITIN"] and seen.agreement == "agree"


def test_upper_case_text_is_also_offered_title_cased():
    clf = fake({"Rosa": ("PERSON", 0.85)})
    p = clf.classify_column("given", ["ROSA"] * 5)
    assert "Rosa" in clf.analyzer.calls and p.entity == "PERSON"


def test_classify_table_keeps_column_order_and_shape():
    rows = [{"email": "a@example.org", "amount": "1.00"}]
    out = fake({"a@example.org": ("EMAIL_ADDRESS", 1.0)}).classify_table(rows)
    assert [p.column for p in out] == ["email", "amount"]
    d = out[0].to_dict()
    assert set(d) == {"column", "entity", "class", "mode", "basis", "hit_rate",
                      "mean_score", "name_entities", "agreement", "free_text", "note"}
