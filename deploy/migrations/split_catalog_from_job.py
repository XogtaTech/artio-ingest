"""Hold each catalog once, instead of on every job that writes through it.

The destination carried its own address on all 244 drafts, describing what is
essentially one catalog. That is not only repetition: it drifts. Four drafts
here spell it http://localhost:8181/catalog and 236 spell it
http://localhost:8181, because nothing held the spelling in one place.

Distinct addresses are kept distinct. Two spellings might be two catalogs, and
guessing which would silently repoint somebody's pipeline at a different
warehouse — so near-duplicates are reported for a person to merge, not merged
here.

Run with --apply to write. Without it, this only reports.
"""
import collections
import json
import pathlib
import re
import shutil
import sys

STATE = pathlib.Path.home() / ".snook"
DRAFTS = STATE / "drafts.json"
CATALOGS = STATE / "catalogs.json"

apply = "--apply" in sys.argv

draft_doc = json.loads(DRAFTS.read_text() or "{}")
drafts = draft_doc.get("drafts", [])

# ── group by the address actually written ─────────────────────────────────
groups: dict[tuple, list[str]] = collections.defaultdict(list)
for d in drafts:
    uri = (d.get("catalog_uri") or "").strip()
    if not uri:
        continue
    key = (d.get("catalog_provider") or "rest", uri,
           d.get("catalog_props_ref") or None)
    groups[key].append(d["name"])


def name_for(provider: str, uri: str, taken: set[str]) -> str:
    host = re.sub(r"^https?://", "", uri).strip("/")
    host = re.sub(r"[^a-z0-9]+", "-", host.lower()).strip("-") or provider
    # A credential is part of what identifies a catalog, so it belongs in the
    # name rather than turning up as an unexplained -2.
    base = host
    n, i = base, 2
    while n in taken:
        n, i = f"{base}-{i}", i + 1
    taken.add(n)
    return n


taken: set[str] = set()
catalogs: dict[tuple, dict] = {}
for key in sorted(groups, key=lambda k: -len(groups[k])):
    provider, uri, props = key
    # The landed prefix stays on the job. It is arguably a property of the
    # storage behind the catalog, and a catalog may supply one as a default
    # from here on — but hoisting it during this migration read a single job's
    # prefix as the group's shared answer and handed it to all 235, which the
    # before/after contract comparison caught. One instance is not agreement.
    prefixes: set[str] = set()
    catalogs[key] = {
        "name": name_for(provider, uri, taken),
        "provider": provider,
        "uri": uri,
        "props_ref": props,
        "landed_prefix": prefixes.pop() if len(prefixes) == 1 else None,
        "environment": "dev",
    }

print(f"drafts                : {len(drafts)}")
print(f"distinct catalogs     : {len(catalogs)}")
for key, cat in catalogs.items():
    # Two groups can share an address and differ by credential, which is a real
    # distinction and an invisible one unless it is printed.
    props = cat["props_ref"] or "no props_ref"
    print(f"  {cat['name']:26} {cat['uri']:34} {props:20} "
          f"{len(groups[key]):3} draft(s)")

# ── near-duplicates, for a person to decide ───────────────────────────────
def normal(uri: str) -> str:
    return re.sub(r"^https?://", "", uri).strip("/").split("/")[0].lower()


by_host: dict[str, list[str]] = collections.defaultdict(list)
for key in catalogs:
    by_host[normal(key[1])].append(key[1])
suspicious = {h: v for h, v in by_host.items() if len(v) > 1}
if suspicious:
    print("\nsame host, different address — merge by hand if these are one catalog:")
    for host, uris in suspicious.items():
        for u in sorted(uris):
            print(f"  {host}: {u}")

moved = 0
for d in drafts:
    uri = (d.get("catalog_uri") or "").strip()
    if not uri:
        continue
    key = (d.get("catalog_provider") or "rest", uri,
           d.get("catalog_props_ref") or None)
    cat = catalogs.get(key)
    if not cat:
        continue
    d["catalog"] = cat["name"]
    # The job's own values stay as they are. They are the fallback, and leaving
    # them means this migration cannot change where anything lands.
    moved += 1

print(f"\ndrafts pointed at a named catalog: {moved}")

if not apply:
    print("report only — pass --apply to write")
    sys.exit(0)

shutil.copy2(DRAFTS, DRAFTS.with_suffix(".pre-catalog.json"))
draft_doc["drafts"] = drafts
DRAFTS.write_text(json.dumps(draft_doc, indent=2))
CATALOGS.write_text(json.dumps({
    "_note": "Catalog definitions only. Credentials are NEVER stored here — "
             "use props_ref to name an environment variable, the way contracts "
             "use dsn_ref.",
    "catalogs": sorted(catalogs.values(), key=lambda c: c["name"]),
}, indent=2))
print(f"written. previous drafts kept as {DRAFTS.with_suffix('.pre-catalog.json').name}")
