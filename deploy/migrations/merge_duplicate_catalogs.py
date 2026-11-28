"""Fold catalogs that are the same catalog into one record.

The split left one record per distinct (provider, address, props_ref) because
guessing which spellings meant the same endpoint could have repointed somebody's
pipeline at a different warehouse. With the addresses actually tested, the answer
is no longer a guess:

    http://localhost:8181           200   the catalog answers
    http://localhost:8181/catalog   400   the catalog rejects it

So the `/catalog` spelling is a typo, and the four pipelines carrying it would
have failed at run time. Merging is a repair, not tidying.

Two things this deliberately does not do.

It does not carry props_ref onto the merged record. Five drafts declared
env:CATALOG_PROPS and the other 235 said nothing; ResolveRef treats an unset
variable as a fatal error, so hoisting it would break every pipeline that never
asked for it the moment they ran. Each draft keeps its own reference, so nobody
gains or loses a credential.

It does not touch a catalog that is merely unreachable. https://catalog.local
does not resolve, but it is an unfilled placeholder rather than a misspelling of
a working endpoint, and quietly repointing that pipeline at a live catalog is a
decision for a person.

Run with --apply to write. Without it, this only reports.
"""
import collections
import json
import pathlib
import shutil
import sys

STATE = pathlib.Path.home() / ".artio"
DRAFTS = STATE / "drafts.json"
CATALOGS = STATE / "catalogs.json"

# The address that answered, and the spellings of it that did not.
CANONICAL = "http://localhost:8181"
ALIASES = {"http://localhost:8181", "http://localhost:8181/catalog"}
MERGED_NAME = "localhost-8181"

apply = "--apply" in sys.argv

cat_doc = json.loads(CATALOGS.read_text() or "{}")
draft_doc = json.loads(DRAFTS.read_text() or "{}")
catalogs = cat_doc.get("catalogs", [])
drafts = draft_doc.get("drafts", [])

merging = [c for c in catalogs if c.get("uri") in ALIASES]
keeping = [c for c in catalogs if c.get("uri") not in ALIASES]

print(f"merging {len(merging)} record(s) into {MERGED_NAME} -> {CANONICAL}")
for c in merging:
    print(f"  {c['name']:24} {c['uri']:32} props={c.get('props_ref') or '—'}")
if keeping:
    print(f"left alone ({len(keeping)}):")
    for c in keeping:
        print(f"  {c['name']:24} {c['uri']:32} not a spelling of the above")

merged = {
    "name": MERGED_NAME,
    "provider": "rest",
    "uri": CANONICAL,
    # See the module docstring: hoisting this would make every pipeline that
    # never declared it fail on an unset variable.
    "props_ref": None,
    "landed_prefix": None,
    "environment": "dev",
}

old_names = {c["name"] for c in merging}
repointed = readdressed = 0
for d in drafts:
    if d.get("catalog") in old_names:
        d["catalog"] = MERGED_NAME
        repointed += 1
    # The address now comes from the catalog. Clearing the job's own copy is
    # what actually merges them — leaving it would keep 240 copies of a value
    # that is supposed to live in one place, and keep the four broken ones
    # broken.
    if d.get("catalog_uri") in ALIASES:
        if d.get("catalog_uri") != CANONICAL:
            readdressed += 1
        d["catalog_uri"] = None
        d["catalog_provider"] = None

print(f"\ndrafts repointed at the merged catalog : {repointed}")
print(f"drafts whose address was wrong and is fixed: {readdressed}")

if not apply:
    print("report only — pass --apply to write")
    sys.exit(0)

shutil.copy2(CATALOGS, CATALOGS.with_suffix(".pre-merge.json"))
shutil.copy2(DRAFTS, DRAFTS.with_suffix(".pre-merge.json"))
cat_doc["catalogs"] = sorted([merged] + keeping, key=lambda c: c["name"])
draft_doc["drafts"] = drafts
CATALOGS.write_text(json.dumps(cat_doc, indent=2))
DRAFTS.write_text(json.dumps(draft_doc, indent=2))
print("written. previous state kept as *.pre-merge.json")
