# 4. The reverse path: re-identification is granted by the vault, per purpose

Accepted, 2026-12-19.

## Context

Artio protects data on its way out of a source. artio-extract tokenises card
numbers through Artio Custody (`vault-token`) and seals identities under each
person's key through Artio Keyring (`encrypt`), in memory, before anything is
written; `fpe`, `pseudonymize` and `mask` run in artio-tokstage with a
deployment key. Everything after the extract, the lake, artio-etl, Spark and
the warehouses, holds only protected values.

The reverse direction existed only as vault APIs, and nothing on the consumer
side called them:

- Custody's gateway answers `POST /v1/detokenize` for point lookups, behind
  per-principal capabilities (`api:detokenize`), a row ceiling, a rate, CDE
  attestation and an audit line joined to vaultsvc's by request id. Bulk card
  numbers leave only through vaultsvc's `POST /v1/export`, sealed to a
  recipient's key (HPKE, ML-KEM-768 + X25519), with approvals and a TTL.
- Keyring's `POST /v1/decrypt` opens values in the vault, gated by one shared
  API token and one shared restricted capability. It records how many values
  it opened, not who asked or why.

A consumer that needs clear values (a chargeback team reconciling card
numbers, a fraud analyst, a regulator's extract) had no route that names who is
asking and for what, and no way to do it from the engines where the data is.

This record decides the whole reverse path: who may re-identify, how an engine
proves who it is without holding a vault credential, what is audited, which
protections can be reversed, how each engine surface calls the vault, and
the shape of the two pieces that follow (reverse pipelines and the scale
evidence).

### Where this record lives

The policy surface spans four repositories: the vaults enforce it, the engines
call it, and the contract declares what each column is. It lives here, in
artio-ingest, because this repository owns the vocabulary every other piece
uses: the protection modes (`vault-token`, `fpe`, `encrypt`, `pseudonymize`,
`mask`), the data classes (`pci`, `pii`), the contract that classifies a
column, the egress policy a destination is held to, and artio-run, which will
carry the reverse pipeline contract. The vaults implement the enforcement and
document their own endpoints; the engines document their step; this record is
the one place that says how the pieces fit.

## Decision

### 1. Re-identification is a grant, checked by the vault

A request to reveal is allowed only when a **grant** covers it. A grant is
held by the vault, in a policy file the vault loads at startup, and names:

| Field | Meaning |
|---|---|
| `id` | the grant's name, recorded on every audit line it allows |
| `principal` | the workload identity it is for (the identity token's `sub`, e.g. `payments/chargeback-recon`) |
| `purposes` | the declared purposes it allows (`chargeback`, `fraud-review`, …) |
| `columns` | the columns it covers, `<dataset>.<column>`; `*` for any column of the listed classes |
| `classes` | the data classes it covers (`pci`, `pii`, `phi`) |
| `max_rows_per_request` | the most values one request may reveal |
| `max_rows`, `window` | the volume ceiling: values revealed per window (default `24h`) |
| `rate_per_second`, `burst` | how fast values may be revealed |
| `not_before`, `not_after` | the grant's lifetime; `not_after` is required |
| `approved_by` | the approvers; two distinct names, neither the principal, when the grant is bulk |
| `cde_attested` | Custody only: the principal attests to being in the cardholder data environment |

The request names a **purpose**, a **column** and a **class**. The vault
allows it when one grant matches all of: the principal, the purpose, the
column (or `*`), the class, the time, the per-request count, the window's
remaining volume and the rate. Anything else is refused with a reason code
(`no-grant`, `purpose`, `column`, `class`, `expired`, `request-limit`,
`volume`, `rate`) and audited. The engine never decides; it asks, and a
refusal fails the run.

**Bulk needs two approvers.** A grant whose `max_rows` exceeds the policy's
`dual_approval_above` (default 100,000 values per window) must name two
distinct approvers, neither of them the principal, or the vault refuses to
start. The grant file is the approval record, changed by a reviewed pull
request, the way Keyring's KEK rotation is already approved. Unbounded grants
do not exist: `max_rows`, `max_rows_per_request` and `not_after` are
required.

**This builds on what the vaults already enforce rather than beside it.** In
Custody the grant is checked at the gateway, the single entry point where
section 13 of the design puts every oracle control, and the principal model
gains no new concept: a grant is a principal's capability narrowed to a
purpose, a column and a lifetime, with the row ceiling, rate and CDE
attestation the gateway already requires of `api:detokenize`. vaultsvc still
authorises the gateway's fetch itself and still audits it; the two lines join
by request id as they do today. In Keyring the grant sits on the same
`/v1/decrypt` path the restricted capability gates, as a narrower door beside
it: the shared capability stays the operator's (identity, erasure, rotation,
holds), and a workload that only reads values back needs a grant, not the
capability.

The volume window is counted in the vault process. A deployment that runs
several gateway or Keyring replicas behind one address divides its intended
ceiling by the replica count, or pins reveal traffic to one replica; a shared
counter in the vault's database is a later change, not a reason to delay this
one.

### 2. Engines prove identity with a workload token, never a vault credential

No engine, notebook or pipeline document holds key material or a vault
credential. An engine proves **who it is** with a short-lived workload
identity token, the same kind Artio Orchestra already issues for cloud
credential exchange (`oidc-exchange`, docs/design/identity-exchange.md in
artio-orchestra):

- **Issuer.** Orchestra's issuer signs an RS256 JWT per run: `iss`, `sub`
  (`<project>/<job>`), `aud`, `exp`, `nbf`, `iat`, `jti`, and the run's
  `project`, `job`, `run_id`. The vault is one more audience: `artio-custody`
  or `artio-keyring`. A Kubernetes projected service-account token or a
  platform's own workload identity token (Databricks, a cloud's OIDC
  federation) serves the same way, from its own issuer.
- **Verification.** The vault verifies the signature against the issuer's
  JWKS, which the policy file names per issuer (`jwks_file`), and checks
  `iss`, `aud`, `exp`, `nbf` with a minute of skew. Only RS256 is accepted;
  `none` and symmetric algorithms are refused. The vault holds public keys
  only.
- **Purpose binding.** When the token carries an `artio_purpose` claim, the
  request's purpose must equal it, so an orchestrator can pin a run to one
  purpose.
- **Delivery.** The engine reads the token from a file named by
  `ARTIO_REVEAL_TOKEN_FILE`, re-read for every request so a rotated token
  (a projected token refreshes in place) is picked up. It is a bearer
  credential until it expires; its lifetime is minutes to an hour, it opens
  nothing but the grants written for its `sub`, and it is never logged.
- **Transport.** TLS to the vault as today (`ARTIO_REVEAL_CA_FILE`), with a
  client certificate where the vault requires mutual TLS (Keyring's
  `-client-ca`, Custody's pinned `client_cn`).

A notebook user therefore never pastes a credential. The cluster's identity
(the token its platform issues it) is what the vault grants against, and the
grant names the job, not the person.

### 3. Every reveal is audited at the vault, without values

Each vault writes one structured line per reveal request, allowed or refused,
to the audit stream it already writes (JSON on stderr, shipped to the
deployment's append-only store):

| Field | |
|---|---|
| `msg` | `reveal` |
| `outcome` | `allowed`, `refused` or `failed` |
| `reason` | the refusal code, empty when allowed |
| `principal`, `issuer` | the token's `sub` and `iss` |
| `purpose`, `column`, `class` | as requested |
| `grant` | the grant that allowed it |
| `job`, `run_id` | from the token |
| `query_id` | the engine's run id, or the Spark application and query |
| `request_id` | joins the gateway line to vaultsvc's |
| `requested`, `distinct`, `returned` | counts |
| `status`, `duration` | |

Tokens, subjects and values never appear. An auditor answers "who saw
whose card numbers, why, and how many" by filtering the vault's stream on
`msg = reveal`, grouping by `principal`, `purpose` and `column`, and joining
`run_id` to Orchestra's run history for the job that ran. Refusals carry the
same fields, so an attempt is as visible as a success.

### 4. What can be reversed, and by whom

| Protection | Reversible | How |
|---|---|---|
| `vault-token` | yes | Custody: the gateway's `POST /v1/reveal/detokenize`, which fetches from vaultsvc. The PAN never leaves the cardholder data environment except to a granted, CDE-attested principal |
| `encrypt` | yes, until the subject is erased | Keyring: `POST /v1/reveal/decrypt`, inside the vault. An erased subject answers 410 and the request fails: that value is gone by design |
| `fpe` | yes, with the deployment's FPE key | Custody, not the engine. The key that enciphers stays with the vault estate; Custody gains an FPE reveal service holding that key behind the same gateway and grants. Not built yet: until it is, `fpe` is refused by the engines rather than reversed with a key handed to them |
| `pseudonymize` | **no** | A keyed HMAC is one-way by construction; it is a join key, not a cipher |
| `mask` | **no** | The characters are gone; there is nothing to reverse |

`fpe` belongs with Custody rather than artio-tokstage because reversing it is
the same act as detokenising: it yields a clear card or identity number, so it
needs the grant, the rate, the CDE attestation and the audit that Custody's
gateway already applies. artio-tokstage runs on the source host to protect;
it must not become a decryption service.

### 5. Engine surfaces

**artio-etl, one step for both engines.** A column in a pipeline document
(contract version 1.12) may carry `reveal`:

```json
{ "name": "card_number", "type": "string", "keep": true,
  "reveal": { "protection": "vault-token", "purpose": "chargeback", "class": "pci" } }
{ "name": "email", "type": "string", "keep": true,
  "reveal": { "protection": "encrypt", "purpose": "chargeback", "class": "pii",
              "subjectColumn": "customer_id", "subjectType": "customer" } }
```

The value is revealed where it is read, before filters, transforms and
joins, so everything downstream sees the clear value. `column` defaults to
`<source table>.<name>` (the block name when the source has no table). The
document names no endpoint, credential or key: those come from the
environment (`ARTIO_VAULT_URI` for Custody's gateway and `ARTIO_KEYRING_URI`
for Keyring, the same variables the extract uses, and
`ARTIO_REVEAL_TOKEN_FILE`). The Go engine and the PySpark engine read the
same document and call the same endpoints the same way.

The transform registry is unchanged: `reveal` is a column property, not a
function, so the registry still contains no network-calling or
credential-bearing function (ADR 0002 in artio-etl's PySpark docs), and a
pipeline still cannot carry key material.

**Spark SQL.** The Artio reveal jar (artio-etl's `jvm/reveal`) gives Spark
two SQL functions, callable from `spark-sql`, a notebook or a BI connection:

```sql
SELECT artio_detokenize(card_number, 'chargeback', 'raw.card_txn.card_number') AS pan,
       artio_decrypt(email, concat('customer:', customer_id), 'chargeback',
                     'raw.customer.email', 'pii') AS email
FROM raw.card_txn
```

They are JVM functions, not Python UDFs:
- **Batching.** A Spark extension lifts them out of a projection at analysis.
  An operator then reveals a partition's values in batches through the jar's
  HTTP client, under the same rules as the engines' clients.
- **No Python.** No Python worker or pickling is involved, and no value goes
  through Python, so the functions behave the same on every Spark line the jar
  is built for (Spark 3.5 and 4), whatever the Python version. The platform
  floor is Cloudera Base 7.3.1 SP3: Spark 3.5.4, Python 3.11, JDK 17.
- **The engine uses them too.** The PySpark engine's pipeline step builds its
  columns with these functions, so the step and SQL reveal the same way.
- **Registration.** A session gets them from its configuration
  (`spark.sql.extensions`) or from a `register(spark)` call. They are never
  added to the transform registry.

**Snowflake and other warehouses.** Two routes, in order of preference:

1. *Pipe the result through artio-etl.* artio-etl reads Snowflake,
   Databricks SQL, Postgres and the other dialects natively; a reveal
   pipeline reads the warehouse's protected result and writes clear values
   on-premises. The warehouse never sees a clear value or a vault endpoint.
   This route exists now; the database read path it uses is the one proven
   locally against Postgres.
2. *An external function.* A Snowflake external function (an API integration
   behind the cloud's API gateway) calls a reveal proxy that translates
   Snowflake's batch format (`{"data": [[row, value], …]}`) into the vault's
   reveal request. The proxy holds no credential: the API gateway's request
   is exchanged for a workload token for the integration's identity, and the
   grant names that identity. The clear values then live in the warehouse's
   result cache, so this route is only for warehouses inside the reveal
   boundary. Designed here, not built.

### 6. Batches, throughput and failure

- **Batches, not rows.** Reveal endpoints take arrays: Custody's
  `{"tokens": [...]}` and Keyring's `{"subjects": [...], "values": [...]}`,
  answering positional `{"values": [...]}`. Engines deduplicate within a
  batch and send up to `ARTIO_REVEAL_BATCH` values per request (default
  4,096). The Go engine keeps `ARTIO_REVEAL_CONCURRENCY` requests in flight
  across the run (default 8: on the rehearsal estate two left both vaults
  idle between answers, and past eight only the answer times grew;
  [measurements/2026-12-19-reveal](../measurements/2026-12-19-reveal/README.md)),
  reading ahead so a block's batches and their columns are revealed at once.
  On Spark, the requests in flight are the tasks. The gateway splits a request
  into vaultsvc fetches no larger than its own vault principal's ceiling.
- **Fail closed.** A refusal, an unreachable vault, a timeout, a missing
  token (422) or an erased subject (410) fails the run or the query. A
  protected value is never passed through as if it were clear and never
  replaced by a null. Retries are bounded (429, 503 and connection errors, a
  few attempts inside 90 seconds); a refusal is not retried. Null and empty
  values are not sent and stay as they are.

### 7. Reverse pipelines and egress in reverse (task 2, design only)

A reverse pipeline is an Orchestra-scheduled contract that reads protected
lake data, reveals it under a grant and delivers clear values on-premises: a
card processor's settlement file, a regulator's export.

- The contract names its source (a lake table), the columns to reveal with
  their purpose, and a **destination egress policy in reverse**: where clear
  values may go. A reverse destination must be `on-premises` (a local path, an
  on-site object store or database named `permitted` in the environment's
  catalogs entry); a cloud destination is refused, as the forward policy
  refuses an unprotected column to the cloud. A local path counts only on a
  local disk of the run host (2026-12-21, pentest B-01): its filesystem is
  inspected, and a network or FUSE mount, however the path reaches it, is
  protected until the environment's entry says `permitted`.
- Card numbers in bulk keep Custody's export rule: a reverse pipeline
  delivering PANs to a third party writes through vaultsvc's sealed export
  (HPKE to the recipient's key, dual approval, TTL), not through the reveal
  endpoint, so the file is unreadable to anyone but the recipient.
- `artio-run validate` checks the grant exists for the run's identity and
  purpose before the run is scheduled, and `run.json` records the grant, the
  counts and the destination, chained to the vault's audit by `run_id`.

### 8. Measurement plan (task 3, design only)

The protect side is measured in rows per second on leased servers; the reverse
side is measured the same way:

- Detokenise and decrypt throughput, single pipeline and parallel pipelines,
  at 1M, 10M and 100M rows, in the platform demo and the leased-server
  session, with the no-reveal control first (as for tokenisation).
- Batch size and concurrency swept (`ARTIO_REVEAL_BATCH`,
  `ARTIO_REVEAL_CONCURRENCY`), and the gateway's upstream batch, to find where
  vaultsvc's fetch and Keyring's resolve saturate.
- The audit trail shown beside the numbers: per run, the vault's reveal lines
  summed and matched to the rows the run revealed.

## Consequences

- The vaults load a reveal policy (`-reveal-policy`) holding issuers and
  grants, and serve reveal routes only when one is configured. Without it
  nothing changes.
- A grant is code-reviewed configuration. Adding a consumer is a pull request
  that names the purpose, the columns, the ceiling, the expiry and, for bulk,
  two approvers.
- Engines need no secrets beyond a workload token file, and a document that
  reveals is portable between the Go engine, the PySpark engine and a Spark
  SQL session.
- The audit answers who, why, which column and how many from the vault's own
  stream, for refusals as well as reveals.
- `fpe` reveal, reverse pipelines, the external-function proxy and a shared
  volume counter are the next pieces, in that order of value.
