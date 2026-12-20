"""The join behind the authoring table.

What this module returns is what the screen says about whether a column is
protected, so the cases worth pinning are the ones where a wrong answer is
still a plausible-looking one.
"""
import urllib.error

import pytest

from artio_ingest_api import mapping


@pytest.fixture(autouse=True)
def _clear_cache():
    mapping._UNREACHABLE.clear()
    yield
    mapping._UNREACHABLE.clear()


def _draft(**over):
    d = {
        "name": "c",
        "dest_table": "raw.customers",
        "catalog_uri": "https://catalog.local",
        "fields": [
            {"name": "customer_id", "type": "integer", "nullable": False},
            {"name": "card_number", "type": "varchar(19)", "nullable": True},
            {"name": "first_name", "type": "varchar(50)", "nullable": True},
        ],
        "tokenization_columns": [
            {"name": "card_number", "class": "pci", "mode": "vault-token"},
            {"name": "first_name", "class": "pii", "mode": "none"},
        ],
    }
    d.update(over)
    return d


def test_classification_reaches_the_row():
    # The screen reads these fields. A pipeline that tokenizes a card number
    # must not render as one that classifies nothing.
    m = mapping.build(_draft())
    by = {c["source_name"]: c for c in m["columns"]}
    assert by["card_number"]["data_class"] == "pci"
    assert by["card_number"]["mode"] == "vault-token"
    assert m["tokenized"] == 1


def test_classified_but_unprotected_is_not_unclassified():
    # A name is personal data whether or not anything is done to it. These two
    # states looked identical for a long time and the distinction is the whole
    # reason the column exists.
    m = mapping.build(_draft())
    by = {c["source_name"]: c for c in m["columns"]}
    assert by["first_name"]["data_class"] == "pii"
    assert by["first_name"]["mode"] == "none"
    assert by["customer_id"]["data_class"] is None
    assert m["unprotected"] == 1


def test_missing_table_reports_no_reason(monkeypatch):
    # A pipeline that has never run has no destination table. That is ordinary
    # and is not an error to show anyone.
    def _404(url, timeout=0):
        raise urllib.error.HTTPError(url, 404, "not found", {}, None)

    monkeypatch.setattr(mapping.urllib.request, "urlopen", _404)
    cols, reason = mapping.live_table_columns("https://catalog.local", "raw.customers")
    assert cols is None and reason is None


def test_unreachable_catalog_reports_a_reason(monkeypatch):
    # Distinct from the above. Both used to be None, so the screen said the
    # destination type was unknown whether the table was absent or the catalog
    # was down — and one of those is a thing to go and fix.
    def _down(url, timeout=0):
        raise urllib.error.URLError("Name or service not known")

    monkeypatch.setattr(mapping.urllib.request, "urlopen", _down)
    cols, reason = mapping.live_table_columns("https://catalog.local", "raw.customers")
    assert cols is None
    assert reason and "unreachable" in reason


def test_unreachable_catalog_is_not_asked_twice(monkeypatch):
    # Authoring hits this endpoint on every open, and a dead host costs a
    # timeout each time. Remember it briefly.
    calls = []

    def _down(url, timeout=0):
        calls.append(url)
        raise urllib.error.URLError("down")

    monkeypatch.setattr(mapping.urllib.request, "urlopen", _down)
    for _ in range(5):
        mapping.live_table_columns("https://catalog.local", "raw.customers")
    assert len(calls) == 1


def test_recovery_is_noticed(monkeypatch):
    def _down(url, timeout=0):
        raise urllib.error.URLError("down")

    monkeypatch.setattr(mapping.urllib.request, "urlopen", _down)
    _, reason = mapping.live_table_columns("https://catalog.local", "raw.customers")
    assert reason

    # Once the memory of the failure lapses, the catalog is asked again rather
    # than being written off for the life of the process.
    mapping._UNREACHABLE.clear()

    class _Resp:
        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

        def read(self):
            return b'{"metadata": {"current-schema-id": 0, "schemas": [{"schema-id": 0, "fields": [{"name": "card_number", "type": "string", "required": false}]}]}}'

    monkeypatch.setattr(mapping.urllib.request, "urlopen", lambda url, timeout=0: _Resp())
    monkeypatch.setattr(mapping.json, "load", lambda r: __import__("json").loads(r.read()))
    cols, reason = mapping.live_table_columns("https://catalog.local", "raw.customers")
    assert reason is None
    assert cols and "card_number" in cols


def test_non_http_catalog_uri_is_never_opened(monkeypatch, tmp_path):
    # catalog_uri is a draft field an API caller writes; a file:// URI must
    # not make the API read a local file and return what it parsed.
    opened = []
    monkeypatch.setattr(mapping.urllib.request, "urlopen",
                        lambda url, timeout=0: opened.append(url))
    cols, reason = mapping.live_table_columns(f"file://{tmp_path}", "raw.customers")
    assert opened == []
    assert cols is None and "not http(s)" in reason


def test_table_parts_are_quoted_into_the_path(monkeypatch):
    seen = []

    def _404(url, timeout=0):
        seen.append(url)
        raise urllib.error.HTTPError(url, 404, "not found", {}, None)

    monkeypatch.setattr(mapping.urllib.request, "urlopen", _404)
    mapping.live_table_columns("https://catalog.local", "../admin?x=1.t#y")
    assert seen == ["https://catalog.local/v1/namespaces/..%2Fadmin%3Fx%3D1/tables/t%23y"]
