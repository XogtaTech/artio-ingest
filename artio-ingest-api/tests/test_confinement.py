"""Does every path a request supplies sit inside the browse boundary?

browse confines its listing. Sampling, import and write each take paths
straight from the request body, and they disclose more than a listing does:
sampling returns file contents, write creates files. Each must refuse what the
listing would refuse — same roots, symlinks resolved first.
"""

from __future__ import annotations

import pathlib
import shutil
import tempfile

import pytest

from artio_ingest_api import browse as B
from artio_ingest_api.sources import Connection, SampleError, fetch_sample


@pytest.fixture
def jail(monkeypatch):
    d = pathlib.Path(tempfile.mkdtemp()).resolve()
    monkeypatch.setenv("ARTIO_BROWSE_ROOTS", str(d))
    return d


def test_ensure_within_roots_accepts_inside(jail):
    got = B.ensure_within_roots(str(jail / "contract.yaml"))
    assert got == (jail / "contract.yaml")


def test_ensure_within_roots_refuses_outside(jail):
    with pytest.raises(B.BrowseError):
        B.ensure_within_roots("/etc/passwd")


def test_sample_refuses_path_outside_roots(jail):
    outside = pathlib.Path(tempfile.mkdtemp()) / "secret.csv"
    outside.write_text("a,b\n1,2\n")
    conn = Connection(name="x", kind="csv", path=str(outside))
    with pytest.raises(SampleError):
        fetch_sample(conn, 10)


@pytest.mark.skipif(shutil.which("artio-extract") is None,
                    reason="sampling a file runs artio-extract, which is not on PATH here")
def test_sample_allows_path_inside_roots(jail):
    inside = jail / "data.csv"
    inside.write_text("a,b\n1,2\n")
    conn = Connection(name="x", kind="csv", path=str(inside))
    sample = fetch_sample(conn, 10)
    assert sample.columns == ["a", "b"]


def test_import_contract_refuses_outside_roots(jail, tmp_path):
    from artio_ingest_api.contracts import import_contract

    outside = pathlib.Path(tempfile.mkdtemp()) / "contract.yaml"
    outside.write_text("name: x\n")
    with pytest.raises(ValueError):
        import_contract(str(outside), "x")
