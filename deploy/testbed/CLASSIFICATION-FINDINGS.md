# Classification findings from the test bed

## Part 1 — untuned baseline

> **Read this first.** Everything a classifier produces is a *proposal*. True
> classification requires vetting by a subject-matter or business expert who
> knows what the column holds and what depends on it. The numbers below say how
> good the *helper* is; they say nothing about whether a given proposal is
> right. See `classify.py`'s header and `ui-integration-design.md` §4.3.


Measured 2026-08-12 against `deploy/testbed/data/customers.csv`, 200 rows,
`presidio-analyzer` **2.2.364** with `en_core_web_sm`, column name passed as
`context`. These change the U3 estimate in `ui-integration-design.md`, so they
are written down rather than remembered.

## What the classifier actually returns

| column | hit rate | top entity | reading |
|---|---|---|---|
| `card_number` | 100% | `CREDIT_CARD` (1.00) | **Works perfectly.** Luhn-checked, unambiguous. |
| `email` | 100% | `EMAIL_ADDRESS` (1.00) | Works. |
| `phone` | 100% | `PHONE_NUMBER` (0.75) | Works, lower confidence. |
| `notes` | **6%** | `CREDIT_CARD` (1.00) | **The DLP case.** PANs hidden in free text, found. |
| `sin` | 100% | `DATE_TIME` (0.85) | **Miss.** See below. |
| `customer_id` | 100% | `DATE_TIME` (0.85) | False positive. A bare integer. |
| `updated_ts` | 100% | `DATE_TIME` (0.85) | Correct but uninteresting. |
| `first_name` / `last_name` | ~70% | `ORGANIZATION` (0.85) | False positive: single ALL-CAPS tokens. |
| `branch_code` | 12% | `ORGANIZATION` (0.85) | Noise. |

## 1. CA_SIN is not available by default — correcting an earlier claim

An earlier note in this estate said Presidio "ships `CA_SIN` built in,
Luhn-validated, with EN/FR context". That was taken from documentation and is
**wrong for the default configuration**:

```
default AnalyzerEngine  ->  23 entities, country-specific ones are US only
                            CA_SIN supported: False
predefined classes      ->  86, including CaSinRecognizer
```

`CaSinRecognizer` exists but Presidio does not load it by default — country
recognizers load per configured region, and the default region is US. It has to
be registered explicitly:

```python
from presidio_analyzer.predefined_recognizers import CaSinRecognizer
analyzer.registry.add_recognizer(CaSinRecognizer())   # CA_SIN supported: True
```

**Consequence for U3:** the classifier must explicitly register the recognizers
for the regions it serves. Relying on the default registry silently omits every
Canadian entity — the primary jurisdiction — and the failure is invisible,
because a column that returns nothing looks the same as a column with nothing in
it.

## 2. Formatting moves confidence by more than 2x

With `CaSinRecognizer` registered:

| value | score |
|---|---|
| `193 456 787` (spaced) | **0.85** |
| `193456787` (bare) | **0.40** |

Same number, same recogniser. A source that stores SINs unformatted gets less
than half the confidence of one that stores them spaced — and database and
mainframe columns overwhelmingly store them bare.

**Consequence for U3:** a single confidence threshold applied across sources will
behave differently depending on how each source happens to punctuate. Either
normalise candidate values before analysis, or set thresholds per entity with
this in mind. A threshold of 0.5 chosen from the spaced case would silently miss
every bare SIN column.

## 3. The `sin` column here is deliberately unclassifiable

The generator emits SINs in the **reserved leading-8 range**, which Canada does
not assign, so `CaSinRecognizer` correctly refuses them. Value-based
classification finds nothing.

That is the point. It reproduces exactly what `ui-integration-design.md` §5.2
warns about — a dev environment whose values classify clean while the column is
genuinely sensitive — and it is the case worth being able to demonstrate. The
`names` basis (§4.5) is what catches it, and this column is how you prove the
backstop works rather than asserting it.

Generating assignable-range SINs would make the column light up, at the cost of
emitting numbers that collide with real ones: roughly 40 million of the 10^8
Luhn-valid values are issued. Not a trade worth making for a fixture.

## 4. False positives are common and mostly harmless — but not free

`customer_id`, an integer primary key, classifies as `DATE_TIME` at 0.85 on every
row. `first_name` and `last_name` classify as `ORGANIZATION` about 70% of the
time, because they are single ALL-CAPS tokens and `en_core_web_sm` is a small
model.

Neither would cause a wrong tokenization decision — nothing maps `DATE_TIME` or
`ORGANIZATION` to a mode — but they will fill the review screen with rows a human
has to dismiss. §4.3's "let the reviewer remove proposals rather than hunt for
missing ones" is the right instinct, and this is the cost of it: budget for the
noise, and consider only surfacing entities that map to a class.

A larger spaCy model would reduce the name false positives. The design already
assumes one; `en_core_web_sm` was used here because it is small, and the numbers
above are therefore a **floor**, not the achievable quality.

## What this validates

The two-basis design in §4.5 is not belt-and-braces. On this data:

- **values alone** find `card_number`, `email`, `phone`, and the PANs hiding in
  `notes` — but miss `sin` entirely.
- **names alone** would find `sin`, `card_number`, `phone`, `email` — but never
  the PAN inside a free-text `notes` column, because nothing about the name
  "notes" suggests it.

Neither basis is sufficient. Running both, and surfacing the disagreements, is
what covers the data — which is what §4.5 argued from first principles and what
this measures.


---

## Part 2 — tuned results

`classify.py`, `en_core_web_lg`, 6 regional recognisers registered, entities
filtered to those that map to a mode, multi-shape value analysis, name basis
harvested from Presidio's own context lists.

| column | by value | by name | reading |
|---|---|---|---|
| `customer_id` | – | – | |
| `first_name` | – | – | |
| `last_name` | – | – | |
| `card_number` | `CREDIT_CARD` 1.00 @100% | `CREDIT_CARD` | agree |
| `sin` | `AU_TFN` 1.00 @10% | `CA_SIN` | **DISAGREE — review** |
| `phone` | `PHONE_NUMBER` 0.75 @100% | `PHONE_NUMBER` | agree |
| `email` | `EMAIL_ADDRESS` 1.00 @100% | `EMAIL_ADDRESS` | agree |
| `branch_code` | – | – | |
| `notes` | `CREDIT_CARD` 1.00 @6% | – | **FREE TEXT — DLP rule, not tokenization** |
| `updated_ts` | – | – | |

Against the untuned baseline: **every false positive is gone.** `customer_id`,
`first_name`, `last_name`, `branch_code` and `updated_ts` produced confident
noise before (`DATE_TIME`, `ORGANIZATION`) and are now silent — because entities
that map to no tokenization mode are discarded before a human sees them.

## What made the difference

1. **Register regional recognisers.** Default is US-only. Six added.
2. **Drop unmapped entities.** `DATE_TIME` on an integer key is not actionable;
   putting it on a review screen only trains people to dismiss things.
3. **Analyse more than one shape.** Bare 9-digit runs are re-offered spaced,
   recovering the 0.85-vs-0.40 gap on sources that store digits unpunctuated.
4. **Harvest the name vocabulary from Presidio**, not a hand-written list, so
   both bases look for the same things and upstream maintains them.
5. **Drop non-discriminating terms.** Two filters: words shared by several
   recognisers, and *structural* words that name an identifier's shape rather
   than its meaning — `number`, `code`, `id`, `ref`. Without the second,
   `card_number` matched `PHONE_NUMBER` as readily as `CREDIT_CARD`, because
   among mapped entities only the phone recogniser lists "number".

## Two findings that came out of tuning

**Registering more regions buys coverage and cross-jurisdiction collisions.**
`AU_TFN` now fires on 10% of the reserved-range Canadian SINs — both are
nine-digit checksummed identifiers, so they are genuinely hard to tell apart from
the value alone. Register the jurisdictions actually served rather than
everything available, and expect the name basis to arbitrate. Here it does
exactly that: the column reads **DISAGREE — review**, which is the correct
outcome and the one a human should see.

**A low hit rate means free text, not a sensitive column.** `notes` carries a PAN
in 6% of rows. The naive reading is "tokenize it". That is wrong — it destroys
the text on every row to cover a few, and it treats a *process* failure as a
schema property. The tool now separates these: below 50% hit rate with no
supporting name signal, it proposes a **DLP rule** and says to confirm with the
field owner.

That distinction is the clearest illustration of why expert review is required.
Both readings are defensible from the data; only one is right; and the data does
not say which.
