"""One customer and one card, before and after: what the bank's own systems
hold, what the lake's tables hold, and what is left when the customer's key is
destroyed. For a person who runs the demo and asks what it did.

    ehr/.venv/bin/python look.py source <feed.dat>   the values at the source; day.sh, before the load
    ehr/.venv/bin/python look.py lake                the same row in the tables; keys/keys.sh, before the erasure
    ehr/.venv/bin/python look.py read <when>         the customer's name as it lies in the lake, opened with
                                                     their key, or refused; keys/keys.sh, before and after
    ehr/.venv/bin/python look.py show                all of it, side by side; run-all.sh, at its end
    ehr/.venv/bin/python look.py failed              the runs that Artio Orchestra counts as failed; run-all.sh

Every value is synthetic, made by gen-customers and gen-txn. They are kept in
.state/look.json, which the purge empties. The tables are read as any engine
reads them: the catalog, the current snapshot, and the files that it names.
"""
import io
import json
import os
import sys
import urllib.error
import urllib.request

D = os.path.dirname(os.path.abspath(__file__))
KEPT = os.path.join(D, ".state", "look.json")
WHO = os.environ.get("ARTIO_DEMO_ERASE", "97")  # the customer keys/keys.sh erases
# In the order of the two queries in source().
COLUMNS = ["FIRST_NAME", "LAST_NAME", "DOB", "ADDR_LINE1", "SSN", "EMAIL", "PHONE_MOBILE"]
HOW = {"FIRST_NAME": "encrypted under the customer's own key", "LAST_NAME": "encrypted", "DOB": "encrypted",
       "ADDR_LINE1": "encrypted", "SSN": "replaced, same format", "EMAIL": "pseudonym", "PHONE_MOBILE": "masked"}


def port(name, default):
    """A host port as env.sh exported it, or as ports.sh recorded it."""
    if os.environ.get(name):
        return os.environ[name]
    path = os.path.join(D, ".state", "ports.env")
    if os.path.exists(path):
        for line in open(path):
            if line.startswith(name + "="):
                return line.split("=", 1)[1].strip()
    return default


def setting(name):
    """What env.sh sets: a secret comes as <name>_FILE (secret-files.sh), the rest as it is."""
    path = os.environ.get(name + "_FILE")
    return open(path).read().strip() if path else os.environ[name]


def kept():
    return json.load(open(KEPT)) if os.path.exists(KEPT) else {}


def keep(**more):
    now = kept()
    now.update(more)
    with open(os.open(KEPT, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump(now, f, indent=1)


def get(url, body=None, headers=None):
    req = urllib.request.Request(url, data=None if body is None else json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json", **(headers or {})})
    # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- every url is http://127.0.0.1 with a port of ports.sh
    return json.load(urllib.request.urlopen(req, timeout=30))  # nosec B310 -- every url is http://127.0.0.1 with a port of ports.sh


def source(feed):
    """The customer in the core database, and the first card payment of the mainframe's file."""
    if os.environ.get("ARTIO_CORE_DB") == "postgres":
        import psycopg
        with psycopg.connect(setting("BRANCH_DSN")) as c:
            row = c.execute('SELECT "FIRST_NAME", "LAST_NAME", "DOB", "ADDR_LINE1", "SSN", "EMAIL", "PHONE_MOBILE" '
                            'FROM kyc.customer_profile WHERE "CUSTOMER_ID" = %s', (int(WHO),)).fetchone()
    else:
        import oracledb
        with oracledb.connect(user="system", password="artio", dsn="127.0.0.1:%s/FREEPDB1" % port("ARTIO_ORACLE_PORT", "1521")) as c:  # nosec B106 -- the demo's own throwaway Oracle, on the loopback
            row = c.cursor().execute("SELECT FIRST_NAME, LAST_NAME, DOB, ADDR_LINE1, SSN, EMAIL, PHONE_MOBILE "
                                     "FROM KYC.CUSTOMER_PROFILE WHERE CUSTOMER_ID = :1", (int(WHO),)).fetchone()
    # gen-txn's record begins: TXN-ID 9(15), TXN-DATE 9(8), TXN-TIME 9(6),
    # POST-DATE 9(8), CUSTOMER-ID 9(10), CARD-NUMBER X(16); EBCDIC, cp037.
    with open(feed, "rb") as f:
        rec = f.read(63).decode("cp037")
    keep(who=WHO, source={k: str(v)[:10] if k == "DOB" else str(v) for k, v in zip(COLUMNS, row)},
         card={"txn_id": int(rec[:15]), "source": rec[47:63]})


def table(name):
    """The rows of a table's current snapshot."""
    import fastavro
    import pyarrow as pa
    import pyarrow.fs as fs
    import pyarrow.parquet as pq
    props = dict(p.split("=", 1) for p in setting("CATALOG_PROPS").split(","))
    s3 = fs.S3FileSystem(access_key=props["s3.access-key-id"], secret_key=props["s3.secret-access-key"], region=props["s3.region"],
                         endpoint_override=props["s3.endpoint"].split("://", 1)[1], scheme="http", force_virtual_addressing=False)

    def data(uri):
        with s3.open_input_file(uri.split("://", 1)[1]) as f:
            return io.BytesIO(f.read())
    ns, t = name.split(".")
    meta = get("http://127.0.0.1:%s/v1/namespaces/%s/tables/%s" % (port("ARTIO_CATALOG_PORT", "8182"), ns, t))["metadata"]
    snap = next(s for s in meta["snapshots"] if s["snapshot-id"] == meta["current-snapshot-id"])
    files = [e["data_file"]["file_path"] for m in fastavro.reader(data(snap["manifest-list"])) if m.get("content", 0) == 0
             for e in fastavro.reader(data(m["manifest_path"])) if e["status"] != 2]
    return pa.concat_tables([pq.read_table(data(f)) for f in files], promote_options="permissive")


def lake():
    import pyarrow.compute as pc
    have = kept()
    t = table("raw.customer_profile")
    row = t.filter(pc.equal(pc.cast(t["CUSTOMER_ID"], "int64"), int(have["who"]))).select(COLUMNS).to_pylist()[-1]
    c = table("raw.card_txn")
    card = c.filter(pc.equal(pc.cast(c["txn_id"], "int64"), have["card"]["txn_id"])).select(["card_number"]).to_pylist()[-1]
    keep(lake={k: str(v) for k, v in row.items()}, card={**have["card"], "lake": card["card_number"]},
         rows={"customers": t.num_rows, "cards": c.num_rows})


def read(when):
    """The value that lies in the lake, asked of Artio Keyring with the operator's credentials (keys/keys.sh)."""
    have = kept()
    try:
        out = get(os.environ["ARTIO_KEYRING_URI"] + "/v1/decrypt",
                  {"subjects": ["customer:" + have["who"]], "values": [have["lake"]["FIRST_NAME"]]},
                  {"Authorization": "Bearer " + setting("ARTIO_KEYRING_API_TOKEN"),
                   "x-restricted-capability": setting("ARTIO_KEYRING_RESTRICTED_CAPABILITY")})["values"][0]
    except urllib.error.HTTPError as e:
        out = "refused (%d: %s)" % (e.code, json.load(e).get("error", ""))
    keep(reads={**have.get("reads", {}), when: out})


def show():
    have = kept()

    def line(name, a, b, how):
        print("    %-13s %-28s %-34s %s" % (name, a[:27], b if len(b) <= 33 else b[:30] + "...", how))
    print("  What the demo did to one customer and one card (synthetic data):\n")
    line("", "at the bank", "in the lake", "")
    for c in COLUMNS:
        line(c, have["source"][c], have["lake"][c], HOW[c])
    line("CARD_NUMBER", have["card"]["source"], have["card"]["lake"], "token; the number stays in Artio Custody")
    reads = have.get("reads", {})
    if len(reads) < 2:
        sys.exit("look.py: the step \"keys\" did not come to its end, so there is nothing to show of the erasure")
    print("\n  Customer %s's first name, taken from the lake and opened with their key: %s" % (have["who"], reads["before"]))
    print("  The same after the customer was erased, by destroying that key:       %s" % reads["after"])
    print("  No file in the lake was changed for that. %d customers and %d card payments were loaded like this." %
          (have["rows"]["customers"], have["rows"]["cards"]))
    if reads["before"] != have["source"]["FIRST_NAME"] or not reads["after"].startswith("refused (410"):
        sys.exit("look.py: the reads are not what they should be")
    for c in COLUMNS + ["card"]:
        a, b = (have["card"]["source"], have["card"]["lake"]) if c == "card" else (have["source"][c], have["lake"][c])
        if a in b:
            sys.exit(f"look.py: {c} is in the lake as it was at the source")


def failed():
    head = {"X-Artio-Orchestra-Project-ID": "retail-banking", "X-Artio-Orchestra-Operator-ID": "run-all"}
    runs = get("http://127.0.0.1:%s/projects/retail-banking/runs?limit=500" % port("ARTIO_ORCHESTRA_PORT", "8080"), headers=head)
    bad = sorted({r["job_id"] for r in runs if r.get("status") in ("FAILED", "TIMED_OUT", "CANCELLED", "LOST")})
    print(f"{len(runs)} runs, failed: {', '.join(bad) or 'none'}")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    what = {"source": source, "lake": lake, "read": read, "show": show, "failed": failed}
    if len(sys.argv) < 2 or sys.argv[1] not in what:
        sys.exit(__doc__)
    what[sys.argv[1]](*sys.argv[2:])
    # Arrow's S3 threads are not always gone when Python ends, and one that is left aborts the
    # process (one run in ten on a busy machine) after its work is done. All is written; so, out.
    sys.stdout.flush()
    os._exit(0)
