"""Column classification: propose, never decide.

Two bases, run independently and reported separately:

  values  Presidio over a bounded sample of the column's data
  names   the column identifier matched against recogniser vocabulary

Neither is sufficient. Values miss a column whose dev data is masked; names
never find a card pasted into a free-text `notes` field. Their *disagreement* is
the most useful thing this module produces, and it is preserved rather than
averaged away.

Everything returned is a proposal. See ui-integration-design.md §4.3: true
classification requires a subject-matter or business expert who knows what the
column holds and what depends on it. This module sees shapes.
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

# Conventions upstream cannot know. This belongs to the deployment.
_SITE_OVERLAY = {
    "CREDIT_CARD": {"card", "cardnum", "pan", "ccnum", "cc"},
    "CA_SIN": {"sin", "sinno", "socialinsurance"},
}

# Below this hit rate a column is free text that occasionally contains something
# sensitive, not a column of sensitive values. Tokenizing it destroys the text on
# every row to cover a few, and treats a process failure as a schema property.
FREE_TEXT_MAX_HIT_RATE = 0.5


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

        for entity, extra in _SITE_OVERLAY.items():
            terms[entity].update(extra)
        return terms

    def classify_name(self, column: str) -> list[str]:
        tokens = set(re.split(r"[^a-z0-9]+", column.lower())) - {""}
        squashed = re.sub(r"[^a-z0-9]", "", column.lower())
        hits = []
        for entity, words in self.terms.items():
            for w in words:
                ws = w.replace(" ", "")
                if w in tokens or (len(ws) >= 4 and ws in squashed):
                    hits.append(entity)
                    break
        return sorted(hits)

    def _shapes(self, value: str):
        """The same number scores 0.85 spaced and 0.40 bare. Databases store it
        bare, so the punctuated form is offered as well."""
        yield value
        if _DIGIT_RUN.match(value) and " " not in value:
            d = re.sub(r"\D", "", value)
            if len(d) == 9:
                yield f"{d[0:3]} {d[3:6]} {d[6:9]}"

    def classify_column(self, column: str, values: list[str],
                        threshold: float = 0.4) -> ColumnProposal:
        hits: collections.Counter = collections.Counter()
        scores: dict[str, list[float]] = collections.defaultdict(list)
        considered = 0

        for raw in values:
            v = (raw or "").strip()
            if not v:
                continue
            considered += 1
            best = None
            for shape in self._shapes(v):
                for r in self.analyzer.analyze(text=shape, language="en", context=[column]):
                    if r.entity_type not in ENTITY_CLASS or r.score < threshold:
                        continue
                    if best is None or r.score > best.score:
                        best = r
            if best is not None:
                hits[best.entity_type] += 1
                scores[best.entity_type].append(best.score)

        p = ColumnProposal(column=column)
        p.name_entities = self.classify_name(column)

        if hits and considered:
            entity, n = hits.most_common(1)[0]
            p.entity = entity
            p.hit_rate = n / considered
            p.mean_score = sum(scores[entity]) / len(scores[entity])
            p.free_text = p.hit_rate < FREE_TEXT_MAX_HIT_RATE

        if p.entity and p.name_entities:
            p.basis = "both"
            p.agreement = "agree" if p.entity in p.name_entities else "disagree"
        elif p.entity:
            p.basis = "values"
            p.agreement = "values-only"
        elif p.name_entities:
            p.basis = "names"
            p.agreement = "names-only"

        if p.free_text and not p.name_entities:
            p.note = ("Occasional sensitive values in free text — propose a DLP rule, "
                      "not tokenization. Confirm with the field owner.")
            p.data_class = p.mode = None
            return p

        if p.agreement == "disagree":
            p.note = (f"Values look like {p.entity}, the name suggests "
                      f"{', '.join(p.name_entities)}. A person has to decide.")

        chosen = p.entity or (p.name_entities[0] if p.name_entities else None)
        if chosen:
            p.data_class, p.mode = ENTITY_CLASS[chosen]
            if p.agreement == "names-only":
                p.note = ("Values classify clean but the name says otherwise — the case "
                          "masked or synthetic dev data produces. Trust the name until "
                          "someone confirms.")
        return p

    def classify_table(self, rows: list[dict], threshold: float = 0.4) -> list[ColumnProposal]:
        if not rows:
            return []
        return [self.classify_column(col, [r.get(col, "") for r in rows], threshold)
                for col in rows[0].keys()]
