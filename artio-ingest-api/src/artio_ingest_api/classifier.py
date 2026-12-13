"""Column classification: propose, never decide.

Two bases, run independently and reported separately:

  values  Presidio over a bounded sample of the column's data
  names   the column identifier matched against a column-name dictionary

Neither is sufficient. Values miss a column whose dev data is masked; names
never find a card pasted into a free-text `notes` field. Their *disagreement* is
the most useful thing this module produces, and it is preserved rather than
averaged away.

Everything returned is a proposal. See ui-integration-design.md §4.3: true
classification requires a subject-matter or business expert who knows what the
column holds and what depends on it. This module sees shapes.

The name signal used to be built only from Presidio recognisers' context words,
filtered for uniqueness. Those words were written to raise confidence in a value
match ("phone" near a number), not to read schemas, and on a real schema they
matched almost nothing: first_name, dob and member_id all came back empty, and
the August scale run's 45.7% recall was largely the value signal working alone.
NAME_RULES below is a dictionary written for column names, with the context
words kept as corroboration (see Classifier.classify_name). Its recall is
measured on held-out naming conventions it was not written against:
deploy/scale/artifacts/CLASSIFIER-RECALL-2026-12.md.
"""

from __future__ import annotations

import collections
import re
from dataclasses import dataclass, field

from presidio_analyzer import AnalyzerEngine
from presidio_analyzer import predefined_recognizers as pr
from presidio_analyzer.nlp_engine import NlpEngineProvider

from .regions import ENTITY_CLASS, recognizers_for

_DIGIT_RUN = re.compile(r"^\d[\d\s\-]*\d$")

# Words naming an identifier's *shape* rather than its meaning. Every schema is
# full of them, and among mapped entities only the phone recogniser lists
# "number" — so without this, every *_number column matches PHONE_NUMBER.
_STRUCTURAL = {"number", "num", "no", "code", "id", "ident", "ref", "value",
               "field", "col", "column", "data", "info", "type", "key"}

# Below this share of sampled values, a value-based match in a short structured
# column is noise (a surname that happens to be a city, a code that happens to
# be a phone number), not the column's content.
MIN_VALUE_HIT_RATE = 0.3

# A column is free text when its values average at least this many words. Free
# text that occasionally contains something sensitive is a DLP problem, not a
# column of sensitive values: tokenizing it destroys the text on every row to
# cover a few. This used to be inferred from a low hit rate, which also caught
# short structured columns where the recogniser is merely weak — FIRST_NAME,
# upper case, found PERSON in 42% of rows and was discarded as "free text".
FREE_TEXT_MIN_WORDS = 5.0


# ── the column-name dictionary ────────────────────────────────────────────
#
# Each rule maps a column name to one of the entity labels in ENTITY_CLASS.
# Names are tokenised first (snake_case, kebab-case, camelCase, PascalCase,
# letter/digit boundaries) so CUST-FNAME, custFName and cust_fname all read as
# the same tokens. A rule matches on:
#
#   tokens    any one of these words appears as a whole token
#   seqs      these words appear as consecutive tokens
#   squashed  this string appears in the name with every separator removed,
#             for compounds a schema writes without separators (dateofbirth)
#
# Short abbreviations (sin, pan, tel, dx) are token-only: as substrings they are
# inside business, company, hotel.

_NAME = ("name", "nm", "nme")
_NUMBERISH = ("number", "no", "num", "nbr", "nr", "id")

# Qualifiers that make a *_name column the name of a thing rather than a person.
_THING = {"merchant", "company", "business", "org", "organization", "organisation",
          "vendor", "supplier", "store", "shop", "branch", "bank", "product", "drug",
          "medication", "plan", "payer", "insurer", "carrier", "facility", "clinic",
          "hospital", "location", "site", "city", "street", "country", "state",
          "region", "file", "table", "column", "field", "schema", "host", "server",
          "device", "app", "application", "brand", "item", "service", "program",
          "campaign", "department", "dept", "team", "project", "event", "course",
          "network", "terminal", "atm", "specialty", "test", "lab", "document",
          "report", "job", "role", "title", "category", "group", "unit", "account",
          "model", "package", "queue", "topic", "bucket", "database", "db", "pipeline",
          "task", "step", "rule", "policy", "payment", "method", "currency"}

# Suffixes that make a column *about* a thing rather than the thing: the type of
# a note, the date of a diagnosis, the key of an allergy row.
_ABOUT = {"id", "key", "type", "typ", "dt", "date", "ts", "time", "timestamp",
          "flag", "status", "stat", "count", "cnt", "seq", "ind", "indicator",
          "version", "ver", "len", "length", "fmt", "format"}


@dataclass(frozen=True)
class NameRule:
    entity: str
    tokens: frozenset = frozenset()
    seqs: tuple = ()
    squashed: tuple = ()
    # When set, the rule only fires if the last token is not one of these.
    not_last: frozenset = frozenset()
    # When set, the rule only fires if no token is one of these.
    not_with: frozenset = frozenset()
    # The rule also fires when the last of two or more tokens is one of these.
    last: frozenset = frozenset()


def _seq(*parts):
    return tuple(parts)


def _name_seqs(*qualifiers):
    return tuple((q, n) for q in qualifiers for n in _NAME)


# In priority order: when several rules match, the first is the proposal and
# all are reported.
NAME_RULES: tuple[NameRule, ...] = (
    NameRule("CREDIT_CARD",
             tokens=frozenset({"pan", "cardnumber", "cardno", "cardnum", "ccnum",
                               "ccnumber", "creditcard"}),
             seqs=tuple(("card", n) for n in _NUMBERISH if n != "id")
             + tuple(("cc", n) for n in _NUMBERISH if n != "id")
             + (("credit", "card"),),
             squashed=("cardnumber", "creditcardnumber")),
    NameRule("NATIONAL_ID",
             tokens=frozenset({"ssn", "sin", "nino", "nin", "passport", "ssnum"}),
             seqs=(("social", "security"), ("social", "insurance"),
                   ("national", "insurance"), ("national", "id"), ("soc", "sec")),
             squashed=("socialsecurity", "socialinsurance", "nationalinsurance",
                       "passportnumber")),
    NameRule("IBAN_CODE", tokens=frozenset({"iban"})),
    NameRule("BANK_ACCOUNT",
             tokens=frozenset({"accountnumber", "acctno", "acctnum", "accountno"}),
             seqs=tuple((a, n) for a in ("account", "acct", "acc") for n in _NUMBERISH
                        if n != "id"),
             squashed=("accountnumber",),
             # payee_account, BankAcct: a column named for an account is its number
             last=frozenset({"account", "acct"})),
    NameRule("EMAIL_ADDRESS",
             tokens=frozenset({"email", "emailaddress", "emailaddr"}),
             seqs=(("e", "mail"),),
             squashed=("emailaddress",),
             not_with=frozenset({"server", "host", "template", "campaign", "stop",
                                 "code", "flag", "opt", "optin", "sent", "status"})),
    NameRule("PHONE_NUMBER",
             tokens=frozenset({"phone", "tel", "telephone", "mobile", "cell", "fax",
                               "phn", "cellphone", "phonenumber", "phoneno",
                               "mobilephone", "telno"}),
             squashed=("phonenumber", "telephone", "mobilenumber", "cellphone"),
             not_with=frozenset({"type", "carrier", "model", "os", "app", "flag",
                                 "verified", "count"})),
    NameRule("DATE_OF_BIRTH",
             tokens=frozenset({"dob", "birth", "birthdate", "birthday", "brth",
                               "bdate", "dateofbirth", "bday", "born"}),
             squashed=("dateofbirth", "birthdate", "birthdt"),
             not_with=frozenset({"place", "country", "city", "state", "weight",
                                 "order", "name", "nm"})),
    NameRule("PERSONAL_ID",
             tokens=frozenset({"mrn", "memberid", "subscriberid", "policyno",
                               "policynumber", "policynum"}),
             seqs=(("medical", "record"),)
             + tuple(("member", n) for n in _NUMBERISH)
             + tuple(("subscriber", n) for n in _NUMBERISH)
             + tuple(("policy", n) for n in _NUMBERISH if n != "id"),
             squashed=("medicalrecordnumber", "memberid", "subscriberid",
                       "policynumber")),
    NameRule("PERSON",
             tokens=frozenset({"fname", "lname", "mname", "firstname", "lastname",
                               "middlename", "givenname", "familyname", "surname",
                               "forename", "fullname", "maidenname", "nickname"}),
             seqs=_name_seqs("first", "given", "fore", "middle", "last", "family",
                             "sur", "full", "maiden", "nick", "preferred", "display",
                             "legal", "birth"),
             squashed=("firstname", "lastname", "givenname", "familyname",
                       "surname", "fullname", "middlename")),
    NameRule("LOCATION",
             tokens=frozenset({"addr", "address", "street", "streetaddress",
                               "addressline", "addr1", "addr2"}),
             seqs=(("address", "line"), ("addr", "line"), ("addr", "ln")),
             squashed=("streetaddress", "addressline", "homeaddress",
                       "mailingaddress"),
             not_with=frozenset({"email", "ip", "mac", "web", "url", "memory", "mem",
                                 "ipv4", "ipv6", "wallet", "btc", "eth", "bus"}),
             not_last=frozenset(_ABOUT)),
    NameRule("HEALTH_DATA",
             tokens=frozenset({"diagnosis", "diagnoses", "dx", "icd", "icd9", "icd10",
                               "complaint", "symptom", "symptoms", "allergy",
                               "allergies", "allergen", "substance", "reaction",
                               "medication", "medications", "meds"}),
             seqs=(("reason", "for", "visit"), ("visit", "reason"),
                   ("reason", "visit"), ("admit", "reason"), ("admission", "reason"),
                   ("referral", "reason"), ("chief", "complaint"),
                   ("clinical", "note"), ("clinical", "notes"),
                   ("progress", "note"), ("progress", "notes")),
             squashed=("reasonforvisit", "chiefcomplaint", "clinicalnote",
                       "diagnosiscode"),
             not_last=frozenset(_ABOUT)),
    NameRule("FREE_TEXT",
             tokens=frozenset({"note", "notes", "comment", "comments", "remark",
                               "remarks", "memo", "narrative"}),
             not_last=frozenset(_ABOUT)),
)

# A generic *_name column, with a qualifier that is not a thing (cust_name,
# manager_name, PTNT-NM) or none at all (name), is a person's name.
_PERSON_FALLBACK = "PERSON"

# Identifiers that look personal by shape and are not, by this deployment's
# reading. An NPI is a US provider's published registry number: ten digits,
# so the phone recogniser fires on it, but it identifies a professional acting
# as one, is public by design (NPPES), and protecting it protects nothing. The
# scale schemas label it not personal. A column named for one is not proposed
# on a shape-only value match; the reviewer sees why in the note.
NOT_PERSONAL = {"npi": "an NPI, a provider's published registry number"}

# What a value match means for each name label: a value entity in the set agrees
# with the name. The identifier labels agree with any identifier-shaped entity:
# a member number that happens to pass a driving-licence pattern is still the
# name's member number.
_IDENTIFIERS = {e for e, (cls, mode) in ENTITY_CLASS.items()
                if cls == "pii" and mode == "fpe"} - {"EMAIL_ADDRESS"}
COMPATIBLE: dict[str, set[str]] = {
    "NATIONAL_ID": _IDENTIFIERS,
    "PERSONAL_ID": _IDENTIFIERS,
    "BANK_ACCOUNT": {"US_BANK_NUMBER", "IBAN_CODE", "ABA_ROUTING_NUMBER"} | _IDENTIFIERS,
    "DATE_OF_BIRTH": {"DATE_TIME"},
    # Free text about a person may contain anything; finding it agrees.
    "HEALTH_DATA": set(ENTITY_CLASS),
    "FREE_TEXT": set(ENTITY_CLASS),
}
# Name labels whose columns are text about a person rather than a value of one.
_TEXT_LABELS = {"HEALTH_DATA", "FREE_TEXT"}

_CAMEL_1 = re.compile(r"([a-z0-9])([A-Z])")
_CAMEL_2 = re.compile(r"([A-Z]+)([A-Z][a-z])")
_ALNUM = re.compile(r"([a-zA-Z])(\d)|(\d)([a-zA-Z])")


def tokenize(column: str) -> list[str]:
    """CUST-FNAME, custFName, cust_fname, InsuredDOB, ADDR-LN1 → word tokens."""
    s = _CAMEL_2.sub(r"\1 \2", column)
    s = _CAMEL_1.sub(r"\1 \2", s)
    s = _ALNUM.sub(lambda m: f"{m.group(1) or m.group(3)} {m.group(2) or m.group(4)}", s)
    return [t for t in re.split(r"[^a-z0-9]+", s.lower()) if t]


def _has_seq(tokens: list[str], seq: tuple) -> bool:
    n = len(seq)
    return any(tuple(tokens[i:i + n]) == seq for i in range(len(tokens) - n + 1))


def name_labels(column: str) -> list[str]:
    """Every NAME_RULES label the column name matches, in priority order."""
    tokens = tokenize(column)
    if not tokens:
        return []
    squashed = "".join(tokens)
    tokset = set(tokens)
    out: list[str] = []
    for rule in NAME_RULES:
        if rule.not_last and tokens[-1] in rule.not_last:
            continue
        if rule.not_with and tokset & rule.not_with:
            continue
        if (tokset & rule.tokens
                or (len(tokens) > 1 and tokens[-1] in rule.last)
                or any(_has_seq(tokens, s) for s in rule.seqs)
                or any(sq in squashed for sq in rule.squashed)):
            if rule.entity not in out:
                out.append(rule.entity)
    if "EMAIL_ADDRESS" in out and "LOCATION" in out:
        out.remove("LOCATION")          # email_addr is not a postal address
    if not out and tokens[-1] in _NAME and not tokset & _THING:
        out.append(_PERSON_FALLBACK)
    return out


def not_personal(column: str) -> str | None:
    tokens = set(tokenize(column))
    for word, why in NOT_PERSONAL.items():
        if word in tokens:
            return why
    return None


def _mean_words(values: list[str]) -> float:
    vs = [v for v in values if v]
    return sum(len(v.split()) for v in vs) / len(vs) if vs else 0.0


@dataclass
class ColumnProposal:
    column: str
    entity: str | None = None
    data_class: str | None = None
    mode: str | None = None
    basis: str = "none"              # values | names | both | none
    hit_rate: float = 0.0
    mean_score: float = 0.0
    name_entities: list[str] = field(default_factory=list)
    agreement: str = "none"          # agree | disagree | values-only | names-only | none
    free_text: bool = False
    note: str = ""

    def to_dict(self) -> dict:
        return {
            "column": self.column, "entity": self.entity,
            "class": self.data_class, "mode": self.mode, "basis": self.basis,
            "hit_rate": round(self.hit_rate, 4), "mean_score": round(self.mean_score, 4),
            "name_entities": self.name_entities, "agreement": self.agreement,
            "free_text": self.free_text, "note": self.note,
        }


_HEALTH_NOTE = ("Health information about a person: a special category (GDPR "
                "Art. 9; PHI under HIPAA). Proposed as personal data carried in the "
                "clear; whether it needs protection is the data owner's call.")
_TEXT_NOTE = ("Free text about a person. It can hold anything, so it is proposed as "
              "personal data carried in the clear; consider a DLP rule for what gets "
              "pasted into it. Confirm with the field owner.")


class Classifier:
    def __init__(self, regions: list[str], model: str = "en_core_web_lg"):
        self.regions = [r.upper() for r in regions]
        provider = NlpEngineProvider(nlp_configuration={
            "nlp_engine_name": "spacy",
            "models": [{"lang_code": "en", "model_name": model}],
        })
        self.analyzer = AnalyzerEngine(nlp_engine=provider.create_engine(),
                                       supported_languages=["en"])
        self.registered: list[str] = []
        for name in recognizers_for(self.regions):
            cls = getattr(pr, name, None)
            if cls is None:
                continue
            try:
                self.analyzer.registry.add_recognizer(cls())
                self.registered.append(name)
            except Exception:
                continue
        self.terms = self._name_vocabulary()

    def _name_vocabulary(self) -> dict[str, set[str]]:
        """Presidio's recogniser context words, per entity.

        Kept as corroboration of a value match, not as a name signal on their
        own: they were written to raise confidence in a match ("phone" near a
        number), and alone they over-fire — "payer" made payer_name an ITIN,
        "debit" makes debit_status a bank account.
        """
        terms: dict[str, set[str]] = collections.defaultdict(set)
        for rec in self.analyzer.registry.recognizers:
            for entity in getattr(rec, "supported_entities", []) or []:
                if entity not in ENTITY_CLASS:
                    continue
                for word in getattr(rec, "context", None) or []:
                    w = str(word).strip().lower()
                    if len(w) >= 3:
                        terms[entity].add(w)

        for entity in terms:
            terms[entity] -= _STRUCTURAL

        # A term several recognisers share does not discriminate between them.
        owners = collections.Counter(w for words in terms.values() for w in words)
        for entity in terms:
            terms[entity] = {w for w in terms[entity] if owners[w] == 1}
        return terms

    def context_entities(self, column: str) -> list[str]:
        """Entities whose Presidio context words appear as a token of the name."""
        tokens = set(tokenize(column))
        squashed = "".join(tokenize(column))
        hits = []
        for entity, words in getattr(self, "terms", {}).items():
            for w in words:
                ws = re.sub(r"[^a-z0-9]", "", w)
                if w in tokens or (" " in w and ws and ws in squashed):
                    hits.append(entity)
                    break
        return sorted(hits)

    def classify_name(self, column: str) -> list[str]:
        """The name signal: dictionary labels, in priority order."""
        return name_labels(column)

    def _shapes(self, value: str):
        """The same number scores 0.85 spaced and 0.40 bare. Databases store it
        bare, so the punctuated form is offered as well. Upper-case text (the
        mainframe's, and many a warehouse's) defeats the NER model, which reads
        capitalisation, so its title-cased form is offered too."""
        yield value
        if _DIGIT_RUN.match(value) and " " not in value:
            d = re.sub(r"\D", "", value)
            if len(d) == 9:
                yield f"{d[0:3]} {d[3:6]} {d[6:9]}"
        if value.isupper() and any(c.isalpha() for c in value) and "@" not in value:
            yield value.title()

    def classify_column(self, column: str, values: list[str],
                        threshold: float = 0.4) -> ColumnProposal:
        p = ColumnProposal(column=column)
        names = self.classify_name(column)
        # DATE_TIME is everywhere — every timestamp column — so a date is only
        # personal data when the name says whose birth it is.
        wanted = set(ENTITY_CLASS) | ({"DATE_TIME"} if "DATE_OF_BIRTH" in names else set())

        hits: collections.Counter = collections.Counter()
        scores: dict[str, list[float]] = collections.defaultdict(list)
        cleaned = [(raw or "").strip() for raw in values]
        considered = 0
        for v in cleaned:
            if not v:
                continue
            considered += 1
            best = None
            for shape in self._shapes(v):
                for r in self.analyzer.analyze(text=shape, language="en", context=[column]):
                    if r.entity_type not in wanted or r.score < threshold:
                        continue
                    if best is None or r.score > best.score:
                        best = r
            if best is not None:
                hits[best.entity_type] += 1
                scores[best.entity_type].append(best.score)

        long_text = _mean_words(cleaned) >= FREE_TEXT_MIN_WORDS
        if hits and considered:
            entity, n = hits.most_common(1)[0]
            rate = n / considered
            # In a structured column a rare match is noise; in free text a rare
            # match is the finding.
            if long_text or rate >= MIN_VALUE_HIT_RATE or entity in names:
                p.entity = entity
                # free_text keeps its old meaning downstream (dq.py, the UI):
                # long text in which something sensitive was found.
                p.free_text = long_text
                p.hit_rate = rate
                p.mean_score = sum(scores[entity]) / len(scores[entity])

        # Presidio's context words corroborate a value match; they do not
        # propose a class on their own.
        if p.entity and p.entity in self.context_entities(column) and p.entity not in names:
            names = names + [p.entity]
        p.name_entities = names

        agrees = bool(p.entity) and any(
            p.entity == n or p.entity in COMPATIBLE.get(n, ()) for n in names)
        if p.entity and names:
            p.basis = "both"
            p.agreement = "agree" if agrees else "disagree"
        elif p.entity:
            p.basis = "values"
            p.agreement = "values-only"
        elif names:
            p.basis = "names"
            p.agreement = "names-only"

        if p.free_text and not names:
            p.note = ("Occasional sensitive values in free text — propose a DLP "
                      "rule, not tokenization. Confirm with the field owner.")
            return p

        why_not = not_personal(column)
        if why_not and p.entity and not names:
            p.agreement = "disagree"
            p.note = (f"Values look like {p.entity}, but the name says {why_not}, "
                      f"which is not proposed as personal data. A person has to "
                      f"decide.")
            return p

        if p.agreement == "disagree":
            p.note = (f"Values look like {p.entity}, the name suggests "
                      f"{', '.join(names)}. A person has to decide.")

        name_choice = names[0] if names else None
        if p.entity and p.entity in ENTITY_CLASS and not (
                name_choice in _TEXT_LABELS and agrees):
            chosen = p.entity
        else:
            # DATE_TIME under a birth-like name, or text whose name says what it
            # is: the name's label carries the class.
            chosen = name_choice if (agrees or not p.entity) else p.entity
        if chosen not in ENTITY_CLASS:
            return p
        p.data_class, p.mode = ENTITY_CLASS[chosen]

        if chosen == "HEALTH_DATA":
            p.note = _HEALTH_NOTE
        elif chosen == "FREE_TEXT":
            p.note = _TEXT_NOTE
        elif p.agreement == "names-only":
            p.note = ("Values classify clean but the name says otherwise — the case "
                      "masked or synthetic dev data produces. Trust the name until "
                      "someone confirms.")
        return p

    def classify_table(self, rows: list[dict], threshold: float = 0.4) -> list[ColumnProposal]:
        if not rows:
            return []
        return [self.classify_column(col, [r.get(col, "") for r in rows], threshold)
                for col in rows[0].keys()]
