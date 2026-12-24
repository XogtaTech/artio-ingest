# Scope of August 2026: tokenizing inside the extract (`tokstage`)

Against `Artio Ingest/design/secure-ingestion-design.md` §4.1–4.3, §7, §8.1 and
`Artio Ingest/design/fips-posture.md` §2.

> **Record, August 2026. The pieces it says were missing have been built.** It
> was written before the stage existed. `tokstage`, `tokclient` and the FF1
> cipher are in [artio-tokstage](../../artio-tokstage/README.md);
> artio-extract applies them to each batch before it writes a file, and stops
> the run when it cannot. Read that README and the code for what the product
> does; read this for what was planned.

## Where this stood in August 2026, before the stage was built

The design splits declaring protection from applying it, and only the declaring
half was built.

| Piece | Design | State in August 2026 |
|---|---|---|
| `tokenization` contract block, validation, downgrade enforcement | Phase 3 | **built** — `artio-run/internal/contract/tokenization.go` |
| Classification published to the catalog and to UC tags | §6.5 | **built** — `artio.classification.*` properties |
| UI authoring of columns, modes, tweak scope | Phase 3 | **built** |
| Vault batch endpoint | Phase 0 | **built** — `tokenizesvc` serves `POST /v1/batch/tokenize` |
| `tokclient` — windowed batching, idempotency, fail-closed | Phase 0 | not built then; built since (`artio-tokstage/tokclient`) |
| `tokstage` — the inline stage that transforms values | Phase 1 | not built then; built since (`artio-tokstage/tokstage.go`) |
| FF1 implementation | §4.2, §8.1 | not built then; built since (`artio-tokstage/fpe`) |

The consequence then: a contract declared `ssn: pii:fpe`, the catalog advertised
`artio.classification.column.ssn = pii:fpe`, and the SSNs were in the
destination table in the clear, because nothing applied the declaration. That is
no longer so.

`artio-run/internal/contract/tokenization.go` opens by describing itself as the
seam between "the authoring UI, which writes it, and artio-run, which executes
it." At the time artio-run did not execute it.

## What had to be built

### 1. `tokstage`, a shared module

Its own Go module with a replace directive, the way `artio-dq` and
`artio-decode` already work, because §4.1 puts it in **both** artio-decode and
artio-extract and two copies of a cipher would be indefensible.

The structural cost is that this cannot follow the pattern used for data
quality. DQ evaluates the Parquet after it is written — one place instead of
five. §4.1 requires that cleartext "exists solely in the in-flight streaming
window — never on disk, never in a spill file", so tokenization has to happen
*before* the writer, in each of the five write paths: `sqlextract`, `pgcopy`,
`fileextract`, `snapshot`, `unload`. That is the single largest piece of work
here, and it is not negotiable without giving up the claim.

### 2. FPE mode — the free tier

FF1 per SP 800-38G, embedded, stateless, keyed by `k_fpe` from OpenBao or the
environment. Needs, per column: an alphabet and radix, format preservation
around the encrypted payload (an SSN keeps its dashes; nine digits are
encrypted), Luhn recomputation where a check digit exists (§4.2), and tweak
derivation for `tweak_scope` of `column` | `dataset` | `shared`.

The contract has `tweak_scope` already. It has **no field for alphabet or
radix**, and one is needed — the platform cannot infer that a `varchar(11)`
holding `962-75-2585` is nine digits and two separators.

### 3. `tokclient` — the paid path

Windowed batching (~10k records), retries, idempotency keys, and a fail-closed
error taxonomy against `POST /v1/batch/tokenize`. Results are positional and
tokens are immutable for life, so the client must never reorder a request
without reordering the response. Vault unreachable, batch timeout or
partial-batch ambiguity aborts the run.

### 4. Schema consequence (§4.3)

`vault-token` changes the value: a token is 8 random bytes (artio-custody's
`core/token`), carried on the wire and written to the column as 16 lowercase
hex characters, a string. There is no binary `fixed(8)` form; `tokstage`
writes only the hex string. The contract schema has to carry **post-tokenization** types, and the manifest
fingerprint has to be computed over them, which touches the fingerprint that
artio-ingest-api, artio-extract and artio-load must agree on byte-for-byte. FPE
preserves format, so it changes nothing here.

### 5. Manifest and evidence (§7)

What the manifest records is its `tokenization` block
(`artio-extract/internal/manifest/manifest.go`, `TokenStats`): the `mode`; the
protected columns per mode (`columns` for fpe, pseudonymize and mask together,
and `vault_columns`, `pseudonymize_columns`, `mask_columns`, `encrypt_columns`);
`values_tokenized`, `values_empty` and `values_encrypted`; and `values_sent`,
which counts every non-empty value the stage handed to the vault client
(`ApplyColumnCtx` in `artio-tokstage/tokstage.go`) — the client sends each
distinct value once, so it is not a count of what went on the wire. The vault's
own split, `values_minted` and `values_looked_up`, appears only when the
endpoint reported it; there is no `vault_reported` field in the manifest, the
two keys' presence is the signal. There is no batch count, elapsed time or
vault segment watermark. Plus the drift rule: a type or nullability change on a tokenized column always
escalates to contract review and is never auto-applied.

### 6. The zero-cleartext proof

Phase 1's exit criterion is a CI filesystem-audit test proving no cleartext is
written, and throughput within 10% of an untokenized extract. That test is the
product claim; it should be written before the stage, not after.

## How this lands on what is now in place

**Data quality would see tokens, not values.** DQ currently evaluates the
written Parquet. With tokenization ahead of the writer, an `accepted_values` or
`max_length` rule on a `vault-token` column would be describing a 16-character token
rather than the source value, and would fail for reasons that have nothing to do
with the data. FPE preserves format so those rules still behave.

Recommendation: evaluate the column-scoped rules **in the stream, before
tokenization**, since both are in the same pass by then. Rules stay written
against the real values, and a batch is still rejected before anything is
written or pushed. That is a move of the evaluator, not a rewrite — `artio-dq`
already takes an `Opener`, and would gain a record-batch entry point.

**The push claim gets stronger.** Because tokenization happens before the writer,
the local Parquet in the run directory is already protected, so the file on the
source system and the object pushed to the cloud are both tokenized. Nothing
unprotected exists on disk at any point — which is the claim the design makes and
the one a regulated buyer is actually buying.

## Decisions that were needed before building

1. **FF1 implementation**: hand-rolled or a third-party Go library. fips-posture
   §2 says a validated build is a paid deliverable, but the OSS one still has to
   be correct, and FF1 is easy to get subtly wrong.
2. **Alphabet and radix**: a new per-column contract field. Needs a name and a
   default policy for the common cases (digits, digits-with-separators,
   alphanumeric).
3. **DQ ordering**: adopt the recommendation above, or keep DQ post-write and
   forbid column rules on `vault-token` columns.
4. **artio-decode in this phase or later.** §4.1 names both binaries; the extract
   alone covers every source the platform currently runs.
5. **Seed mode (Phase 2)** is what makes `vault-token` workable on an initial
   load. Out of scope for the first cut, but it gates the paid tier being usable.

## Suggested order

| Step | Content |
|---|---|
| A | `tokstage` module, FPE for digit-and-separator columns, wired into the `sqlextract` path only, contract-driven, with the manifest stats. The zero-cleartext test written first. |
| B | The remaining four write paths; move column DQ into the stream ahead of it. |
| C | `tokclient` and `vault-token` mode against artio-custody. |
| D | Post-tokenization schema types and the fingerprint change. |
| E | Seed mode. |

A is the piece that turns the claim true for the free tier and the PII case,
which is the majority of columns in the current draft set.
