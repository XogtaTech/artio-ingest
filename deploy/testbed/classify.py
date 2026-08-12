#!/usr/bin/env python3
"""Column classification prototype — the U3 classifier, tuned.

    python3 deploy/testbed/classify.py deploy/testbed/data/customers.csv

╔══════════════════════════════════════════════════════════════════════════╗
║  THIS IS A HELPER, NOT AN ANSWER.                                        ║
║                                                                          ║
║  Everything below produces *proposals*. A proposal is a starting point    ║
║  for a conversation with someone who knows the data — a subject-matter    ║
║  or business expert who can say what a column actually holds, what it is  ║
║  used for downstream, and what the organisation is obliged to do with it. ║
║                                                                          ║
║  No classifier can know that. It sees shapes. It does not know that       ║
║  ACCT_REF holds card numbers for one line of business and loyalty IDs     ║
║  for another, that a column named NOTES is where the call centre pastes   ║
║  whatever it likes, or that a field is contractually restricted for       ║
║  reasons that have nothing to do with its format.                         ║
║                                                                          ║
║  Accepting these proposals without that review produces a contract that   ║
║  looks authoritative and is merely plausible — which is worse than an     ║
║  obviously empty one, because nobody goes back to check it.               ║
╚══════════════════════════════════════════════════════════════════════════╝

What "tuned" means here, measured rather than assumed — see
CLASSIFICATION-FINDINGS.md for the untuned baseline:

  1. Regional recognisers are registered explicitly. Presidio's default
     registry is US-only; CA_SIN is absent unless asked for, and a missing
     recogniser is invisible because an empty result looks like a clean column.
  2. Entities that map to no tokenization mode are dropped. DATE_TIME on an
     integer primary key is noise that fills a review screen.
  3. Values are analysed in more than one shape. The same SIN scores 0.85
     spaced and 0.40 bare; taking the best of the shapes recovers the loss on
     sources that store digits unpunctuated.
  4. The column name is scored independently, from Presidio's own recogniser
     context lists rather than a hand-written dictionary.
  5. Both bases are reported, and so is their disagreement — which is the
     signal, not the noise.
"""

import argparse
import collections
import csv
import json
import pathlib
import re
import sys

try:
    from presidio_analyzer import AnalyzerEngine
    from presidio_analyzer.nlp_engine import NlpEngineProvider
    from presidio_analyzer import predefined_recognizers as pr
except ImportError:
    sys.exit("needs presidio-analyzer: pip install presidio-analyzer")


# Entity -> (class, mode). Anything absent is not actionable and is discarded
# before it reaches a human. This table is the product's opinion and belongs
# under review like any other policy.
ENTITY_CLASS = {
    "CREDIT_CARD":     ("pci", "vault-token"),
    "CA_SIN":          ("pii", "fpe"),
    "US_SSN":          ("pii", "fpe"),
    "IBAN_CODE":       ("pii", "fpe"),
    "US_BANK_NUMBER":  ("pii", "fpe"),
    "PHONE_NUMBER":    ("pii", "fpe"),
    "EMAIL_ADDRESS":   ("pii", "fpe"),
    "US_ITIN":         ("pii", "fpe"),
    "US_PASSPORT":     ("pii", "fpe"),
    "UK_NINO":         ("pii", "fpe"),
    "AU_TFN":          ("pii", "fpe"),
    "IN_AADHAAR":      ("pii", "fpe"),
    "IN_PAN":          ("pii", "fpe"),
}

# Regional recognisers to register beyond the default US set. Extend per the
# jurisdictions actually served; each one absent is a silent miss.
REGIONAL = ["CaSinRecognizer", "UkNinoRecognizer", "AuTfnRecognizer",
            "InAadhaarRecognizer", "InPanRecognizer", "SgFinRecognizer"]

DIGITS = re.compile(r"^\d[\d\s\-]*\d$")


def build_analyzer(model: str):
    provider = NlpEngineProvider(nlp_configuration={
        "nlp_engine_name": "spacy",
        "models": [{"lang_code": "en", "model_name": model}],
    })
    analyzer = AnalyzerEngine(nlp_engine=provider.create_engine(),
                              supported_languages=["en"])
    added = []
    for name in REGIONAL:
        cls = getattr(pr, name, None)
        if cls is None:
            continue
        try:
            analyzer.registry.add_recognizer(cls())
            added.append(name)
        except Exception:
            pass
    return analyzer, added


def name_terms(analyzer):
    """Harvest each recogniser's context words — the name-basis vocabulary.

    Taken from Presidio rather than hand-written: the lists are maintained
    upstream, are multilingual where the recogniser is, and stay consistent with
    what the value-based side is looking for.
    """
    terms = collections.defaultdict(set)
    for rec in analyzer.registry.recognizers:
        for entity in getattr(rec, "supported_entities", []) or []:
            if entity not in ENTITY_CLASS:
                continue
            for word in getattr(rec, "context", None) or []:
                w = str(word).strip().lower()
                if len(w) >= 3:
                    terms[entity].add(w)
    # A term shared by several recognisers does not discriminate between them.
    # "number" sits in the context list of nearly everything, so without this a
    # column called card_number matches PHONE_NUMBER as readily as CREDIT_CARD.
    # Dropping shared terms is data-driven — no stoplist to maintain.
    # Structural words name the *shape* of an identifier, not its meaning, and
    # every schema is full of them. "number" survives the shared-term filter
    # below because among mapped entities only PhoneRecognizer lists it — which
    # would make every *_number column look like a phone.
    STRUCTURAL = {"number", "num", "no", "code", "id", "ident", "ref", "value",
                  "field", "col", "column", "data", "info", "type", "key"}
    for entity in terms:
        terms[entity] -= STRUCTURAL

    owners = collections.Counter()
    for words in terms.values():
        for w in words:
            owners[w] += 1
    for entity in terms:
        terms[entity] = {w for w in terms[entity] if owners[w] == 1}

    # A small site overlay for conventions upstream will not know. This is the
    # part that belongs to the deployment, not to Presidio.
    terms["CREDIT_CARD"].update({"card", "cardnum", "pan", "ccnum", "cc"})
    terms["CA_SIN"].update({"sin", "sinno", "socialinsurance"})
    return terms


def classify_name(column: str, terms) -> list:
    """Match a column identifier against the harvested vocabulary.

    Context boosting cannot do this: it raises the score of an existing
    value-based hit, and a column with no rows produces no hit to raise. So the
    same words are used here as a standalone matcher.
    """
    tokens = set(re.split(r"[^a-z0-9]+", column.lower())) - {""}
    squashed = re.sub(r"[^a-z0-9]", "", column.lower())
    out = []
    for entity, words in terms.items():
        for w in words:
            ws = w.replace(" ", "")
            if w in tokens or (len(ws) >= 4 and ws in squashed):
                out.append(entity)
                break
    return out


def value_shapes(value: str):
    """Yield the shapes worth analysing.

    A bare digit run scores far lower than a punctuated one for the same number,
    and databases store them bare. Offering the spaced form as well recovers
    that, at the cost of one extra analyse call on numeric-looking values.
    """
    yield value
    if DIGITS.match(value) and " " not in value:
        digits = re.sub(r"\D", "", value)
        if len(digits) == 9:
            yield f"{digits[0:3]} {digits[3:6]} {digits[6:9]}"


def classify_column(analyzer, column: str, values: list, threshold: float):
    hits = collections.Counter()
    scores = collections.defaultdict(list)
    for v in values:
        v = (v or "").strip()
        if not v:
            continue
        best = None
        for shape in value_shapes(v):
            for r in analyzer.analyze(text=shape, language="en", context=[column]):
                if r.entity_type not in ENTITY_CLASS:
                    continue  # not actionable; do not put it in front of a human
                if r.score < threshold:
                    continue
                if best is None or r.score > best.score:
                    best = r
        if best is not None:
            hits[best.entity_type] += 1
            scores[best.entity_type].append(best.score)
    return hits, scores


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("csv", type=pathlib.Path)
    ap.add_argument("--rows", type=int, default=200)
    ap.add_argument("--model", default="en_core_web_lg")
    ap.add_argument("--threshold", type=float, default=0.4)
    ap.add_argument("--json", action="store_true", help="emit contract-shaped proposals")
    args = ap.parse_args()

    analyzer, added = build_analyzer(args.model)
    terms = name_terms(analyzer)

    rows = list(csv.DictReader(args.csv.open()))[: args.rows]
    if not rows:
        sys.exit("no rows")
    columns = list(rows[0].keys())

    results = []
    for col in columns:
        values = [r[col] for r in rows]
        hits, scores = classify_column(analyzer, col, values, args.threshold)
        by_value = None
        if hits:
            ent, n = hits.most_common(1)[0]
            by_value = {"entity": ent, "hit_rate": n / len(values),
                        "mean_score": sum(scores[ent]) / len(scores[ent])}
        by_name = classify_name(col, terms)

        # A low hit rate means the sensitive values are *occasional* — a free-text
        # column somebody occasionally pastes a card into, not a column of cards.
        # Tokenizing it would be wrong: it destroys the text for every row to
        # cover a few, and it treats a process failure as a schema property. The
        # answer there is the DLP scan and a conversation with whoever owns the
        # field. Proposing tokenization here is the single most likely way this
        # tool produces a confidently wrong contract.
        free_text = bool(by_value) and by_value["hit_rate"] < 0.5
        results.append({"column": col, "by_value": by_value,
                        "by_name": by_name, "free_text": free_text})

    if args.json:
        proposals = []
        dlp = []
        for r in results:
            if r["free_text"] and not r["by_name"]:
                dlp.append({"name": r["column"],
                            "finding": f"{r['by_value']['entity']} in "
                                       f"{100*r['by_value']['hit_rate']:.0f}% of sampled rows",
                            "suggestion": "DLP scan, not tokenization — occasional "
                                          "sensitive values in free text. Confirm with "
                                          "the field owner."})
                continue
            entity = (r["by_value"] or {}).get("entity") or (r["by_name"][0] if r["by_name"] else None)
            if not entity:
                continue
            klass, mode = ENTITY_CLASS[entity]
            basis = "both" if (r["by_value"] and r["by_name"]) else ("sample" if r["by_value"] else "names")
            p = {"name": r["column"], "class": klass, "mode": mode, "classified_by": basis}
            if mode == "fpe":
                p["tweak_scope"] = "column"
            proposals.append(p)
        print(json.dumps({"_review_required":
                          "PROPOSALS ONLY — must be vetted by a subject-matter or "
                          "business expert before use. See classify.py header.",
                          "columns": proposals,
                          "needs_dlp_not_tokenization": dlp}, indent=2))
        return 0

    print(f"model={args.model}  regional recognisers registered: {len(added)}")
    print(f"rows={len(rows)}  threshold={args.threshold}\n")
    print(f"{'column':<14} {'by value':<28} {'by name':<14} reading")
    print("-" * 88)

    for r in results:
        v = r["by_value"]
        vtxt = f"{v['entity']} {v['mean_score']:.2f} @{100*v['hit_rate']:.0f}%" if v else "-"
        ntxt = ",".join(r["by_name"]) or "-"
        if r["free_text"] and not r["by_name"]:
            reading = "FREE TEXT — DLP rule, not tokenization"
        elif v and r["by_name"]:
            reading = "agree" if v["entity"] in r["by_name"] else "DISAGREE — review"
        elif v:
            reading = "values only — name gives no hint"
        elif r["by_name"]:
            reading = "NAME ONLY — values look clean, column is not"
        else:
            reading = ""
        print(f"{r['column']:<14} {vtxt:<28} {ntxt:<14} {reading}")

    print()
    print("Proposals only. Vet with someone who knows the data before accepting.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
