"""What the CI-sized scale run must show, read from the lake and the services
rather than from the tools' own word for it.

    check.py --work DIR --size ci --baseline baseline.json --catalog URL --s3 HOST:PORT
             --source CONTAINER --keyring URL --custody URL

Correctness, each a failure:
  - every run succeeded, and the card feed reconciled against its control file
  - row counts agree three ways: the source, the extract's manifest and the
    table's current snapshot, whose data files are read back and counted
  - no duplicate keys landed (txn_id, customer_id)
  - token round trip: sampled card tokens from the lake, detokenised at
    Custody's gateway by the principal allowed to, give back the PAN in the
    feed for that transaction; sampled ciphertexts, decrypted by Keyring for
    the row's subject, give back the source value
  - protection: no PAN from the feed in the token column, nor in any text
    column of a data file, whole or inside a longer value; no protected profile value equal to its
    source; masked values keep only their trailing characters; a principal
    without the capability is refused by both services

Throughput: rows/s per pipeline, end to end (artio-run's wall clock: extract,
tokenise, load and commit), to the job summary and to results/summary.json.

Performance: fails only on a large regression against baseline.json, for the
sizes it has a figure for (see baseline.json for the threshold and why).

Needs pyarrow and fastavro (requirements.txt). Prints no secret and no
source value.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import random
import re
import subprocess
import sys
import urllib.error
import urllib.request

import fastavro
import pyarrow as pa
import pyarrow.compute as pc
import pyarrow.fs as pafs
import pyarrow.parquet as pq

SAMPLE = 60
FAILURES: list[str] = []
NOTES: list[str] = []


def fail(msg: str) -> None:
    FAILURES.append(msg)
    print(f"  FAIL {msg}", flush=True)


def ok(msg: str) -> None:
    print(f"  ok   {msg}", flush=True)


def expect(cond: bool, msg: str) -> bool:
    (ok if cond else fail)(msg)
    return cond


def http(method: str, url: str, body=None, headers=None) -> tuple[int, dict]:
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"Content-Type": "application/json", **(headers or {})})
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- url is built from the --catalog/--keyring/--custody flags the scale CI job passes, plus fixed API paths
        with urllib.request.urlopen(req, timeout=60) as r:  # nosec B310 -- url is built from the --catalog/--keyring/--custody flags the scale CI job passes, plus fixed API paths
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except ValueError:
            return e.code, {}


def luhn(digits: str) -> bool:
    total, alt = 0, False
    for ch in reversed(digits):
        d = ord(ch) - 48
        if alt:
            d *= 2
            if d > 9:
                d -= 9
        total += d
        alt = not alt
    return total % 10 == 0


PAN_RUN = re.compile(r"(?<!\d)\d{13,19}(?!\d)")


def luhn_hits(values) -> int:
    n = 0
    for v in values:
        if v is None:
            continue
        for m in PAN_RUN.findall(v):
            if luhn(m):
                n += 1
    return n


# ------------------------------------------------------------------ inputs --
def latest_run(work: str, contract: str) -> dict:
    runs = sorted(glob.glob(os.path.join(work, "state", contract, "runs", "*")))
    if not runs:
        fail(f"{contract}: no run in {work}/state")
        return {}
    d = runs[-1]
    out = {}
    for name in ("run.json", "extract.manifest.json", "ingest.manifest.json"):
        p = os.path.join(d, name)
        out[name] = json.load(open(p)) if os.path.exists(p) else {}
    return out


class Lake:
    def __init__(self, catalog: str, s3: str, key_file: str):
        self.catalog = catalog.rstrip("/")
        self.fs = pafs.S3FileSystem(access_key="scaleci", secret_key=open(key_file).read().strip(),
                                    endpoint_override=s3, scheme="http", region="us-east-1")

    def _path(self, uri: str) -> str:
        return re.sub(r"^s3a?://", "", uri)

    def table(self, ns: str, name: str) -> dict:
        status, body = http("GET", f"{self.catalog}/v1/namespaces/{ns}/tables/{name}")
        if status != 200:
            fail(f"{ns}.{name}: the catalog answered {status}")
            return {}
        return body["metadata"]

    def data_files(self, meta: dict) -> tuple[dict, list[tuple[str, int]]]:
        """The current snapshot and its live data files, from its manifests."""
        sid = meta.get("current-snapshot-id")
        snap = next((s for s in meta.get("snapshots", []) if s["snapshot-id"] == sid), None)
        if snap is None:
            return {}, []
        files = []
        with self.fs.open_input_file(self._path(snap["manifest-list"])) as f:
            manifests = [m["manifest_path"] for m in fastavro.reader(f)]
        for mp in manifests:
            with self.fs.open_input_file(self._path(mp)) as f:
                for e in fastavro.reader(f):
                    if e["status"] == 2:  # deleted
                        continue
                    df = e["data_file"]
                    if df.get("content", 0) != 0:
                        fail(f"unexpected delete file {df['file_path']}")
                        continue
                    files.append((self._path(df["file_path"]), df["record_count"]))
        return snap, files

    def read(self, files, columns=None):
        tables = [pq.read_table(p, columns=columns, filesystem=self.fs) for p, _ in files]
        return pa.concat_tables(tables) if tables else None


# -------------------------------------------------------------- the checks --
def check_run(name: str, run: dict, expected: int, reconcile: bool) -> None:
    r, x = run.get("run.json", {}), run.get("extract.manifest.json", {})
    expect(r.get("outcome") == "succeeded", f"{name}: run outcome {r.get('outcome')!r}")
    rows = (x.get("output") or {}).get("rows")
    expect(rows == expected, f"{name}: extract manifest rows {rows} = source {expected}")
    prot = r.get("protection") or {}
    expect(bool(prot.get("applied")), f"{name}: protection applied")
    if reconcile:
        rec = r.get("reconciliation") or {}
        checks = rec.get("checks") or []
        expect(rec.get("ok") is True and checks and all(c.get("ok") for c in checks),
               f"{name}: reconciled against the control file ({', '.join(c.get('check', '?') for c in checks)})")
        m = r.get("marker") or {}
        expect(m.get("records") == expected, f"{name}: control file records {m.get('records')} = {expected}")


def check_table(lake: Lake, name: str, table: str, expected: int, key: str):
    ns, t = table.split(".")
    meta = lake.table(ns, t)
    if not meta:
        return None
    snap, files = lake.data_files(meta)
    total = int((snap.get("summary") or {}).get("total-records", -1))
    expect(total == expected, f"{name}: snapshot total-records {total} = source {expected}")
    counted = sum(n for _, n in files)
    expect(counted == expected, f"{name}: {len(files)} live data files, {counted} records in their manifests")
    keys = lake.read(files, [key])
    if keys is None:
        fail(f"{name}: no data files")
        return None
    expect(keys.num_rows == expected, f"{name}: {keys.num_rows} rows read back from the lake")
    distinct = pc.count_distinct(keys[key]).as_py()
    expect(distinct == expected, f"{name}: {distinct} distinct {key}, no duplicates")
    return files


def check_card(args, lake: Lake, files, txn: int) -> None:
    custody_conf = os.path.join(os.environ.get("CUSTODY_SRC", ""), ".testenv", "gw-principals.json")
    t = lake.read(files, ["txn_id", "card_number"])
    tokens = t["card_number"]
    expect(pc.sum(pc.is_null(tokens)).as_py() in (0, None), "card_txn: every row has a token")

    # Every PAN the feed holds, read from the feed itself. A PAN anywhere in
    # the lake is a leak; a Luhn test alone cannot say so, because Custody's
    # tokens are digit strings often enough that some pass it by chance.
    layout, reclen = copybook(os.path.join(args.work, "data", "card_txn_v2.cpy"))
    feed = sorted(glob.glob(os.path.join(args.work, "landing", "card_txn_*.dat")))[0]
    expect(os.path.getsize(feed) == reclen * txn, f"card_txn: the feed is {txn} records of {reclen} bytes")
    o, w = layout["CARD-NUMBER"]
    pans = set()
    with open(feed, "rb") as f:
        while True:
            chunk = f.read(reclen * 65536)
            if not chunk:
                break
            for i in range(0, len(chunk), reclen):
                pans.add(chunk[i + o:i + o + w].decode("cp037").strip())
    pan_array = pa.array(sorted(pans))
    leaked = pc.sum(pc.is_in(tokens, value_set=pan_array)).as_py() or 0
    expect(leaked == 0, f"card_txn: none of the feed's {len(pans):,} PANs is a token ({t.num_rows:,} tokens)")
    # Every text column of the first data file: a PAN that escaped into
    # another field, whole or inside a longer value, would be found here.
    first = pq.read_table(files[0][0], filesystem=lake.fs)
    text = [c for c in first.column_names if str(first.schema.field(c).type) in ("string", "large_string")]
    found = 0
    for c in text:
        col = first[c]
        found += pc.sum(pc.is_in(col, value_set=pan_array)).as_py() or 0
        for v in pc.filter(col, pc.match_substring_regex(col, r"\d{13,19}")).to_pylist():
            found += sum(1 for m in PAN_RUN.findall(v) if m in pans)
    expect(found == 0, f"card_txn: no PAN from the feed in {len(text)} text columns of {first.num_rows:,} rows")
    NOTES.append(f"card_txn: {luhn_hits(tokens.to_pylist()):,} of {t.num_rows:,} tokens happen to pass a Luhn "
                 "check (digit-string tokens do, by chance); none is a PAN from the feed")

    # The round trip. The feed is fixed-length: record i is transaction i
    # (day 1), so a sampled transaction's PAN is read straight from its place.
    rows = t.to_pylist()
    sample = random.Random(7).sample(rows, min(SAMPLE, len(rows)))
    src = {}
    with open(feed, "rb") as f:
        for r in sample:
            tid = int(r["txn_id"])
            f.seek((tid - 1) * reclen)
            rec = f.read(reclen)
            got_id = int(field(rec, layout, "TXN-ID"))
            if got_id != tid:
                fail(f"card_txn: record {tid} holds transaction {got_id}")
                return
            src[r["card_number"]] = field(rec, layout, "CARD-NUMBER").strip()
    expect(not (set(src) & set(src.values())), "card_txn: no sampled token equals a source PAN")
    principals = json.load(open(custody_conf))
    allowed = next(k for k, p in principals.items() if "api:detokenize" in p.get("capabilities", []))
    refused = next(k for k, p in principals.items() if "api:detokenize" not in p.get("capabilities", []))
    toks = list(src)
    matched, n = 0, 0
    for i in range(0, len(toks), 10):  # the gateway's row ceiling for a detokenise
        batch = toks[i:i + 10]
        status, body = http("POST", f"{args.custody}/v1/detokenize", {"tokens": batch},
                            {"Authorization": f"Bearer {allowed}"})
        if status != 200:
            fail(f"card_txn: detokenise answered {status}")
            return
        for e in body.get("entries", []):
            n += 1
            matched += e.get("pan") == src.get(e.get("token"))
    expect(n == len(toks) and matched == n, f"card_txn: {matched}/{len(toks)} sampled tokens detokenise to the feed's PAN")
    status, _ = http("POST", f"{args.custody}/v1/detokenize", {"tokens": toks[:1]},
                     {"Authorization": f"Bearer {refused}"})
    expect(status == 403, f"card_txn: a principal without api:detokenize is refused ({status})")


def copybook(path: str):
    layout, off = {}, 0
    for line in open(path):
        m = re.match(r"\s*05\s+(\S+)\s+PIC\s+(S?)(X|9)\((\d+)\)(V99)?(\s+COMP-3)?\.", line)
        if not m:
            continue
        name, _, kind, n, v99, comp3 = m.groups()
        digits = int(n) + (2 if v99 else 0)
        width = digits // 2 + 1 if comp3 else int(n)
        layout[name] = (off, width)
        off += width
    return layout, off


def field(rec: bytes, layout, name: str) -> str:
    o, w = layout[name]
    return rec[o:o + w].decode("cp037")


ENCRYPTED = ["first_name", "middle_name", "last_name", "dob", "addr_line1"]
FPE = ["ssn", "id_doc_number"]
MASKED = {"phone_mobile": 4, "phone_home": 4, "phone_work": 4, "postal_cd": 3}
PSEUDO = ["email"]


def source_rows(container: str, ids: list[int], cols: list[str]) -> dict:
    q = (f"select customer_id, {', '.join(cols)} from customer_profile "  # nosec B608 -- cols are the ENCRYPTED/FPE/MASKED/PSEUDO constants; ids are int()-cast from the lake sample
         f"where customer_id in ({', '.join(str(i) for i in ids)})")
    out = subprocess.run(["docker", "exec", container, "psql", "-tA", "-F", "\t", "-U", "scaleci", "-d", "source",
                          "-c", q], check=True, capture_output=True, text=True).stdout
    rows = {}
    for line in out.splitlines():
        parts = line.split("\t")
        rows[int(parts[0])] = {c: (v if v != "" else None) for c, v in zip(cols, parts[1:])}
    return rows


def alnum_tail(s: str, k: int) -> str:
    return "".join(ch for ch in s if ch.isalnum())[-k:]


def check_profile(args, lake: Lake, files) -> None:
    cols = ENCRYPTED + FPE + list(MASKED) + PSEUDO
    t = lake.read(files, ["customer_id"] + cols)
    rows = t.to_pylist()
    sample = random.Random(11).sample(rows, min(SAMPLE, len(rows)))
    src = source_rows(args.source, [int(r["customer_id"]) for r in sample], cols)
    expect(len(src) == len(sample), f"customer_profile: {len(src)}/{len(sample)} sampled customers found in the source")
    same, bad_mask, bad_fpe = 0, 0, 0
    for r in sample:
        s = src.get(int(r["customer_id"]), {})
        for c in ENCRYPTED + FPE + PSEUDO:
            if s.get(c) is not None and r[c] == s[c]:
                same += 1
        for c in FPE:
            if s.get(c) is not None and (r[c] is None or len(r[c]) != len(s[c])):
                bad_fpe += 1
        for c, k in MASKED.items():
            if s.get(c) is None:
                continue
            v = r[c] or ""
            if v == s[c] or alnum_tail(v, k) != alnum_tail(s[c], k):
                bad_mask += 1
    expect(same == 0, f"customer_profile: no protected value equal to its source ({len(sample)} customers x {len(ENCRYPTED + FPE + PSEUDO)} columns)")
    expect(bad_fpe == 0, "customer_profile: format-preserved values keep their length")
    expect(bad_mask == 0, "customer_profile: masked values keep only their trailing characters")

    # The round trip through Keyring, for the encrypted columns: the subject
    # is the row's customer, as the extract named it.
    token = open(os.path.join(args.work, "secrets", "keyring", "api-token")).read().strip()
    cap = open(os.path.join(args.work, "secrets", "keyring", "capability")).read().strip()
    subjects, values, want = [], [], []
    for r in sample:
        s = src.get(int(r["customer_id"]), {})
        for c in ENCRYPTED:
            if r[c] is not None and s.get(c) is not None:
                subjects.append(f"customer:{r['customer_id']}")
                values.append(r[c])
                want.append(s[c])
    status, body = http("POST", f"{args.keyring}/v1/decrypt", {"subjects": subjects, "values": values},
                        {"Authorization": f"Bearer {token}", "X-Restricted-Capability": cap})
    got = body.get("values") or []
    matched = sum(1 for g, w in zip(got, want) if g == w)
    expect(status == 200 and matched == len(want) and want,
           f"customer_profile: {matched}/{len(want)} sampled ciphertexts decrypt to the source value ({status})")
    status, _ = http("POST", f"{args.keyring}/v1/decrypt", {"subjects": subjects[:1], "values": values[:1]},
                     {"Authorization": f"Bearer {token}"})
    expect(status == 403, f"customer_profile: decrypt without the restricted capability is refused ({status})")


# ---------------------------------------------------- throughput and gate --
def throughput(args, sizes: dict) -> list[dict]:
    rows = {"card-txn": sizes["card_txn"], "customer-profile": sizes["customers"]}
    out = []
    for line in open(os.path.join(args.work, "results", "timings.jsonl")):
        t = json.loads(line)
        n = rows[t["pipeline"]]
        out.append({**t, "rows": n, "rows_per_second": round(n / t["seconds"]) if t["seconds"] > 0 else 0})
    return out


def gate(args, results: list[dict]) -> dict:
    base = json.load(open(args.baseline))
    threshold = float(base["threshold"])
    figures = (base.get("sizes") or {}).get(args.size) or {}
    verdicts = {}
    for r in results:
        b = (figures.get(r["pipeline"]) or {}).get("rows_per_second")
        if not b:
            verdicts[r["pipeline"]] = "no baseline for this size: recorded only"
            continue
        floor = b * (1 - threshold)
        ratio = r["rows_per_second"] / b
        if r["rows_per_second"] < floor:
            fail(f"{r['pipeline']}: {r['rows_per_second']:,} rows/s is {ratio:.0%} of the baseline "
                 f"{b:,}; the gate fails below {floor:,.0f} ({1 - threshold:.0%})")
            verdicts[r["pipeline"]] = f"REGRESSION: {ratio:.0%} of baseline"
        else:
            ok(f"{r['pipeline']}: {r['rows_per_second']:,} rows/s, {ratio:.0%} of the baseline {b:,}")
            verdicts[r["pipeline"]] = f"{ratio:.0%} of baseline"
    return {"threshold": threshold, "baseline": figures, "verdicts": verdicts}


def summary(args, sizes, results, g) -> str:
    lines = [f"## Scale test, CI-sized ({args.size})", "",
             "A GitHub-hosted runner's figures (4 vCPU, 16 GB, every service on the same machine). "
             "They track regressions in this repository; they are not an estate figure.", "",
             f"Data: {sizes['customers']:,} customers from Postgres, {sizes['card_txn']:,} card transactions "
             f"({sizes['cards']:,} cards) from an EBCDIC unload.", "",
             "| pipeline | rows | seconds | rows/s | vs baseline |", "|---|---:|---:|---:|---|"]
    for r in results:
        lines.append(f"| {r['pipeline']} | {r['rows']:,} | {r['seconds']:.1f} | {r['rows_per_second']:,} | "
                     f"{g['verdicts'].get(r['pipeline'], '')} |")
    lines += ["", f"Gate: fail below {1 - g['threshold']:.0%} of the baseline in deploy/scale/ci/baseline.json.", ""]
    if FAILURES:
        lines += ["**Failed:**", ""] + [f"- {f}" for f in FAILURES]
    else:
        lines.append("All correctness checks passed: row counts, reconciliation, token round trip, protection.")
    if NOTES:
        lines += [""] + [f"- {n}" for n in NOTES]
    return "\n".join(lines) + "\n"


def main() -> int:
    ap = argparse.ArgumentParser()
    for a in ("work", "size", "baseline", "catalog", "s3", "source", "keyring", "custody"):
        ap.add_argument(f"--{a}", required=True)
    args = ap.parse_args()
    sizes = json.load(open(os.path.join(args.work, "data", "sizes.json")))
    lake = Lake(args.catalog, args.s3, os.path.join(args.work, "secrets", "lake-key"))

    print("runs")
    check_run("card_txn", latest_run(args.work, "scale-card-txn"), sizes["card_txn"], reconcile=True)
    check_run("customer_profile", latest_run(args.work, "scale-customer-profile"), sizes["customers"], reconcile=False)
    print("lake")
    card = check_table(lake, "card_txn", "scale.card_txn", sizes["card_txn"], "txn_id")
    prof = check_table(lake, "customer_profile", "scale.customer_profile", sizes["customers"], "customer_id")
    print("protection and round trip")
    if card:
        check_card(args, lake, card, sizes["card_txn"])
    if prof:
        check_profile(args, lake, prof)
    print("throughput")
    results = throughput(args, sizes)
    g = gate(args, results)

    md = summary(args, sizes, results, g)
    out = {"size": args.size, "sizes": sizes, "results": results, "gate": g, "failures": FAILURES}
    os.makedirs(os.path.join(args.work, "results"), exist_ok=True)
    json.dump(out, open(os.path.join(args.work, "results", "summary.json"), "w"), indent=2)
    open(os.path.join(args.work, "results", "summary.md"), "w").write(md)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        open(os.environ["GITHUB_STEP_SUMMARY"], "a").write(md)
    print()
    print(md)
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.exit(main())
