# The scale test at CI size

`run.sh` runs the platform end to end on one GitHub-hosted runner, every
night (`.github/workflows/nightly.yml` calls `scale.yml`), and by hand at a
larger size (Actions > scale > Run workflow, size `large`).

**The figures it records are CI-sized.** A shared 4-vCPU, 16 GB runner, with
the lake, the source database, Artio Keyring and Artio Custody all on the same
machine as the extract. They exist to catch a regression in this repository
from one night to the next. They are not an estate figure, a capacity figure
or a claim about what the platform does on real hardware: for those, see
`docs/measurements/`, `deploy/blogstack/RESULTS.md` and the platform demo's
README, each of which says what machine it ran on.

## What a run covers

| Stage | What runs | Real or stand-in |
|---|---|---|
| Sources | The platform demo's card feed: a fixed-length EBCDIC (cp037) unload, 100 fields, zoned and packed decimals, with its sender's control file. The demo's KYC customer profile, 50 columns, in Postgres 17 | Real files and a real database; the data is generated (`deploy/platform-demo/gen-txn`, `gen-customers`) |
| Extraction | `artio-run` driving `artio-extract` and `artio-load` built from this checkout, `direct-ingest`, four decode workers for the unload | Real |
| Tokenisation | The PAN through Artio Custody's batch door (`vault-token`); names, birth date and address encrypted per customer by Artio Keyring; SSN and ID number format-preserved; email pseudonymised; phones and postal code masked | Real services, built from their release tags (`artio-custody` v1.2.0, `artio-keyring` v1.3.0). Custody by its own test environment: HashiCorp Vault (dev mode), a synchronous standby, segmented networks. Keyring's image from its own Dockerfile, over a primary with a synchronous standby set up as its test environment does |
| Lake | An Iceberg REST catalog (`apache/iceberg-rest-fixture`) over an S3 gateway (`versity/versitygw`), the platform demo's local lake | Real Iceberg commits; the catalog is the reference fixture, not a production catalog |
| Secrets | Generated per run into an owner-only directory. Keyring and Custody run with `-require-secret-files`; the source DSN and the lake key are `file:` references; the two values `artio-extract` takes only from its environment (the FPE key, Keyring's service token) are read from their files into that one process | Never printed, never uploaded |

## What it asserts

`check.py` reads the answers from the lake and the services, not from the
tools' own reports. Each of these fails the run:

- **Row counts**, three ways: the source, the extract's manifest, and the
  table's current snapshot, whose data files are found through its Iceberg
  manifests and read back. No duplicate `txn_id` or `customer_id`.
- **Reconciliation**: the card feed's run reconciled against the control file
  its sender wrote (records, bytes, digest), and every run succeeded with its
  protection applied.
- **Token round trip**: 60 card tokens sampled from the lake are detokenised
  at Custody's gateway by the principal allowed to, and each gives back the
  PAN at that transaction's place in the feed. 60 customers' ciphertexts are
  decrypted by Keyring for the row's subject and each gives back the value in
  Postgres.
- **Protection**: no Luhn-valid card number in the token column, nor in any
  text column of a data file; no protected profile value equal to its source;
  format-preserved values keep their length; masked values keep only their
  trailing characters. A principal without `api:detokenize` is refused by
  Custody, and a decrypt without the restricted capability by Keyring.
- **Performance**: rows/s per pipeline, end to end (`artio-run`'s wall clock:
  extract, tokenise, load and commit), compared with `baseline.json`. It fails
  only below **half** the baseline.

## The baseline and the threshold

`baseline.json` holds the CI-size rates and the threshold, with the reason.
In short: GitHub's shared runners vary by 20-30% from run to run, so a tight
gate would fail on the weather. The regressions worth stopping are the ones
this repository has had, and each was well over 2x: vault concurrency pinned
by hand instead of sized from the decode fan-out (about 3x), the padded
per-row tokenize path instead of the batch door (about 60x), an unbounded
vault semaphore deadlocking Keyring (no progress at all). Half catches all of them and nothing smaller trips it. Size `large` has
no baseline, so it records its rates and gates nothing.

Raise the baseline deliberately, from several nights' runs, when a change
makes the pipeline faster; lower it only with the reason in the commit.

## Running it elsewhere

```bash
export KEYRING_SRC=../artio-keyring CUSTODY_SRC=../artio-custody ARTIO_BIN=/path/to/tools
deploy/scale/ci/run.sh up data ingest check
deploy/scale/ci/run.sh down
```

`SCALE_CI_CUSTOMERS` and `SCALE_CI_TXN` set any size; `SCALE_CI_TMPFS=1` keeps
the lake and the source in memory for a small rehearsal. Custody's test
environment names its containers `tok-*` and removes any it finds, so do not
run `up` on a machine where the platform demo's Custody is running. Everything
else is named `scale-ci-*`, and `down` removes only what `up` started.

## Results

CI-sized, on a GitHub-hosted ubuntu-24.04 runner (4 vCPU, 16 GB):

| Pipeline | Rows | Seconds | Rows/s | Baseline | Gate fails below |
|---|---:|---:|---:|---:|---:|
| card feed (EBCDIC unload, Custody `vault-token`) | 2,000,000 | 36.7 | 54,564 | 40,000 | 20,000 |
| customer profile (Postgres, Keyring encrypt, FPE, pseudonymise, mask) | 1,000,000 | 45.8 | 21,817 | 17,000 | 8,500 |

From Actions run 49183880708 on 2026-12-13; the whole job, from checkout to
teardown, took about nine minutes. Rows/s is `artio-run`'s wall clock: one
pipeline at a time, extract, tokenise, load and commit, with Custody, Keyring,
both their replicated Postgres pairs, the source and the lake competing for
the same four cores. Across the runs that reached the end, the card feed measured
35,948, 52,708, 54,564 and 33,432 rows/s and the profile 21,431, 21,817 and
14,435: the same code varied by a factor of 1.6 on the same runner type.
That spread is why the gate is at half, and why the baseline sits near the
slow end of it rather than at the best night. A 3x regression from a typical
night still trips it; a 1.5x one may not, which is the price of a gate that
does not fail on the weather.

The feed's 2,000,000 transactions carry 666,019 distinct cards, nearly all of
them new to the vault, so the card pipeline is mostly a cold mint. Of the
2,000,000 tokens, about a thousand pass a Luhn check by chance (Custody's
tokens are often digit strings); none is a PAN from the feed, which is what
the protection check asserts.

Found on the way, in the services' own test environments at the tags it first ran:
`artio-keyring` v1.2.0 and `artio-custody` v1.1.0 both wait for their primary
with `pg_isready` over the socket, which the Postgres image's temporary init
server answers, and then reach the primary over TCP while it restarts. On a
CI runner that failed four of the eight bring-ups made while building this. `run.sh` stands up Keyring's
pair itself with a TCP wait and retries Custody's script when it stops in its
Postgres section. At `artio-custody` v1.2.0 the retries alone lost three in a
row, so Custody's script now also runs with a `docker` shim on its `PATH` that
sends its `pg_isready` checks over TCP. The fix belongs in those repositories.
