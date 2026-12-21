"""egressproxy against docs/proxy-conformance.json, the test vectors every
implementation of the proxy rule in the estate passes (docs/PROXY.md)."""
from __future__ import annotations

import json
import pathlib

import pytest

from artio_ingest_api import egressproxy

SPEC = json.loads((pathlib.Path(__file__).resolve().parents[2] / "docs" / "proxy-conformance.json")
                  .read_text(encoding="utf-8"))
RUNTIME = "python"


def test_the_runtime_reaches_proxies_over_the_schemes_the_spec_names():
    assert list(egressproxy.PROXY_SCHEMES) == SPEC["runtimes"][RUNTIME]["proxy_schemes"]


@pytest.mark.parametrize("case", SPEC["cases"], ids=[c["name"] for c in SPEC["cases"]])
def test_conformance(case):
    want = case.get("expect_by_runtime", {}).get(RUNTIME, case["expect"])
    try:
        cfg = egressproxy.load(dict(case["env"]))
    except egressproxy.ProxyConfigError as e:
        msg = str(e)
        if case.get("must_not_contain"):
            assert case["must_not_contain"] not in msg
        assert want.startswith("refused "), f"refused ({msg}); want {want}"
        assert want.split(" ", 1)[1] in msg
        return
    p = cfg.proxy_for(case["url"])
    got = "direct" if p is None else "proxy " + egressproxy.canonical(p)
    assert got == want
    if "record" in case:
        assert cfg.redacted() == case["record"]
