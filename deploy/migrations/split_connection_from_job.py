"""Fold each connection's table or path into the jobs that use it.

The connection was answering two questions at once. This moves the second one —
which table, which file — onto the job, leaving the connection holding only what
is shared and secret. Nothing about any pipeline changes: the same contract
comes out, from a value stored somewhere more sensible.

Run with --apply to write. Without it, this only reports.
"""
import collections
import json
import pathlib
import shutil
import sys

STATE = pathlib.Path.home() / ".snook"
CONNS = STATE / "connections.json"
DRAFTS = STATE / "drafts.json"

DATABASE_KINDS = {"postgres", "mysql", "mariadb", "sqlserver", "oracle",
                  "db2", "sybase", "sqlite"}
COPYBOOK_KINDS = {"copybook", "fixed"}

apply = "--apply" in sys.argv


def fill(d: dict, key: str, value) -> bool:
    """Set a value the job does not already have.

    Not setdefault: these keys are present and empty on every draft, because
    the draft model carries them now. "Absent" and "empty" are the same
    intention here, and only one of them is what setdefault tests.
    """
    if value and not d.get(key):
        d[key] = value
        return True
    return False

# Both files are {"_note": ..., "<key>": [...]}. The note explains that
# credentials are never stored here, and is worth keeping.
conn_doc = json.loads(CONNS.read_text() or "{}")
draft_doc = json.loads(DRAFTS.read_text() or "{}")
conns = {c["name"]: c for c in conn_doc.get("connections", [])}
drafts = {d["name"]: d for d in draft_doc.get("drafts", [])}

# ── which connections are really the same database ────────────────────────
# Same engine, same credential, same environment is the same database. The
# name is what differed, once per table.
groups: dict[tuple, list[str]] = collections.defaultdict(list)
for name, c in conns.items():
    if c.get("kind") in DATABASE_KINDS:
        groups[(c.get("kind"), c.get("dsn_env"), c.get("environment", "dev"))].append(name)

canonical: dict[str, str] = {}
for key, names in groups.items():
    # Keep an existing name rather than inventing one: a name someone chose is
    # traceable, and a generated one is not.
    keep = sorted(names)[0]
    for n in names:
        canonical[n] = keep

file_conns = {n for n, c in conns.items() if c.get("kind") not in DATABASE_KINDS}

# ── move each job's source onto the job ───────────────────────────────────
moved_table = moved_path = repointed = 0
for name, d in drafts.items():
    cname = d.get("connection")
    if not cname or cname not in conns:
        continue
    c = conns[cname]
    kind = c.get("kind")

    # The job records what it reads, if it does not already say so itself.
    fill(d, "source_format", kind)

    if kind in DATABASE_KINDS:
        moved_table += fill(d, "source_table", c.get("table"))
        fill(d, "source_query", c.get("query"))
        if canonical.get(cname) and canonical[cname] != cname:
            d["connection"] = canonical[cname]
            repointed += 1
    else:
        moved_path += fill(d, "source_path", c.get("path"))
        if kind in COPYBOOK_KINDS:
            fill(d, "copybook", c.get("copybook"))
            fill(d, "code_page", c.get("code_page") or "cp037")
            fill(d, "encoding", c.get("encoding") or "ebcdic")
        # A file needs no connection, and keeping one would leave a record
        # that has to be maintained and means nothing.
        d["connection"] = None

# ── the connections that remain ───────────────────────────────────────────
kept = {}
for name, c in conns.items():
    if name in file_conns:
        continue
    if canonical.get(name) != name:
        continue
    slim = {k: v for k, v in c.items()
            if k in ("name", "kind", "environment", "dsn_env")}
    kept[name] = slim

print(f"connections   {len(conns):4} -> {len(kept):3}")
print(f"  databases   {len(conns) - len(file_conns):4} -> {len(kept):3}"
      f"   ({len(groups)} distinct databases)")
print(f"  files       {len(file_conns):4} -> {0:3}   (a file needs no connection)")
print(f"drafts        {len(drafts):4}")
print(f"  tables folded into the job : {moved_table}")
print(f"  paths folded into the job  : {moved_path}")
print(f"  repointed to a shared one  : {repointed}")

if not apply:
    print("\nreport only — pass --apply to write")
    sys.exit(0)

stamp = "pre-split"
shutil.copy2(CONNS, CONNS.with_suffix(f".{stamp}.json"))
shutil.copy2(DRAFTS, DRAFTS.with_suffix(f".{stamp}.json"))
conn_doc["connections"] = [kept[n] for n in sorted(kept)]
draft_doc["drafts"] = [drafts[n] for n in sorted(drafts)]
CONNS.write_text(json.dumps(conn_doc, indent=2))
DRAFTS.write_text(json.dumps(draft_doc, indent=2))
print(f"\nwritten. previous state kept as *.{stamp}.json")
