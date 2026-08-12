# snook-ui + snook-api — contract authoring

The dev-phase authoring UI. It authors a **whole job contract** — source, schema,
extract, transfer, destination, policy, dq, run and tokenization — and validates
it with `snook-run` itself.

Classification is one step of seven, not the product. An earlier version of this
tool emitted only the `tokenization` block, which left the actual contract to be
written by hand: the work it exists to remove.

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

### Drafts persist, decisions included

Contract drafts are stored at `~/.snook/drafts.json`, accepted classification
decisions among them. Authoring is not one sitting: a schema is read on Monday, a
column is queried with the business on Wednesday, the destination is agreed on
Friday.

Those decisions are the expensive part — each is meant to represent a
conversation with someone who knows the data. Losing them to a browser reload
asks for that conversation to happen twice or, more likely, to be skipped the
second time.

The draft also carries the schema **as discovered**, rather than re-reading it on
open. A silent re-read would hide exactly the drift the fingerprint exists to
catch.

### Connections persist; credentials do not

Connections are stored at `~/.snook/connections.json` (override with
`SNOOK_STATE_DIR`), so they survive an API restart. **The file never contains a
credential.**

The obvious implementation writes the connection dict to disk and leaves
`postgresql://user:password@host/db` in a home directory, surviving backups and
readable by anything running as that user. For a tool whose subject is protecting
sensitive data that is a poor first impression and a real exposure. The platform
already has the answer: job contracts carry `dsn_ref`, `auth_ref`, `props_ref` —
references resolved at run time, never literals, and `contract.go` refuses a SQL
source without a `dsn_ref`.

So a connection carries **`dsn_env`**, the *name* of an environment variable. The
name is not a secret; the value never touches disk.

    export SNOOK_DSN_CRM='postgresql://snook:snook@localhost:55540/snook'
    PYTHONPATH=src uvicorn snook_api.app:app --port 8081

A literal `dsn` is still accepted — typing one is how anyone tries a tool the
first time. It lives in memory for the life of the process and is deliberately
not written. After a restart the connection is still there, with its table and
environment, reporting `credential: missing`. That is a better failure than a
working connection whose password sits in a forgotten file.

Each connection reports a credential state: `resolved`, `env-missing`,
`runtime` (literal, this process only), `missing`, or `not-required` for file
sources. `GET /v1/state` says where the file is and confirms
`credentials_stored: false`.

The file is `0600` inside a `0700` directory, and written by write-and-rename so
a crash mid-write leaves the previous version intact rather than a truncated one.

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

**6 · Destination and load.** Where it lands and how it merges. `upsert` and
`scd2` require merge keys and the screen says so when they are missing; the flow
decides whether a transfer block is needed at all.

**7 · Data quality.** The eight checks the engine knows, in two tiers — column
(`not_null`, `accepted_values`, `accepted_range`, `matches_pattern`,
`max_length`) and aggregate (`unique`, `row_count_min`,
`row_count_delta_pct_max`).

The editor enforces rule *shape*, because the engine does not. `contract.go`
validates the check name and `on_fail` and nothing else, so this:

```yaml
dq:
  rules:
  - check: accepted_values
    on_fail: fail
```

is a **valid contract** — confirmed by running `snook-run validate` over it
directly. It ships, runs, and silently checks nothing. A gate somebody relies on
and nothing enforces is worse than no gate, so the editor will not produce that
shape and the render warns if a draft contains one.

Rules are also **suggested** from what is already known:

| suggestion | from |
|---|---|
| `not_null` on the NOT NULL columns | the source schema. If one arrives empty, something upstream broke. |
| `row_count_min: 1` | an empty extract is nearly always a broken query, not a quiet day. |
| `matches_pattern` on a free-text column | the classifier already found cards in it and said "DLP rule, not tokenization" — §6.2's scan, one click away. Suggested at `warn`, because failing a run before anyone has seen how often it fires is how a gate gets switched off. |

Nothing is added until you choose it.

**8 · Contract.** The whole document, rendered as YAML and **validated by
`snook-run validate`** — the engine's own reader, shelled out to rather than
reimplemented. A second implementation of those rules here would drift, and the
failure mode is a UI that blesses contracts the engine refuses. The validator
returns the computed schema fingerprint, which is what drift detection compares
every run against.

If tokenization columns are present but nobody is recorded as having accepted
them, the render warns: §4.3's claim is that a *person* declared these columns.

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
- **Persistence**: two connections written, the API killed and restarted, both
  present with nothing re-registered, and classification run over 120 rows
  through the restored Postgres connection. The state file was inspected and
  contains no credential. 13 store tests pass, including one asserting the
  password never reaches the file.
- **Schema types**: read from `information_schema`, not inferred from values —
  `varchar(19)`, `timestamp`, `nullable=false`. A column of digits is not an
  integer because this sample happened to hold integers, and the fingerprint has
  to match what the engine reads.
- **Full contract**: a draft rendered to nine blocks and accepted by
  `snook-run validate` — `valid: customers-daily, flow: extract-ingest,
  load: upsert, fields: 10, fingerprint: sha256:e1b682dd…`.
- **Draft persistence**: API killed and restarted, draft returned with its two
  accepted tokenization columns and ten schema fields intact, and the contract
  re-rendered and re-validated without anything being re-entered.
- **Unvetted warning**: a draft with tokenization columns and no `accepted_by`
  renders with the §4.3 warning attached.
- **DQ rules**: three rules rendered into the contract and accepted by
  `snook-run validate`. And the guard demonstrated on a contract the engine
  calls **valid** — `accepted_values` with no column — where only the shape
  check catches it.
- **Region selection** changes classifier output as tabled above.

Not yet built: Spark discovery for the JDBC breadth beyond Postgres/SQLite (U2)
and MySQL sampling.
