# snook-ui + snook-api — contract authoring

The dev-phase authoring UI: classify columns, review every proposal, emit the
contract's tokenization block.

**Dev-phase only.** `ui-integration-design.md` §0.1 is explicit — this never runs
in the execution phase. It authors a contract, writes it to git, and stops.
Production runs are invoked by Airflow with no UI in the loop, and the run path
stays pure Go with no Python near it.

## Running it

Two processes. The API loads a spaCy model, so first start is slow.

```
# 1. API
cd snook-api
pip install -r requirements.txt
python -m spacy download en_core_web_lg
PYTHONPATH=src uvicorn snook_api.app:app --port 8081

# 2. UI
cd snook-ui
npm install
npm run dev
```

Vite proxies `/v1` to the API, so the browser stays on one origin and CORS is not
part of the local loop. **Vite will move to 5174/5175 if 5173 is taken** — read
the port it prints rather than assuming. If the API is not on 8081, change the
proxy target in `vite.config.ts`.

## The screen, in order

**1 · Jurisdictions.** The highest-impact control, and it has no safe default.
Presidio ships US-only, so leaving it alone means no `CA_SIN` — and a missing
recogniser is invisible, because a column that returns nothing looks exactly like
a column with nothing in it. Selecting everything is not safer either:
`AU_TFN` matches Canadian SINs, both being nine-digit checksummed identifiers,
measured at 10% of rows on the test bed. The number on each chip is how many of
that region's entities map to a tokenization mode — a region showing `0` can be
selected and will detect nothing this platform acts on.

Region choice demonstrably changes the answer. On the same `sin` column:

| regions | recognisers | verdict |
|---|---|---|
| none | 12 | `ABA_ROUTING_NUMBER` |
| CA | 13 | `ABA_ROUTING_NUMBER` |
| CA + AU | 17 | `AU_TFN` |

All three disagree with the column *name*, so all three correctly read
**disagree — review**. That is the design working: no configuration made the
value-based answer right, and the name basis is what flags it for a human.

**2 · Source.** A registered connection, not pasted text. The sample is
**fetched from the source and decoded the way the pipeline will decode it**:

| kind | how it is read | why it matters |
|---|---|---|
| `postgres` | its own driver, `LIMIT` applied *in the database* | pulling the table and slicing in Python would drag the whole corpus across the wire, cardholder data included |
| `sqlite` | `sqlite3` | |
| `csv`, `jsonl` | parsed directly | |
| `copybook` | **shells out to `snook-decode`** | EBCDIC, packed decimal, fixed-width. Read as text, every value is wrong but *plausible* — the classifier would return confident nonsense rather than an error. Refuses if the binary is absent rather than guessing. |

Pasted text is somebody's *idea* of the data, already decoded by whatever
produced it. The point of classification is to look at the data.

Connections record `environment` (`dev`/`prod`). Sampling a prod source returns a
warning on every discovery — §5.2 makes dev-with-mocked-data the preferred
posture, and a team choosing otherwise assumes that risk on the record. DSNs are
never returned by the API; a UI that displayed one would put a password on a
screen and in a screenshot.

**3 · Classify.** Samples the connection and runs both bases over it.

**4 · Review.** Two bases reported separately, with their disagreement preserved
rather than averaged away. **Nothing arrives pre-accepted.** The evidence pack's
claim is that a person *declared* these columns, and a screen that opens with
everything ticked collects a click, not a declaration.

Verdicts:

| badge | meaning |
|---|---|
| `agree` | values and name concur |
| `disagree — review` | they do not. The most useful row on the screen. |
| `name only` | values classify clean, name says otherwise — what masked or synthetic dev data produces. Trust the name until someone confirms. |
| `values only` | name gives no hint; a card in a column called `notes`. |
| `DLP, not tokenization` | occasional sensitive values in free text. Tokenizing would destroy the text on every row to cover a few, and treats a process failure as a schema property. |

**5 · Contract block.** Only accepted columns. `snook-run` validates it again on
the way in, so a `pci` column running as `fpe` is refused without an acknowledged
downgrade whatever this screen produced — the same rule in three places (JSON
Schema, this API, the Go engine).

## The banner is not decoration

Classification is a helper. It is not the classification. Every column needs
vetting by a subject-matter or business expert who knows what it holds and what
depends on it downstream. A classifier sees shapes, not meaning.

The failure mode is not "it missed something". It is that an unreviewed proposal
set produces a contract that looks authoritative and is merely plausible — worse
than an empty one, because nobody goes back to check it.

## Verified

API and UI both run and `tsc --noEmit` / `vite build` are clean. Everything below
was exercised through the running stack, via the UI's own proxy:

- **Postgres**: 2000 rows loaded into a container, schema read back through
  `psycopg`, classification run over 150 sampled rows straight from the table.
- **CSV**: file source read and discovered.
- **Copybook**: refuses with a message naming the fix when `snook-decode` is not
  on PATH, rather than falling back to a text read.
- **Prod connection**: returns the §5.2 warning on every discovery.
- **DSN redaction**: connections list returns `<redacted>`, never the credential.
- **Contract guards**: a silent `pci`/`fpe` downgrade and an `fpe` column with no
  `tweak_scope` are both refused.
- **Region selection** changes classifier output as tabled above.

Not yet built: Spark discovery for the JDBC breadth beyond Postgres/SQLite (U2),
MySQL sampling, and persistence — connections live in memory and do not survive
an API restart.
