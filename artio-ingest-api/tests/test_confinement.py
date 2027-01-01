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


CONTRACT = "name: {}\nsource: {{kind: sql}}\ndestination: {{table: raw.x}}\n"


@pytest.fixture
def outside():
    d = pathlib.Path(tempfile.mkdtemp()).resolve()
    (d / "theirs.yaml").write_text(CONTRACT.format("theirs"))
    return d


@pytest.fixture
def client():
    from fastapi.testclient import TestClient

    from artio_ingest_api.app import app
    return TestClient(app, client=("127.0.0.1", 50000))


def names(response):
    assert response.status_code == 200, response.text
    return sorted(c["name"] for c in response.json())


def test_contract_search_refuses_a_root_outside(jail, outside, client):
    for asked in (str(outside), "/etc", f"{jail},{outside}", f"{jail}/../{outside.name}"):
        r = client.get("/v1/contracts/discover", params={"roots": asked})
        assert r.status_code == 400, asked
        assert "theirs" not in r.text


def test_contract_search_does_not_read_through_links(jail, outside, client):
    (jail / "ours.yaml").write_text(CONTRACT.format("ours"))
    (jail / "link.yaml").symlink_to(outside / "theirs.yaml")
    (jail / "linked").symlink_to(outside)
    assert names(client.get("/v1/contracts/discover")) == ["ours"]
    assert names(client.get("/v1/contracts/discover", params={"roots": str(jail)})) == ["ours"]


def test_the_listing_does_not_describe_what_a_link_leads_to(jail, outside):
    (jail / "link.yaml").symlink_to(outside / "theirs.yaml")
    listed = {f["name"]: f["contract"] for f in B.browse(str(jail))["files"]}
    assert listed == {"link.yaml": None}


def test_contract_search_is_bounded(jail, monkeypatch):
    for d in ("node_modules", ".git", "a", "b"):
        (jail / d).mkdir()
        for i in range(3):
            (jail / d / f"{i}.yml").write_text(CONTRACT.format(f"{d}{i}"))
    assert len(list(B.contract_files(jail))) == 6
    (jail / "a" / "big.yaml").write_text(CONTRACT.format("big") + "#" * 2_000_001)
    from artio_ingest_api.contracts import discover_contracts
    assert "big" not in {c["name"] for c in discover_contracts([str(jail)])}
    monkeypatch.setattr(B, "MAX_FOUND", 2)
    assert len(list(B.contract_files(jail))) == 2
    monkeypatch.setattr(B, "MAX_WALKED", 1)
    assert list(B.contract_files(jail)) == []


def test_a_landing_pattern_does_not_lead_outside(jail, outside):
    from artio_ingest_api.sources import _landed_file

    (outside / "day.dat").write_text("x")
    (jail / "day_1.dat").symlink_to(outside / "day.dat")
    with pytest.raises(SampleError, match="outside"):
        _landed_file(Connection(name="x", kind="copybook", path=str(jail / "day_*.dat")))
    with pytest.raises(SampleError, match="outside"):
        _landed_file(Connection(name="x", kind="copybook", path=str(jail / "none" / "day*.dat"),
                                archive_to=str(outside)))


def test_a_csv_sample_reads_only_what_it_returns():
    from artio_ingest_api.sources import _rows_from_csv

    read = 0

    def lines():
        nonlocal read
        yield "a,b\n"
        for i in range(1_000_000):
            read += 1
            yield f"{i},x\n"

    cols, rows = _rows_from_csv(lines(), 5)
    assert cols == ["a", "b"] and len(rows) == 5 and read < 10
