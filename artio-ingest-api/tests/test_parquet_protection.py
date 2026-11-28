"""A Parquet source is not assumed to be raw.

The class of a column is readable from its values; whether those values have
already been through a protection step is not. So for a file this platform did
not produce, a proposed mode would be a recommendation with nothing behind it —
and the default should not be the thing that decides.
"""
import json

from fastapi.testclient import TestClient

from artio_ingest_api import app as app_module


class FakeSample:
    row_count = 2
    decoder = "parquet"
    warnings: list[str] = []
    rows = [{"ssn": "962-75-2585", "card_number": "4111111111111111"}]


class FakeProposal:
    def __init__(self, column, cls, mode):
        self.column, self.cls, self.mode = column, cls, mode

    def to_dict(self):
        return {"column": self.column, "class": self.cls, "mode": self.mode,
                "entity": None, "name_entities": [], "agreement": "agree",
                "mean_score": 0.9, "hit_rate": 1.0, "free_text": False,
                "note": None, "basis": "values"}


class FakeClassifier:
    registered = ["US_SSN", "CREDIT_CARD"]

    def classify_table(self, rows, threshold=0.4):
        return [FakeProposal("ssn", "pii", "fpe"),
                FakeProposal("card_number", "pci", "vault-token")]


def client(monkeypatch):
    monkeypatch.setattr(app_module, "fetch_sample", lambda conn, n: FakeSample())
    monkeypatch.setattr(app_module, "_classifier", lambda key: FakeClassifier())
    monkeypatch.setattr(app_module, "_resolve_job_source", lambda src: object())
    return TestClient(app_module.app)


def classify(c, fmt):
    r = c.post("/v1/classifications", json={
        "regions": ["US"], "source_path": "/landed/x." + fmt, "source_format": fmt})
    assert r.status_code == 200, r.text
    return r.json()


def test_a_parquet_source_proposes_no_protection(monkeypatch):
    body = classify(client(monkeypatch), "parquet")
    modes = {c["column"]: c["mode"] for c in body["columns"]}
    assert modes == {"ssn": "none", "card_number": "none"}


def test_the_classification_still_stands(monkeypatch):
    """Only the protection is withheld. What a column holds is a fact."""
    body = classify(client(monkeypatch), "parquet")
    classes = {c["column"]: c["class"] for c in body["columns"]}
    assert classes == {"ssn": "pii", "card_number": "pci"}


def test_it_says_why_and_names_the_columns(monkeypatch):
    body = classify(client(monkeypatch), "parquet")
    warning = " ".join(body["warnings"])
    assert "ssn" in warning and "card_number" in warning
    # The reason has to be in it, or it reads as the tool being unhelpful.
    assert "did not produce" in warning or "yours" in warning


def test_a_csv_source_is_unaffected(monkeypatch):
    """Only Parquet. A CSV is raw by construction — it cannot hold a token
    this platform would recognise, and it has no producer contract behind it."""
    body = classify(client(monkeypatch), "csv")
    modes = {c["column"]: c["mode"] for c in body["columns"]}
    assert modes == {"ssn": "fpe", "card_number": "vault-token"}
    assert not any("Parquet" in w for w in body["warnings"])
