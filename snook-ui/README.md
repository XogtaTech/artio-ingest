# snook-ui + snook-api: contract authoring

The dev-phase authoring UI. It authors a **whole job contract** (source, schema,
extract, transfer, destination, policy, dq, run and tokenization) and validates
it with `snook-run` itself.

Classification is one step of seven, not the product. An earlier version of this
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
cd snook-api
pip install -r requirements.txt
python -m spacy download en_core_web_lg
PYTHONPATH=src uvicorn snook_api.app:app --host 127.0.0.1 --port 8081

# 2. UI
cd snook-ui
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
`~/.snook/bin`: `snook-extract` for every schema read and sample,
`snook-decode` for copybook samples, `snook-load` for catalog browsing,
`snook-run` for validation. Its state lives under `SNOOK_STATE_DIR`
(default `~/.snook`): `connections.json`, `catalogs.json`, `remote.json`,
each holding references and never a credential. `SNOOK_AUTH` is `none` by
default; `basic` authenticates by LDAP bind (`SNOOK_LDAP_URL`,
`SNOOK_LDAP_BIND_DN_TEMPLATE`) and `oidc` by the authorization-code flow
(`SNOOK_OIDC_ISSUER`, `SNOOK_OIDC_CLIENT_ID`, `SNOOK_OIDC_CLIENT_SECRET`,
`SNOOK_OIDC_REDIRECT_URI`), both issuing a signed `snook_session` cookie
under `SNOOK_SESSION_KEY`. `SNOOK_VAULT_URI` and `SNOOK_VAULT_LICENCE`
together unlock `vault-token`; without them a `pci` column is offered `fpe`
and the contract records the downgrade and who acknowledged it. Every
response carries `X-Request-Id`; `/v1/live`, `/v1/ready` and `/metrics` are
served for the observability stack.

## Shape

`src/styles/tokens.css` is **Raaga's, byte-identical**: the same design
system, not a lookalike. `app.css` is Raaga's with snook's own rules appended
at the end; `snook.css` adds only what Raaga has no equivalent for (verdict
badges, the region picker, the review table) and `motion.css` layers motion
over it without changing a colour or a layout.

That means light and dark are both available: the OS decides until someone
picks from the rail, and the choice is remembered in `localStorage`. Raaga
defines dark as `[data-theme="dark"]` and this follows it.

Four pages behind a 224px rail, not a wizard:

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
snook-run. So the server lists directories and the UI navigates them. Files are
annotated with flow, target and tokenized-column count, because six files named
`contract.yaml` cannot be told apart by name.

That makes the API a directory-listing endpoint (`GET /v1/fs/browse`), which
without a boundary is a file-disclosure API; "it only binds localhost" is a
deployment detail, not a control. Browsing is confined to explicit roots
(home and cwd by default, `SNOOK_BROWSE_ROOTS` to change them), symlinks are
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

The failure mode is not "it missed something". It is that an unreviewed proposal
set produces a contract that looks authoritative and is merely plausible, worse
than an empty one, because nobody goes back to check it.

## Verified

`npm run build` is clean and the snook-api suite (`PYTHONPATH=src python -m
pytest tests/`) runs in CI on every push. Everything below was exercised
through the running stack, via the UI's own proxy, at the time it was built:

- **Postgres**: 2000 rows loaded into a container, schema read back and
  classification run over 150 sampled rows straight from the table.
- **CSV**: file source read and discovered.
- **Copybook**: refuses with a message naming the fix when `snook-decode` is not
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
  `snook-extract sql -schema-only` / `-sample`, so the types are the engine's
  own (`varchar(19)`, `timestamp`, `nullable=false`) and the fingerprint
  matches what the run reads. The Python database readers were removed rather
  than left as a second implementation.
- **Full contract**: a draft rendered to nine blocks and accepted by
  `snook-run validate` (`valid: customers-daily, flow: extract-ingest,
  load: upsert, fields: 10, fingerprint: sha256:e1b682dd...`). The default flow
  today is `direct-ingest`.
- **Draft persistence**: API killed and restarted, draft returned with its two
  accepted tokenization columns and ten schema fields intact, and the contract
  re-rendered and re-validated without anything being re-entered.
- **Unvetted warning**: a draft with tokenization columns and no `accepted_by`
  renders with the unreviewed-columns warning attached.
- **DQ rules**: three rules rendered into the contract and accepted by
  `snook-run validate`. And the guard demonstrated on a contract the engine
  calls **valid** (`accepted_values` with no column) where only the shape
  check catches it.
- **Region selection** changes classifier output.
