"""Resolving what a job reads.

The rule being pinned: the job's own answer wins, the connection supplies a
default, and everything authored before the split keeps working.
"""
import pytest

from artio_ingest_api import sourceref
from artio_ingest_api.sourceref import SourceError, resolve


class Conn:
    """Enough of a connection to stand in for one."""

    def __init__(self, **kw):
        self.name = kw.get("name", "c")
        self.kind = kw.get("kind", "postgres")
        self.table = kw.get("table")
        self.query = kw.get("query")
        self.path = kw.get("path")
        self.copybook = kw.get("copybook")
        self.code_page = kw.get("code_page", "cp037")
        self.encoding = kw.get("encoding", "ebcdic")


def test_job_names_its_own_table():
    ref = resolve({"source_table": "public.orders"}, Conn(kind="postgres"))
    assert ref.table == "public.orders"
    assert ref.select() == "SELECT * FROM public.orders"


def test_two_jobs_can_share_one_database():
    # The point of the split. One connection, two pipelines, two tables — which
    # the old model could not express at all.
    db = Conn(name="warehouse", kind="postgres")
    a = resolve({"source_table": "public.customers"}, db)
    b = resolve({"source_table": "public.orders"}, db)
    assert (a.table, b.table) == ("public.customers", "public.orders")
    assert a.connection == b.connection == "warehouse"


def test_old_connection_still_supplies_its_table():
    # 245 drafts reference a connection and name no table of their own. They
    # must keep opening.
    ref = resolve({}, Conn(kind="postgres", table="customers"))
    assert ref.table == "customers"


def test_job_overrides_the_connections_table():
    ref = resolve({"source_table": "orders"}, Conn(kind="postgres", table="customers"))
    assert ref.table == "orders"


def test_a_file_needs_no_connection():
    ref = resolve({"source_format": "csv", "source_path": "/data/c.csv"})
    assert ref.kind == "csv"
    assert ref.category == sourceref.FILE
    assert ref.connection is None


def test_database_without_a_table_is_refused():
    with pytest.raises(SourceError, match="names no table or query"):
        resolve({}, Conn(kind="postgres"))


def test_file_without_a_path_is_refused():
    with pytest.raises(SourceError, match="names no file"):
        resolve({"source_format": "csv"})


def test_copybook_source_needs_a_layout():
    with pytest.raises(SourceError, match="copybook"):
        resolve({"source_format": "copybook", "source_path": "/data/c.dat"})


def test_code_page_only_appears_where_it_means_something():
    # It used to sit on every record, including Postgres connections and CSV
    # files, because the model was one flat shape.
    db = resolve({"source_table": "t"}, Conn(kind="postgres"))
    assert db.code_page is None and db.encoding is None

    csv = resolve({"source_format": "csv", "source_path": "/data/c.csv"})
    assert csv.code_page is None

    mf = resolve({"source_format": "copybook", "source_path": "/d.dat",
                  "copybook": "/d.cpy"})
    assert mf.code_page == "cp037" and mf.encoding == "ebcdic"


def test_a_query_beats_a_table():
    ref = resolve({"source_query": "SELECT 1", "source_table": "t"}, Conn())
    assert ref.select() == "SELECT 1"


def test_kind_catalogue_covers_every_engine_and_format():
    # The UI held its own list of six, so five engines and three file formats
    # the platform supports could not be chosen in it.
    kinds = {k["kind"] for k in sourceref.describe_kinds()}
    for expected in ("postgres", "mysql", "mariadb", "sqlserver", "oracle",
                     "db2", "sybase", "sqlite",
                     "csv", "jsonl", "parquet", "avro", "copybook", "fixed"):
        assert expected in kinds, f"{expected} missing from the catalogue"


def test_only_databases_need_a_connection():
    by = {k["kind"]: k for k in sourceref.describe_kinds()}
    assert by["postgres"]["needs_connection"] is True
    assert by["csv"]["needs_connection"] is False
    assert by["copybook"]["needs_connection"] is False
    # SQLite is a file on disk but is read through a driver and has tables, so
    # authoring it is database-shaped.
    assert by["sqlite"]["needs_connection"] is True


def test_unknown_kind_is_refused_rather_than_assumed():
    with pytest.raises(SourceError, match="does not say what it reads"):
        resolve({})


def test_as_connection_keeps_a_credential_reference():
    """Listing a database's tables read the stored connection; sampling one
    read this copy, which had dropped dsn_ref — so a vault: or env: credential
    listed fine and then could not be sampled."""
    from artio_ingest_api import sourceref
    from artio_ingest_api.sources import Connection

    base = Connection(name="pg", kind="postgres", environment="dev",
                      dsn_ref="vault:secret/data/x#dsn")
    ref = sourceref.resolve({"source_table": "public.t"}, base)
    assert sourceref.as_connection(ref, base).dsn_ref == "vault:secret/data/x#dsn"
