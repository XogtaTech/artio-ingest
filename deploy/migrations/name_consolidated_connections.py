"""Give the consolidated connections database-shaped names.

Keeping an existing name made the migration traceable, but the name it kept was
one of eighteen chosen per table — so the whole DB2 database ended up called
db2-allergy-src. The credential's variable name is the one thing that actually
identifies the database, so the name comes from that.
"""
import json
import pathlib
import re
import shutil
import sys

STATE = pathlib.Path.home() / ".artio"
CONNS = STATE / "connections.json"
DRAFTS = STATE / "drafts.json"
apply = "--apply" in sys.argv

conn_doc = json.loads(CONNS.read_text())
draft_doc = json.loads(DRAFTS.read_text())
conns = conn_doc["connections"]
drafts = draft_doc["drafts"]


# Only the ones that were consolidated need a new name. A connection that
# always described a database — crm-dev — already has a name someone chose for
# it, and replacing that with one derived from an environment variable makes it
# worse, not clearer.
pre = json.loads((STATE / "connections.pre-split.json").read_text())
was_table_scoped = set()
by_group: dict[tuple, list[str]] = {}
for c in pre["connections"]:
    key = (c.get("kind"), c.get("dsn_env"), c.get("environment", "dev"))
    by_group.setdefault(key, []).append(c["name"])
for key, names in by_group.items():
    if len(names) > 1:
        was_table_scoped.add(sorted(names)[0])


def nice(c: dict) -> str:
    env = (c.get("dsn_env") or "").lower()
    # SCALE_DSN_PG -> scale-pg. The variable is what names the database.
    env = re.sub(r"_dsn_?", "-", env).strip("-_")
    name = re.sub(r"[^a-z0-9]+", "-", env).strip("-")
    return name or c["kind"]


taken: set[str] = {c["name"] for c in conns if c["name"] not in was_table_scoped}
rename: dict[str, str] = {}
for c in conns:
    if c["name"] not in was_table_scoped:
        continue
    want = nice(c)
    n, base = want, want
    i = 2
    while n in taken:
        n, i = f"{base}-{i}", i + 1
    taken.add(n)
    if n != c["name"]:
        rename[c["name"]] = n

for old, new in sorted(rename.items()):
    print(f"  {old:20} -> {new}")
if not rename:
    print("  nothing to rename")

moved = 0
for c in conns:
    if c["name"] in rename:
        c["name"] = rename[c["name"]]
for d in drafts:
    if d.get("connection") in rename:
        d["connection"] = rename[d["connection"]]
        moved += 1
print(f"\n{len(rename)} connections renamed, {moved} drafts repointed")

if not apply:
    print("report only — pass --apply to write")
    sys.exit(0)

shutil.copy2(CONNS, CONNS.with_suffix(".pre-rename.json"))
shutil.copy2(DRAFTS, DRAFTS.with_suffix(".pre-rename.json"))
conn_doc["connections"] = sorted(conns, key=lambda c: c["name"])
draft_doc["drafts"] = drafts
CONNS.write_text(json.dumps(conn_doc, indent=2))
DRAFTS.write_text(json.dumps(draft_doc, indent=2))
print("written")
