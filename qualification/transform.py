"""What qualification/transform.sh asks of the tables that Artio ETL wrote.

    transform.py customers        the lake has the customers that the source has, and no e-mail address of theirs
    transform.py orders           the silver table is the join of the source's own tables, row by row
    transform.py rejected RUN     the rows that the run RUN set aside are those that are wrong, each with its reason
    transform.py revenue          the gold table is what the source itself adds up
    transform.py history DAY      the register's history after DAY, version by version
    transform.py remember         keep the snapshot each of the three tables is at
    transform.py unchanged        each is still at it

Every expected value is worked out without Artio: by PostgreSQL from the source
tables, or here from the register's rows. The tables are read from the lake's
files, as any engine reads them (deploy/scale/ci/check.py). What was found goes
to the file "said" in QUAL_ETL_WORK, in one line. Exit 0 when all of it is right.
"""
import csv
import datetime as dt
import decimal
import io
import json
import os
import subprocess  # nosec B404 -- docker exec with constant arguments
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "deploy", "scale", "ci"))
import check  # noqa: E402
import pyarrow.fs as pafs  # noqa: E402

WORK = os.environ["QUAL_ETL_WORK"]
TABLES = ("orders_settled", "daily_revenue", "register_history")
UTC = dt.timezone.utc


class Lake(check.Lake):
    """The rig's object store, whose credentials are those of compose.yaml."""

    def __init__(self):
        self.catalog = "http://127.0.0.1:8282"
        self.fs = pafs.S3FileSystem(access_key="minioadmin", secret_key="minioadmin",  # nosec B106 -- the rig's own, on the loopback
                                    endpoint_override="127.0.0.1:9100", scheme="http", region="us-east-1")

    def rows(self, name):
        meta = self.table("qual", name)
        _, files = self.data_files(meta) if meta else ({}, [])
        return [] if not files else self.read(files).to_pylist()


def source(query):
    """The source's answer, as text; None for a null."""
    out = subprocess.run(["docker", "exec", "qual-source", "psql", "-U", "postgres", "-d", "source", "-v", "ON_ERROR_STOP=1", "-c",  # nosec B603 B607
                          f"SET timezone = 'UTC'; COPY ({query}) TO STDOUT (FORMAT csv, NULL '<null>')"], check=True, capture_output=True, text=True).stdout
    out = out.removeprefix("SET\n")
    return [tuple(None if v == "<null>" else v for v in row) for row in csv.reader(io.StringIO(out))]


def text(v):
    """A lake value as PostgreSQL writes it, so that the two are compared digit by digit."""
    if v is None:
        return None
    if isinstance(v, dt.datetime):
        v = v.astimezone(UTC) if v.tzinfo else v
        return v.strftime("%Y-%m-%d %H:%M:%S") + (f".{v.microsecond:06d}".rstrip("0") if v.microsecond else "")
    if isinstance(v, decimal.Decimal):
        return format(v, "f")
    return {True: "t", False: "f"}[v] if isinstance(v, bool) else str(v)


def same(what, lake, want, columns):
    got = [tuple(text(r[c]) for c in columns) for r in lake]
    a, b = set(got), set(want)
    check.expect(len(want) > 0, f"the source has {len(want):,} {what}")
    check.expect(len(got) == len(want) and len(a) == len(got), f"the lake has {len(got):,} {what}, {len(a):,} of them different; want {len(want):,}")
    return check.expect(a == b, f"{len(a & b):,} {what} are the source's in every column; {len(a - b):,} are not, and {len(b - a):,} are missing")


def said(line):
    with open(os.path.join(WORK, "said"), "w") as f:
        f.write(line)


WRONG = {
    "customer_id_notNull": "o.customer_id IS NULL",
    "status_inSet": "lower(o.status) NOT IN ('open', 'settled', 'cancelled')",
    "amount_not_negative": "o.amount < 0",
}
SETTLED = """orders o JOIN customers c ON c.id = o.customer_id
             WHERE lower(o.status) = 'settled' AND o.amount >= 0"""


def customers():
    rows = Lake().rows("customers")
    same("customers", rows, source("SELECT id, name, amount FROM customers"), ["id", "name", "amount"])
    clear = {e for (e,) in source("SELECT email FROM customers")}
    check.expect(not any(r["email"] in clear for r in rows), "no e-mail address is in the lake as it is at the source")


def orders():
    rows = Lake().rows("orders_settled")
    same("settled orders", rows, source(f"SELECT o.order_id, o.customer_id, o.order_date, lower(o.status), o.amount, o.discount, upper(c.name) FROM {SETTLED}"),  # nosec B608 -- constants
         ["order_id", "customer_id", "order_date", "status", "amount", "discount", "name"])
    clear = {e for (e,) in source("SELECT email FROM customers")}
    check.expect(not any(r["email"] in clear for r in rows), "no e-mail address is in the silver table as it is at the source")
    said(f"{len(rows):,} settled orders")


def rejected(run):
    rows = [r for r in Lake().rows("orders_rejected") if r["_dq_run_id"] == run]
    reasons = ", ".join(f"({w})" for w in WRONG.values())
    want = {int(i): {n for n, w in zip(WRONG, why) if w == "t"}
            for i, *why in source(f"SELECT o.order_id, {reasons} FROM orders o WHERE {' OR '.join(WRONG.values())}")}  # nosec B608 -- constants
    # A null is in no set, and not less than nothing: SQL says neither yes nor no, and so must the rule.
    for name in WRONG:
        n = sum(name in w for w in want.values())
        check.expect(n > 0, f"the source has {n:,} orders that break {name}")
    got = {r["order_id"]: {n for n in WRONG if n in r["_dq_failures"]} for r in rows}
    check.expect(len(rows) == len(want), f"{len(rows):,} orders were set aside, want {len(want):,}")
    check.expect(got == want, f"{sum(got.get(i) == w for i, w in want.items()):,} of {len(want):,} are the right ones, with the right reasons")
    said(f"{len(rows):,} wrong orders set aside, each with its reason")


def revenue():
    rows = Lake().rows("daily_revenue")
    same("lines of revenue", rows, source(f"""
        SELECT s.order_date, h.carrier, sum(s.amount), count(s.order_id), count(DISTINCT s.customer_id), max(s.amount),
               sum(s.discount), sum(h.weight_kg), max(h.shipped_at)
        FROM (SELECT o.* FROM {SETTLED}) s LEFT JOIN shipments h USING (order_id) GROUP BY 1, 2"""),  # nosec B608 -- constants
         ["order_date", "carrier", "revenue", "orders", "customers", "largest", "discounts", "weight_kg", "last_shipped"])
    said(f"{sum(r['revenue'] for r in rows):,} of revenue in {len(rows)} lines, right to the cent")


def history(last):
    """The register's history, made here one day at a time."""
    followed = ("segment", "city", "credit", "reviewed_on")
    columns = ("customer_id", *followed, "visits", "changed_at")
    done, current = [], {}
    for day in range(1, int(last) + 1):
        today = {r[0]: dict(zip(columns, r)) for r in source(f"SELECT {', '.join(columns)} FROM register WHERE day = {day}")}  # nosec B608 -- constants and an int
        for who in [w for w in current if w not in today]:
            done.append({**current.pop(who), "valid_to": f"2026-09-0{day} 12:00:00", "is_current": "f", "is_deleted": "t"})
        for who, row in today.items():
            if who in current:
                if all(current[who][c] == row[c] for c in followed):
                    continue
                done.append({**current.pop(who), "valid_to": row["changed_at"], "is_current": "f", "is_deleted": "f"})
            current[who] = row
    want = done + [{**r, "valid_to": None, "is_current": "t", "is_deleted": "f"} for r in current.values()]
    columns += ("valid_to", "is_current", "is_deleted")
    rows = Lake().rows("register_history")
    same("versions", rows, [tuple(r[c] for c in columns) for r in want], columns)
    back = sum(1 for r in rows if r["valid_to"] and r["valid_to"] <= r["changed_at"])
    check.expect(back == 0, f"{back} versions end before they start")
    said(f"{len(rows):,} versions of {len({r['customer_id'] for r in rows}):,} customers, {sum(r['is_deleted'] for r in rows):,} of them closed because the customer had left")


def snapshots():
    lk = Lake()
    return {t: lk.table("qual", t).get("current-snapshot-id") for t in TABLES}


def remember():
    now = snapshots()
    check.expect(all(now.values()), "the three tables are there")
    with open(os.path.join(WORK, "snapshots.json"), "w") as f:
        json.dump(now, f)


def unchanged():
    with open(os.path.join(WORK, "snapshots.json")) as f:
        check.expect(snapshots() == json.load(f), "the three tables are at the snapshot they were at")


if __name__ == "__main__":
    what = {"customers": customers, "orders": orders, "rejected": rejected, "revenue": revenue, "history": history,
            "remember": remember, "unchanged": unchanged}
    if len(sys.argv) < 2 or sys.argv[1] not in what:
        sys.exit(__doc__)
    what[sys.argv[1]](*sys.argv[2:])
    sys.exit(1 if check.FAILURES else 0)
