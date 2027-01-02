"""What qualification/vaults.sh asks the lake and the two vaults.

    vaults.py remember             keep 60 cards and 60 people: what the lake holds, and what the source holds
    vaults.py readback [--gone ID] every one of them is read back through the vaults; the person ID is refused, for good
    vaults.py unchanged            both tables are at the snapshot that `remember` saw
    vaults.py nothing-in-clear     no card number, and no protected value of a person, in any Parquet file of the lake
    vaults.py day DATE N M         the day's partition has N payments and M people, and every card the token it has had

Every answer is read from the lake's files, the source and the services. It
builds on deploy/scale/ci/check.py, and prints no value. Exit 0 when all of it
is right.
"""
import glob
import json
import os
import random
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "deploy", "scale", "ci"))
import check  # noqa: E402
import pyarrow as pa  # noqa: E402
import pyarrow.compute as pc  # noqa: E402
import pyarrow.fs as pafs  # noqa: E402
import pyarrow.parquet as pq  # noqa: E402

WORK = os.environ["SCALE_CI_WORK"]
CATALOG = "http://127.0.0.1:" + os.environ.get("SCALE_CI_CATALOG_PORT", "8182")
S3 = "127.0.0.1:" + os.environ.get("SCALE_CI_LAKE_PORT", "9000")
KEYRING = "http://127.0.0.1:" + os.environ.get("SCALE_CI_KEYRING_PORT", "18090")
CUSTODY = "http://127.0.0.1:18500"
SOURCE = "scale-ci-source"
KEPT = os.path.join(WORK, "kept.json")
TABLES = ("card_txn", "customer_profile")
# What must never be in the lake as it was at the source. Masked columns keep
# their last characters by design, so they are not here.
PROTECTED = check.ENCRYPTED + check.FPE + check.PSEUDO


def secret(name):
    with open(os.path.join(WORK, "secrets", "keyring", name)) as f:
        return f.read().strip()


def lake():
    return check.Lake(CATALOG, S3, os.path.join(WORK, "secrets", "lake-key"))


def cards_of_feed():
    """Every transaction's card number, by its id, from the file that the mainframe sent."""
    layout, reclen = check.copybook(os.path.join(WORK, "data", "card_txn_v2.cpy"))
    feed = sorted(glob.glob(os.path.join(WORK, "landing", "card_txn_*.dat")))[0]
    out = {}
    with open(feed, "rb") as f:
        while rec := f.read(reclen):
            out[int(check.field(rec, layout, "TXN-ID"))] = check.field(rec, layout, "CARD-NUMBER").strip()
    return out


def rows(lk, table, columns):
    _, files = lk.data_files(lk.table("scale", table))
    return lk.read(files, columns)


def snapshots(lk):
    return {t: lk.table("scale", t).get("current-snapshot-id") for t in TABLES}


def remember():
    lk, pick = lake(), random.Random(23)
    pans = cards_of_feed()
    cards = pick.sample(rows(lk, "card_txn", ["txn_id", "card_number"]).to_pylist(), 60)
    people = pick.sample(rows(lk, "customer_profile", ["customer_id"] + check.ENCRYPTED).to_pylist(), 60)
    src = check.source_rows(SOURCE, [int(p["customer_id"]) for p in people], check.ENCRYPTED)
    kept = {
        "snapshots": snapshots(lk),
        "cards": {c["card_number"]: pans[int(c["txn_id"])] for c in cards},
        "people": {str(p["customer_id"]): [[p[c], src[int(p["customer_id"])][c]] for c in check.ENCRYPTED if p[c] is not None]
                   for p in people},
    }
    with open(os.open(KEPT, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump(kept, f)
    check.expect(all(kept["people"].values()), f"kept {len(kept['cards'])} cards and {len(kept['people'])} people")


def kept():
    with open(KEPT) as f:
        return json.load(f)


def decrypt(person, values):
    return check.http("POST", KEYRING + "/v1/decrypt", {"subjects": ["customer:" + person] * len(values), "values": values},
                      {"Authorization": "Bearer " + secret("api-token"), "X-Restricted-Capability": secret("capability")})


def readback(gone=None):
    k = kept()
    with open(os.path.join(os.environ["CUSTODY_SRC"], ".testenv", "gw-principals.json")) as f:
        who = next(c for c, p in json.load(f).items() if "api:detokenize" in p.get("capabilities", []))
    tokens, right = list(k["cards"]), 0
    for i in range(0, len(tokens), 10):  # the gateway's row ceiling for this principal
        status, body = check.http("POST", CUSTODY + "/v1/detokenize", {"tokens": tokens[i:i + 10]}, {"Authorization": "Bearer " + who})
        if status != 200:
            check.fail(f"Custody answered {status}")
            break
        right += sum(k["cards"].get(e["token"]) == e["pan"] for e in body["entries"])
    check.expect(right == len(tokens), f"{right} of {len(tokens)} cards read back to the number in the feed")
    right = total = 0
    for person, pairs in k["people"].items():
        status, body = decrypt(person, [c for c, _ in pairs])
        if person == gone:
            check.expect(status == 410, f"the erased person's values are refused as gone ({status})")
            continue
        total += len(pairs)
        if status == 200:
            right += sum(g == p for g, (_, p) in zip(body["values"], pairs))
    check.expect(right == total and total > 0, f"{right} of {total} values of {len(k['people']) - (gone is not None)} people read back to the source's")
    if gone is not None:
        check.expect(gone in k["people"], "the erased person is one of those that were kept")


def unchanged():
    check.expect(snapshots(lake()) == kept()["snapshots"], "both tables are at the snapshot they were at")


def nothing_in_clear():
    """Every Parquet file under the warehouse, also those that no table names: what a run that failed left there counts too."""
    lk = lake()
    pans = pa.array(sorted(set(cards_of_feed().values())))
    q = "select customer_id, " + ", ".join(PROTECTED) + " from customer_profile"  # nosec B608 -- constants of check.py
    out = check.subprocess.run(["docker", "exec", SOURCE, "psql", "-tA", "-F", "\t", "-U", "scaleci", "-d", "source", "-c", q],
                               check=True, capture_output=True, text=True).stdout
    people = [line.split("\t") for line in out.splitlines()]
    column = {c: i + 1 for i, c in enumerate(PROTECTED)}
    # Anybody's card number, name, date, address or e-mail is one too many. A
    # format-preserved number is another number of the same form, and by chance
    # somebody else's: among 100,000 people with nine digits each, ten times. So
    # those are held against the person's own, and the others are only counted.
    anybodys = {c: pa.array(sorted({p[i] for p in people if p[i]})) for c, i in column.items()}
    own = {c: {p[0]: p[column[c]] for p in people} for c in check.FPE}
    files = [f.path for f in lk.fs.get_file_info(pafs.FileSelector("warehouse", recursive=True)) if f.path.endswith(".parquet")]
    found, looked, others = {}, 0, 0
    for path in files:
        names = pq.read_schema(path, filesystem=lk.fs).names
        for c in [c for c in ("card_number", *PROTECTED) if c in names]:
            t = pq.read_table(path, columns=[c] + (["customer_id"] if c in own else []), filesystem=lk.fs)
            col = pc.cast(t[c], pa.string())
            n = pc.sum(pc.is_in(col, value_set=pans if c == "card_number" else anybodys[c])).as_py() or 0
            if c in own:
                mine = sum(1 for who, v in zip(t["customer_id"].to_pylist(), col.to_pylist()) if v and own[c].get(str(who)) == v)
                others, n = others + n - mine, mine
            if n:
                found[c] = found.get(c, 0) + n
            looked += len(col)
    check.expect(not found and looked > 0, f"{found or 'none'} of {looked:,} protected values in {len(files)} files are as they were at the source")
    print(f"       ({others} format-preserved numbers are by chance those of somebody else)")


def day(date, payments, people):
    lk = lake()
    c = rows(lk, "card_txn", ["txn_id", "card_number", "business_date"]).to_pylist()
    today = {r["txn_id"]: r["card_number"] for r in c if str(r["business_date"]) == date}
    check.expect(len(today) == int(payments), f"{len(today)} payments on {date}, want {payments}")
    # The feed is the same one every day, so a payment's token must be too: a
    # vault that lost its memory of a card would give it a second token, and
    # everything that is joined by it would fall apart without an error.
    other = sum(1 for r in c if today.get(r["txn_id"], r["card_number"]) != r["card_number"])
    check.expect(other == 0, f"{other} of {len(c)} payments have another token than the same card on another day")
    p = rows(lk, "customer_profile", ["customer_id", "business_date"]).to_pylist()
    n = len({r["customer_id"] for r in p if str(r["business_date"]) == date})
    total = sum(1 for r in p if str(r["business_date"]) == date)
    check.expect(n == total == int(people), f"{n} people in {total} rows on {date}, want {people}")


if __name__ == "__main__":
    what, *args = sys.argv[1:] or [""]
    if what == "readback":
        readback(args[1] if args[:1] == ["--gone"] else None)
    elif what in ("remember", "unchanged", "nothing-in-clear", "day"):
        {"remember": remember, "unchanged": unchanged, "nothing-in-clear": nothing_in_clear, "day": day}[what](*args)
    else:
        sys.exit(__doc__)
    sys.exit(1 if check.FAILURES else 0)
