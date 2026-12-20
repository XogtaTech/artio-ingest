"""Onboarding a whole schema: every table proposed, three things confirmed.

Authoring one pipeline at a time is right for the first table and wrong for the
two-hundredth. Most of what a contract says is either read from the source (its
columns and their types), set once for the platform (the catalog, the landing
prefix, the vault), or follows from three decisions about the table:

  classification   what each column holds and how it is protected
  keys             what identifies a row
  delta            which column says a row changed, if any

The first is proposed by the classifier over a sample, the second and third
from the source's own catalog (artio-extract -describe-keys) and the column
names and types. All three are proposals. Nothing here becomes a contract until
a person has confirmed the table, and the confirmation is recorded against the
session identity exactly as accepting columns on the Classify screen is.

From the keys and the delta the load follows, and is shown rather than asked:

  keys and delta      upsert, extracting only rows past the watermark
  keys, no delta      a full daily snapshot, one partition per business_date
  delta, no keys      append past the watermark: an insert-only log
  neither             a full daily snapshot

The reviewer can override it, but should rarely need to.
"""

from __future__ import annotations

import json
import os
import pathlib
import re
import tempfile
import threading
import uuid
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from typing import Callable

from . import licence

# ── proposals ────────────────────────────────────────────────────────────────

# Source types that hold a point in time. Matched on the source's own type name
# (`type`), not the Iceberg one: an Oracle DATE travels as a string, so its
# iceberg_type says nothing about what it is.
_TIME_TYPE = re.compile(
    r"^(timestamp|datetime|datetime2|datetimeoffset|smalldatetime|date|timestamptz|time stamp)",
    re.I)

# Named like the time a row last changed. These are what a watermark wants: a
# row updated yesterday carries yesterday, so an incremental read picks it up.
_CHANGED = re.compile(
    r"(updat|modif|chang|last_?(upd|mod|chg|touch)|lastmod|(upd|mod|chg)_?(ts|dt|date|time|on|at)$"
    r"|row_?ver|version_?(ts|time)|audit_?(ts|dt|time)|etl_?(upd|ts))", re.I)

# Named like the time a row was created. Good for a log nobody updates; wrong
# for a table whose rows change, because an update leaves it where it was.
_CREATED = re.compile(r"(creat|insert|ins_?(ts|dt|date)|added_?(on|at|ts)|entry_?(ts|dt|date))",
                      re.I)

# Score at or above which a candidate is proposed rather than only listed.
_PROPOSE = 3


def propose_keys(keys: dict | None, nullable: dict[str, bool]) -> dict:
    """The key a table's rows are identified by, and why that one.

    The catalog is trusted over anything inferred from data: a sample of two
    hundred rows in which a column happens to be distinct says nothing about the
    two-hundred-and-first. So a table with no declared key gets no proposed key,
    and is flagged, rather than one guessed from values.
    """
    if keys is None:
        return {"proposed": [], "basis": "unknown",
                "note": "The source's catalog could not be read for keys; say which columns identify a row.",
                "alternatives": []}
    pk = keys.get("primary_key") or []
    uniques = [u for u in (keys.get("unique") or []) if u]
    if pk:
        return {"proposed": list(pk), "basis": "primary key", "note": "",
                "alternatives": uniques}
    # A unique constraint over NOT NULL columns identifies a row as well as a
    # primary key does; one over a nullable column does not (many rows may share
    # a NULL), so it is offered, not proposed.
    for u in uniques:
        if all(not nullable.get(c, True) for c in u):
            return {"proposed": list(u), "basis": "unique constraint on not-null columns",
                    "note": "", "alternatives": [x for x in uniques if x != u]}
    if uniques:
        return {"proposed": [], "basis": "none",
                "note": "Only unique constraints over nullable columns: confirm one or name the key.",
                "alternatives": uniques}
    return {"proposed": [], "basis": "none",
            "note": "No primary key or unique constraint is declared.", "alternatives": []}


_ISO_TIME = re.compile(r"^\d{4}-\d{2}-\d{2}([ T]\d{2}:\d{2}(:\d{2}(\.\d+)?)?)?(Z|[+-]\d{2}:?\d{2})?$")


def _shape(v: str) -> str:
    """A value's form with its digits blanked: equal forms sort as their times."""
    return re.sub(r"\d", "9", v)


def iso_text_columns(rows: list[dict], fields: list[dict]) -> set[str]:
    """Text columns whose every sampled value is an ISO date or date-time.

    Plenty of systems keep a timestamp as text. In ISO form it sorts in time
    order, so it can bound an incremental read like a real timestamp can; in
    any other form ("03/12/2026") it cannot, and is left alone. Only the column
    names leave this function.
    """
    out = set()
    for f in fields:
        if _TIME_TYPE.match(str(f.get("type") or "").strip()):
            continue
        vals = [str(r.get(f["name"])).strip() for r in rows if r.get(f["name"]) not in (None, "")]
        # One form throughout: "2026-12-28 23:00" sorts before
        # "2026-12-28T01:00" as text, so mixed separators, precisions or zones
        # do not sort in time order even though each value is ISO.
        if vals and all(_ISO_TIME.match(v) for v in vals) and len({_shape(v) for v in vals}) == 1:
            out.add(f["name"])
    return out


def propose_delta(fields: list[dict], keys: dict | None, iso_text: set[str] | None = None) -> dict:
    """Candidates for the column that says a row is new or changed, best first.

    Only a column named like a last-changed time is proposed outright. A SQL
    Server rowversion is listed but not proposed: its value is binary, and a
    watermark is bound as text or a timestamp, so a run on it would fail. A created time or an increasing id is listed — it is the
    right answer for a log nobody updates, and the wrong one for anything else,
    and which a table is cannot be read from its schema.
    """
    nullable = column_nullability(fields, keys)
    rowversion = set((keys or {}).get("rowversion") or [])
    identity = set((keys or {}).get("identity") or [])
    out = []
    for f in fields:
        name, typ = f.get("name", ""), str(f.get("type") or "")
        as_text = name in (iso_text or set())
        timeish = bool(_TIME_TYPE.match(typ.strip())) or as_text
        if as_text:
            typ = f"{typ} holding ISO date-times (which sort in time order)"
        if name in rowversion:
            out.append({"column": name, "score": 0, "rowversion": True,
                        "basis": "rowversion: changes on every insert and update, but a binary "
                                 "watermark is not supported yet"})
        elif timeish and _CHANGED.search(name):
            out.append({"column": name, "score": 3 if as_text else 4,
                        "basis": f"a {typ} named like the time a row last changed"})
        elif timeish and _CREATED.search(name):
            out.append({"column": name, "score": 1,
                        "basis": f"a {typ} named like a creation time: new rows only, never updates"})
        elif name in identity:
            out.append({"column": name, "score": 1,
                        "basis": "an increasing identity: new rows only, never updates"})
        elif timeish:
            out.append({"column": name, "score": 0,
                        "basis": f"a {typ}: only right if rows arrive in its order and never change"})
        if out and out[-1]["column"] == name and nullable.get(name, True) and out[-1]["score"] >= 1:
            out[-1]["basis"] += " (nullable: a row with no value is never picked up)"
    out.sort(key=lambda c: (-c["score"], c["column"]))
    best = out[0] if out and out[0]["score"] >= _PROPOSE else None
    return {"proposed": best["column"] if best else None,
            "basis": best["basis"] if best else "none",
            "candidates": out}


def column_nullability(fields: list[dict], keys: dict | None) -> dict[str, bool]:
    """Whether each column may be NULL, from the catalog when it said.

    The schema's own flag is what the driver reports, and some drivers report
    every column as nullable — Postgres through artio-extract does — which made
    a NOT NULL updated_at look like a watermark that could miss rows.
    """
    if keys is not None and "not_null" in keys:
        nn = set(keys.get("not_null") or [])
        return {f["name"]: f["name"] not in nn for f in fields}
    return {f["name"]: bool(f.get("nullable", True)) for f in fields}


def propose_load(keys: list[str], delta: str | None) -> str:
    if keys and delta:
        return "upsert"
    if delta:
        return "append"
    return "snapshot"


def load_explained(mode: str, keys: list[str], delta: str | None) -> str:
    if mode == "upsert":
        return f"Rows past the last {delta} are merged on {', '.join(keys)}."
    if mode == "append":
        return f"Rows past the last {delta} are appended; nothing is updated in place."
    return "The whole table is read each business day into its own business_date partition."


def default_decisions(proposals: list[dict], key: list[str], subject_type: str,
                      licensed: bool = False) -> list[dict]:
    """The classifier's proposals as tokenization columns, unaccepted.

    Shaped as the Classify screen shapes them, so a table confirmed here and a
    table confirmed there produce the same contract. Encryption is per subject,
    and the subject is the row's key when it has exactly one column; otherwise
    the reviewer has to name it.
    """
    out = []
    for p in proposals:
        if not p.get("class"):
            continue
        mode = p.get("mode") or "none"
        # Without a licensed vault a card number cannot be vault-tokenized; the
        # Classify screen turns the proposal into FPE, and so does this. The
        # downgrade it amounts to still has to be acknowledged per column.
        if p["class"] == "pci" and mode == "vault-token" and not licensed:
            mode = "fpe"
        col = {"name": p["column"], "class": p["class"], "mode": mode,
               "classified_by": p.get("basis") or None}
        if mode == "fpe":
            col["tweak_scope"] = "column"
        elif mode == "pseudonymize":
            col["tweak_scope"] = "dataset"
        elif mode == "mask":
            col["mask_keep_last"] = 4
        elif mode == "encrypt":
            col.update(subject_column=key[0] if len(key) == 1 else "",
                       subject_type=subject_type, determinism="subject")
        out.append(col)
    return out


def attention(t: dict) -> list[str]:
    """What a person has to look at before this table can be confirmed."""
    out = []
    keys = t["decision"]["keys"]
    delta = t["decision"]["delta"]
    mode = t["decision"]["load_mode"]
    if t["keys"]["basis"] in ("unknown", "none") and not keys:
        out.append(t["keys"]["note"] or "No key: name one, or keep the full daily snapshot.")
    if mode == "upsert" and not keys:
        out.append("An upsert needs keys.")
    if mode in ("upsert", "append") and not delta:
        out.append(f"Load {mode} reads incrementally and needs a delta column.")
    if t["delta"]["proposed"] is None and any(c["score"] >= 1 for c in t["delta"]["candidates"]):
        out.append("A delta column is possible but not certain: confirm one or keep the snapshot.")
    out.extend(blocking(t))
    return list(dict.fromkeys(out))


# Protection that keeps equal values equal still merges and still compares in
# order for nothing; these are the modes that keep a key usable for a merge.
_KEY_SAFE = {"none", "fpe", "pseudonymize", "vault-token"}
_DOWNGRADE_FIELDS = ("downgraded_from", "downgrade_reason", "descoping",
                     "acknowledged_by", "acknowledged_at")


def blocking(t: dict) -> list[str]:
    """What stops a table being confirmed, as opposed to what to look at."""
    dec = t["decision"]
    out = []
    if dec["load_mode"] == "upsert" and not dec["keys"]:
        out.append("an upsert needs keys")
    if dec["load_mode"] in ("upsert", "append") and not dec["delta"]:
        out.append(f"load {dec['load_mode']} needs a delta column")
    cols = {c["name"]: c for c in dec["columns"]}
    if dec["delta"] and any(x.get("rowversion") and x["column"] == dec["delta"]
                            for x in (t.get("delta") or {}).get("candidates", [])):
        out.append(f"{dec['delta']} is a rowversion: its value is binary, and a watermark on "
                   f"it is not supported yet. Choose a last-changed time")
    if dec["delta"] and dec["load_mode"] in ("upsert", "append"):
        c = cols.get(dec["delta"])
        if c and c.get("mode") not in (None, "none"):
            out.append(f"{dec['delta']} is the delta column and is protected ({c['mode']}): "
                       f"the watermark compares its values, so leave it in the clear")
    for k in dec["keys"] if dec["load_mode"] == "upsert" else []:
        c = cols.get(k)
        if c and c.get("mode") not in _KEY_SAFE:
            out.append(f"{k} is a merge key and is protected by {c['mode']}, which does not "
                       f"keep equal values equal: use none, fpe or pseudonymize")
    for c in dec["columns"]:
        if c.get("mode") == "encrypt" and not c.get("subject_column"):
            out.append(f"{c['name']} needs a subject column")
        if c.get("mode") == "vault-token" and c["name"] in t.get("not_card_numbers", []):
            out.append(f"{c['name']} has sampled values that are not 13-19 bare digits "
                       f"(separators, or not a card number): the vault refuses them. Use fpe, "
                       f"or none if it is not a card number")
        if licence.needs_downgrade(c) and not licence.downgrade_complete(c):
            out.append(f"{c['name']} is PCI protected by FPE, which is not PCI-descoped: "
                       f"acknowledge the downgrade")
    return out


def acknowledge(t: dict, columns: list[str], who: str) -> None:
    """Stamp the §4.4 downgrade on these columns, in the confirmer's name."""
    for c in t["decision"]["columns"]:
        if c["name"] in columns:
            if not licence.needs_downgrade(c):
                raise ValueError(f"{c['name']} is {c.get('class')}/{c.get('mode')}; "
                                 f"only a pci column protected by fpe is a downgrade")
            c.update(downgraded_from=licence.DOWNGRADE_FROM,
                     downgrade_reason=licence.DOWNGRADE_REASON,
                     descoping=licence.DOWNGRADE_DESCOPING,
                     acknowledged_by=who,
                     acknowledged_at=datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
    t["attention"] = attention(t)


# ── the record ───────────────────────────────────────────────────────────────

@dataclass
class Onboarding:
    id: str
    connection: str
    schema: str
    regions: list[str]
    # Settings every generated contract shares. Set once, here, because they
    # are properties of the platform rather than of any one table.
    defaults: dict
    created_at: str
    created_by: str | None = None
    status: str = "proposing"          # proposing | ready | failed
    detail: str | None = None
    keys_available: bool = True
    tables: list[dict] = field(default_factory=list)

    def summary(self) -> dict:
        counts: dict[str, int] = {}
        for t in self.tables:
            counts[t["status"]] = counts.get(t["status"], 0) + 1
        return {"id": self.id, "connection": self.connection, "schema": self.schema,
                "status": self.status, "detail": self.detail, "created_at": self.created_at,
                "created_by": self.created_by, "tables": len(self.tables), "counts": counts}


def _now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


class OnboardingStore:
    """One JSON file per onboarding under the state directory.

    A review of two hundred tables takes more than one sitting, so it survives
    a restart. Like drafts, it holds a connection name and never a credential.
    """

    def __init__(self, root: pathlib.Path):
        self.root = root
        self._lock = threading.RLock()

    def _path(self, oid: str) -> pathlib.Path:
        if not re.fullmatch(r"[0-9a-f]{12}", oid):
            raise KeyError(oid)
        return self.root / f"{oid}.json"

    def put(self, ob: Onboarding) -> None:
        with self._lock:
            self.root.mkdir(parents=True, exist_ok=True)
            # nosemgrep: python.lang.security.audit.insecure-file-permissions.insecure-file-permissions -- false positive: sets 0700 (owner-only) on the onboarding records directory
            os.chmod(self.root, 0o700)
            fd, tmp = tempfile.mkstemp(dir=self.root, prefix=".ob-", suffix=".json")
            try:
                with os.fdopen(fd, "w") as f:
                    json.dump(asdict(ob), f, indent=1)
                os.chmod(tmp, 0o600)
                os.replace(tmp, self._path(ob.id))
            except BaseException:
                pathlib.Path(tmp).unlink(missing_ok=True)
                raise

    def get(self, oid: str) -> Onboarding | None:
        with self._lock:
            try:
                p = self._path(oid)
            except KeyError:
                return None
            if not p.is_file():
                return None
            return Onboarding(**json.loads(p.read_text()))

    def all(self) -> list[Onboarding]:
        with self._lock:
            if not self.root.is_dir():
                return []
            out = []
            for p in self.root.glob("*.json"):
                try:
                    out.append(Onboarding(**json.loads(p.read_text())))
                except (OSError, ValueError, TypeError):
                    continue
            return sorted(out, key=lambda o: o.created_at, reverse=True)

    def delete(self, oid: str) -> bool:
        with self._lock:
            try:
                p = self._path(oid)
            except KeyError:
                return False
            if not p.is_file():
                return False
            p.unlink()
            return True

    def update_table(self, oid: str, table: str, fn: Callable[[dict], None]) -> Onboarding | None:
        """Apply fn to one table's record under the lock and save."""
        with self._lock:
            ob = self.get(oid)
            if ob is None:
                return None
            for t in ob.tables:
                if t["table"] == table:
                    fn(t)
                    break
            else:
                raise KeyError(table)
            self.put(ob)
            return ob

    def update(self, oid: str, fn: Callable[[Onboarding], None]) -> Onboarding | None:
        """Apply fn to the whole record under the lock and save. Every change
        goes through here or update_table: a read in one call and a put in
        another would write back over a review saved in between."""
        with self._lock:
            ob = self.get(oid)
            if ob is None:
                return None
            fn(ob)
            self.put(ob)
            return ob

    def recover_interrupted(self) -> int:
        """Proposing runs in this process. At start, a record still proposing
        was left so by a restart, and nothing will ever finish it: say so,
        so it does not wait forever."""
        n = 0
        with self._lock:
            for ob in self.all():
                if ob.status != "proposing":
                    continue
                ob.status = "failed"
                ob.detail = ("Proposing was interrupted when the API restarted. The tables "
                             "already proposed can be reviewed; start again for the rest.")
                ob.tables = [failed_table(t["table"], ob.defaults, "interrupted by a restart of the API")
                             if t.get("status") == "proposing" else t for t in ob.tables]
                self.put(ob)
                n += 1
        return n


def new_id() -> str:
    return uuid.uuid4().hex[:12]


PREFIX = re.compile(r"[a-z0-9][a-z0-9-]*")


def draft_name(prefix: str, table: str) -> str:
    """kyc.customer_profile → <prefix>customer-profile: lower, hyphens, no schema.

    The name becomes a file name and an Orchestra job id, so the prefix is held
    to the same alphabet as the slug."""
    if prefix and not PREFIX.fullmatch(prefix):
        raise ValueError(f"name prefix {prefix!r}: lower-case letters, digits and hyphens only")
    base = table.rsplit(".", 1)[-1]
    slug = re.sub(r"[^a-z0-9]+", "-", base.lower()).strip("-")
    return f"{prefix}{slug}" if prefix else slug


def dest_table(namespace: str, table: str) -> str:
    base = re.sub(r"[^a-z0-9_]+", "_", table.rsplit(".", 1)[-1].lower()).strip("_")
    return f"{namespace}.{base}" if namespace else base


# ── one table ────────────────────────────────────────────────────────────────

_PAN = re.compile(r"^\d{13,19}$")


def not_card_numbers(rows: list[dict], columns: list[str]) -> list[str]:
    """Columns whose sampled values are not all bare card numbers.

    The vault tokenizes 13 to 19 digits and nothing else, and refuses the whole
    batch otherwise — after the extract has started. A card stored as
    "4111 1111 1111 1111" is a card number to a person and not to the vault,
    and the sample already shows which one this column holds. Only the column
    names are kept; the values never leave this function.
    """
    out = []
    for col in columns:
        vals = [str(r.get(col)).strip() for r in rows if r.get(col) not in (None, "")]
        if vals and not all(_PAN.match(v) for v in vals):
            out.append(col)
    return out


def propose_table(qualified: str, fields: list[dict], classification: list[dict],
                  keys: dict | None, defaults: dict, row_count: int,
                  warnings: list[str], licensed: bool = False,
                  rows: list[dict] | None = None) -> dict:
    k = propose_keys(keys, column_nullability(fields, keys))
    d = propose_delta(fields, keys, iso_text_columns(rows or [], fields))
    mode = propose_load(k["proposed"], d["proposed"])
    t = {
        "table": qualified,
        "name": draft_name(defaults.get("name_prefix", ""), qualified),
        "dest_table": dest_table(defaults.get("namespace", ""), qualified),
        "status": "proposed",
        "error": None,
        "fields": fields,
        "rows_sampled": row_count,
        "warnings": warnings,
        "classification": classification,
        "keys": k,
        "delta": d,
        "load": {"proposed": mode, "explained": load_explained(mode, k["proposed"], d["proposed"])},
        "decision": {
            "keys": list(k["proposed"]),
            "delta": d["proposed"],
            "load_mode": mode,
            "columns": default_decisions(classification, k["proposed"],
                                         defaults.get("subject_type") or "subject", licensed),
        },
        "confirmed_by": None, "confirmed_at": None, "confirmed_auth": None,
        "generated": None,
        # Columns the sample shows are not bare card numbers, so vault-token
        # would be refused for them at run time.
        "registered": None,
        "not_card_numbers": not_card_numbers(rows or [], [p["column"] for p in classification
                                                          if p.get("class") == "pci"]),
    }
    t["attention"] = attention(t)
    return t


def failed_table(qualified: str, defaults: dict, error: str) -> dict:
    return {"table": qualified, "name": draft_name(defaults.get("name_prefix", ""), qualified),
            "dest_table": dest_table(defaults.get("namespace", ""), qualified),
            "status": "failed", "error": error, "fields": [], "rows_sampled": 0,
            "warnings": [], "classification": [],
            "keys": {"proposed": [], "basis": "unknown", "note": "", "alternatives": []},
            "delta": {"proposed": None, "basis": "none", "candidates": []},
            "load": {"proposed": "snapshot", "explained": ""},
            "decision": {"keys": [], "delta": None, "load_mode": "snapshot", "columns": []},
            "confirmed_by": None, "confirmed_at": None, "confirmed_auth": None,
            "generated": None, "attention": [error]}


def apply_review(t: dict, keys: list[str], delta: str | None, load_mode: str | None,
                 columns: list[dict] | None) -> None:
    """A reviewer's edit. Any edit after a confirmation takes the confirmation
    away: what was confirmed is no longer what the table says."""
    names = {f["name"] for f in t["fields"]}
    bad = [c for c in keys if c not in names]
    if bad:
        raise ValueError(f"{t['table']}: no column {', '.join(bad)}")
    if delta and delta not in names:
        raise ValueError(f"{t['table']}: no column {delta}")
    dec = t["decision"]
    before = json.dumps(dec, sort_keys=True)
    dec["keys"] = list(keys)
    dec["delta"] = delta or None
    dec["load_mode"] = load_mode or propose_load(dec["keys"], dec["delta"])
    if dec["load_mode"] not in ("upsert", "append", "snapshot"):
        raise ValueError(f"load mode {dec['load_mode']!r}: upsert, append or snapshot")
    if columns is not None:
        for c in columns:
            if c.get("name") not in names:
                raise ValueError(f"{t['table']}: no column {c.get('name')}")
        stored = {c["name"]: dict(c) for c in dec["columns"]}
        columns = [dict(c) for c in columns]   # the caller's objects are not ours to edit
        for c in columns:
            # The acknowledgement is never the client's to state: whoever
            # sends a column could name anyone as having acknowledged it. It
            # is kept from the stored column, and only while the class and
            # mode it was given for are unchanged; acknowledge() is the only
            # way in, and it stamps the session's identity.
            for k in _DOWNGRADE_FIELDS:
                c.pop(k, None)
            was = stored.get(c["name"])
            if (was and licence.needs_downgrade(c)
                    and (was.get("class"), was.get("mode")) == (c.get("class"), c.get("mode"))):
                for k in _DOWNGRADE_FIELDS:
                    if k in was:
                        c[k] = was[k]
        dec["columns"] = columns
    # Encryption follows the key: a key named after the proposals were made is
    # the subject the encrypted columns were waiting for.
    if len(dec["keys"]) == 1:
        for c in dec["columns"]:
            if c.get("mode") == "encrypt" and not c.get("subject_column"):
                c["subject_column"] = dec["keys"][0]
    t["load"]["explained"] = load_explained(dec["load_mode"], dec["keys"], dec["delta"])
    if json.dumps(dec, sort_keys=True) != before and t["status"] in ("confirmed", "generated"):
        t["status"] = "proposed"
        t["confirmed_by"] = t["confirmed_at"] = t["confirmed_auth"] = None
    t["attention"] = attention(t)


def draft_fields(t: dict, defaults: dict, connection: str) -> dict:
    """The draft a confirmed table becomes, in DraftIn's shape."""
    dec = t["decision"]
    mode = dec["load_mode"]
    base = t["dest_table"].rsplit(".", 1)[-1]
    d = {
        "name": t["name"],
        "connection": connection,
        "description": (f"{t['table']} from {connection}, onboarded with its schema. "
                        f"{t['load']['explained']}"),
        "flow": "direct-ingest",
        "fields": t["fields"],
        "source_table": t["table"],
        "catalog": defaults.get("catalog") or None,
        "dest_format": "iceberg",
        "dest_table": t["dest_table"],
        "create_if_absent": True,
        "schema_evolution": "add",
        "vault": defaults.get("vault") or "vault-prod",
        "tokenization_columns": dec["columns"],
        "load_mode": mode,
        "load_keys": dec["keys"] if mode == "upsert" else [],
        "watermark_column": dec["delta"] if mode in ("upsert", "append") else None,
        "added_columns": [],
        "partition_by": None,
    }
    if defaults.get("landed_prefix"):
        d["landed_prefix"] = defaults["landed_prefix"].rstrip("/") + f"/{base}/"
    if mode == "snapshot":
        # One partition per business day, the day named by the control file
        # or the run, as every snapshot in the demo is.
        d["added_columns"] = [{"name": "business_date", "type": "date",
                               "value": "${run.business_date}"}]
        d["partition_by"] = "business_date"
    return d
