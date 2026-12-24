# artio-ingest-ui + artio-ingest-api: contract authoring

The dev-phase authoring UI. It authors a **whole job contract** (source, schema,
extract, transfer, destination, policy, dq, run and tokenization) and validates
it with `artio-run` itself.

Classification is one part of authoring, not the product. An earlier version of this
tool emitted only the `tokenization` block, which left the actual contract to be
written by hand: the work it exists to remove.

**Dev-phase only.** This never runs in the execution phase. It authors a
contract, writes it to disk or publishes it to a git remote, and stops.
Production runs are invoked by the scheduler with no UI in the loop, and the
run path stays pure Go with no Python near it.

## Running it

Two processes. The API loads a spaCy model, so first start is slow.

```
# 1. API
cd artio-ingest-api
pip install -r requirements.txt
python -m spacy download en_core_web_lg
PYTHONPATH=src uvicorn artio_ingest_api.app:app --host 127.0.0.1 --port 8081

# 2. UI
cd artio-ingest-ui
npm install
npm run dev
```

Vite proxies `/v1` to `http://localhost:8081`, so the browser stays on one
origin and CORS is not part of the local loop. The dev server is pinned to
5173 with `strictPort`: it fails rather than sliding to 5174, because a tab
someone already has open on 5173 would otherwise keep showing a different
application. If the API is not on 8081, change the proxy target in
`vite.config.ts`. `npm run build` runs `tsc --noEmit` then `vite build`;
`npm run check:client` and `npm run check:ui` exercise `src/api.ts` and every
page in a real browser (Playwright) against a running stack.

The API binds wherever uvicorn is told to; nothing in it enforces loopback,
so pass `--host 127.0.0.1` as above. It needs the Go binaries on PATH or in
`~/.artio/bin`: `artio-extract` for every schema read and sample,
`artio-decode` for copybook samples, `artio-load` for catalog browsing,
`artio-run` for validation. Its state lives under `ARTIO_STATE_DIR`
(default `~/.artio`): `connections.json`, `catalogs.json`, `remote.json`,
each holding references and never a credential. `ARTIO_AUTH` is `none` by
default; `basic` authenticates by LDAP bind (`ARTIO_LDAP_URL`,
`ARTIO_LDAP_BIND_DN_TEMPLATE`) and `oidc` by the authorization-code flow
(`ARTIO_OIDC_ISSUER`, `ARTIO_OIDC_CLIENT_ID`, `ARTIO_OIDC_CLIENT_SECRET_FILE`,
`ARTIO_OIDC_REDIRECT_URI`), both issuing a signed `artio_session` cookie
under the key in `ARTIO_SESSION_KEY_FILE`. `ARTIO_VAULT_URI` and `ARTIO_VAULT_LICENCE`
together unlock `vault-token`; without them a `pci` column is offered `fpe`
and the contract records the downgrade and who acknowledged it. Every
response carries `X-Request-Id`; `/v1/live`, `/v1/ready` and `/metrics` are
served for the observability stack.

## Shape

The workspace uses a cool neutral canvas, elevated white surfaces and a
restrained blue accent, with a corresponding dark palette. Tokens live in
`src/styles/tokens.css`; `workspace.css` layers the workspace layout, responsive
navigation, focus states and command palette over the existing component styles.
Artio Ingest's logo, controls and four independent authoring pages are retained.

The theme follows the system only, including changes while the app is open.
Only a matching `prefers-color-scheme: dark` enables dark mode; no preference,
unsupported media queries or a throwing `matchMedia` fall back to light.
Old `localStorage` theme choices are ignored and no theme preference is written.
The noninteractive rail indicator is labeled **System theme: dark** or
**System theme: light**; the separate field-notes help toggle is unchanged.
Dark styling uses `[data-theme="dark"]`.

Four pages behind a grouped rail, not a wizard. At narrow widths the navigation
becomes a labeled grid; wide tables scroll within their own keyboard-focusable
regions rather than widening the document.

| page | what it holds |
|---|---|
| **Pipelines** | saved drafts, and contract files found on disk: open, import, delete |
| **Sources** | connections and their credential state, the source kind (15 kinds: eight databases, csv/jsonl/parquet/avro, copybook and fixed layouts, kafka), and the discovered schema with types |
| **Classify** | jurisdictions, the review table, accept/override per column |
| **Contract** | the column mapping, destination catalog and table (browsed from the catalog itself), load mode, DQ rules, the rendered YAML and its verdict |

Below the four, **Remote** names the GitHub or Bitbucket repository contracts
are published to (push or pull request) and where its token already lives,
an environment variable or a file; there is no box to paste one into. Help
and About sit in the rail footer; About states the version from
`package.json`.

### Keyboard and draft safety

- **Cmd/Ctrl+K** opens a native modal page-search palette. Search page names or
  descriptions; use arrows, Enter, Tab/Shift+Tab and Escape. Focus returns on
  dismissal. The palette cannot save, publish, delete or accept a proposal.
- **Cmd/Ctrl+S** saves progress only on Sources, Classify or Contract, and is
  suppressed while an operation or palette is pending. It never validates,
  writes or publishes a contract. Browser Save is suppressed on other pages too.
- The first Tab reaches **Skip to main content**. Each page has a document title
  and active-navigation semantics. Reduced-motion settings disable animation.
- Switching pages keeps the open draft and its unsaved state. Replacing a dirty
  draft asks for confirmation; leaving the document uses the browser's unsaved
  changes warning. New edits made during a save remain dirty and cannot be
  overwritten by an older response. Drafts are not autosaved to browser storage.

### Classification views

Search matches column names, entities, verdicts, class and protection. Review
filters show attention columns, awaiting review, accepted decisions or folded
columns. These are views only: source positions, full review counts, PCI
warnings and explicit acceptance semantics are unchanged. A folded-list
signature is offered only after opening the full list with filters cleared;
searching cannot sign for a smaller population. Reclassification still clears
the signature, and a changed folded count requires another review.

Pipeline summary figures come only from returned drafts and discovered contract
files. They do not assert validation, execution status or production readiness.
Loading and API errors are distinct from an empty workspace.

### Isolated UI regression checks

With the Vite server on loopback port 5199, run
`npm run check:ui -- http://127.0.0.1:5199 --fixtures` and
`npm run check:client -- --fixtures`. Set `BROWSER=webkit` for the WebKit UI pass.
The explicit fixture mode uses synthetic in-memory responses and never contacts
the API, a cloud, a vault or a database. It is test-only code, not demo data in
the app. Checks cover keyboard navigation, focus containment/restoration, dirty
replacement guards, pending-save races, classification filters, full folded
review counts, loading/error/empty states and layouts down to 390px. Theme
checks cover live system light → dark → light changes, ignored persisted
choices, no theme storage reads/writes, no-preference/absent/throwing media
queries, modern/legacy listener cleanup and the independent help toggle.

Fixture success is **not** live API, extraction, classification-model or security
validation evidence. Omit `--fixtures` to use the existing running-stack checks;
the UI's legacy list checks expect seeded drafts (at least 25, one matching
`ui-kafka`) and at least ten discovered files. The client live check creates and
removes `zz-check-*` objects, so use an isolated development state directory.

When this UI folder is opened as a VS Code workspace, the **Artio Ingest UI isolated
verification** test task runs the build and both fixture browser suites. Start
the loopback Vite server on port 5199 first; the task does not start a backend.

### Loading an existing pipeline

Contracts outlive the session that wrote them: committed to git, hand-edited,
produced by an older version, written by somebody else. A generator you cannot
read back into gets used once and then abandoned for a text editor.

The Pipelines page lists saved drafts, scans for contract YAML on disk, and has
a **Browse** picker for anything found nowhere near either: click through
directories and pick a file, so a path rarely has to be typed.

The browser's own file picker cannot serve here: it returns file *contents* and
withholds the path, deliberately, while the API resolves a contract *by* path.
It reads the copybook beside it, records `source.data`, hands the path to
artio-run. So the server lists directories and the UI navigates them. Files are
annotated with flow, target and tokenized-column count, because six files named
`contract.yaml` cannot be told apart by name.

That makes the API a directory-listing endpoint (`GET /v1/fs/browse`), which
without a boundary is a file-disclosure API; "it only binds localhost" is a
deployment detail, not a control. Browsing is confined to explicit roots
(home and cwd by default, `ARTIO_BROWSE_ROOTS` to change them), symlinks are
judged by where they land rather than where they sit, only directories and
`.yaml`/`.yml` are listed, and the same roots confine contract writes and
sample reads. Loading one parses it back into an editable draft, verified
lossless: re-rendering an imported contract produces the same schema
fingerprint as the original.

Two things it reports rather than papering over. A contract records
`source.path` but not which registered connection produced it, so a database
source is matched to a connection by its credential reference and a file
source needs none; when nothing matches, the draft loads without one and says
so, because silently attaching the wrong connection would rewrite the source
on the next save. And an imported contract carries no acceptance record (the
format does not store who reviewed the tokenization columns), so whoever
adopts the draft is accepting them, and is told.

The work is not sequential. A schema gets read, a column is queried with the
business days later, a destination is agreed after that, and people come back
to change one thing. Numbered steps model the first pass and obstruct every
pass after it.

Explanation lives in `<details class="disclosure">`, which is what the design
system provides for exactly this: there when someone wants to know why, folded
away when they already do. The screen states what to do; the disclosure states
why.

## The banner is not decoration

Classification is a helper. It is not the classification. Every column needs
vetting by a subject-matter or business expert who knows what it holds and what
depends on it downstream. A classifier sees shapes, not meaning.

Measured on synthetic data in December 2026, the classifier found **78.3% (90
of 115)** of the personal columns in schemas it was not tuned on
(`deploy/scale/artifacts/CLASSIFIER-RECALL-2026-12.md`; the August 2026 scale
matrix measured 45.7%, before the name check and the free-text rule were
fixed). The proposals are advisory, not a control: protection follows the contract, and the contract
follows what a person confirmed.

The failure mode is not "it missed something". It is that an unreviewed proposal
set produces a contract that looks authoritative and is merely plausible, worse
than an empty one, because nobody goes back to check it.

## Verified

`npm run build` is clean and the artio-ingest-api suite (`PYTHONPATH=src python -m
pytest tests/`) runs in CI on every push. Everything below was exercised
through the running stack, via the UI's own proxy, at the time it was built:

- **Postgres**: 2000 rows loaded into a container, schema read back and
  classification run over 150 sampled rows straight from the table.
- **CSV**: file source read and discovered.
- **Copybook**: refuses with a message naming the fix when `artio-decode` is not
  on PATH, rather than falling back to a text read.
- **Prod connection**: returns the production-source warning on every discovery.
- **DSN redaction**: connections list returns `<redacted>`, never the credential.
- **Contract guards**: a silent `pci`/`fpe` downgrade and an `fpe` column with no
  `tweak_scope` are both refused.
- **Persistence**: two connections written, the API killed and restarted, both
  present with nothing re-registered, and classification run over 120 rows
  through the restored Postgres connection. The state file was inspected and
  contains no credential. 13 store tests pass, including one asserting the
  password never reaches the file.
- **Schema types**: every relational schema and sample now goes through
  `artio-extract sql -schema-only` / `-sample`, so the types are the engine's
  own (`varchar(19)`, `timestamp`, `nullable=false`) and the fingerprint
  matches what the run reads. The Python database readers were removed rather
  than left as a second implementation.
- **Full contract**: a draft rendered to nine blocks and accepted by
  `artio-run validate` (`valid: customers-daily, flow: extract-ingest,
  load: upsert, fields: 10, fingerprint: sha256:e1b682dd...`). The default flow
  today is `direct-ingest`.
- **Draft persistence**: API killed and restarted, draft returned with its two
  accepted tokenization columns and ten schema fields intact, and the contract
  re-rendered and re-validated without anything being re-entered.
- **Unvetted warning**: a draft with tokenization columns and no `accepted_by`
  renders with the unreviewed-columns warning attached.
- **DQ rules**: three rules rendered into the contract and accepted by
  `artio-run validate`. And the guard demonstrated on a contract the engine
  calls **valid** (`accepted_values` with no column) where only the shape
  check catches it.
- **Region selection** changes classifier output.
