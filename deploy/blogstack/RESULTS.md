# Protected ingestion at ten million rows

Every run below reads 10,000,000 rows, applies **five kinds of protection**
across **two independent vaults**, and writes Parquet with a manifest saying
exactly what it did. Nothing is mocked: Artio Custody is the real deployment —
gateway, tokenize service, vault service, HMAC service, and Postgres with a
synchronous standby — and Artio Keyring is a real key vault with its own replicated
Postgres.

Per row: a card number tokenised by Artio Custody, a national ID format-preserved, a
phone pseudonymised, a code masked, and a per-person attribute encrypted under
that person's own key from Artio Keyring. **50 million protection operations and 20
million vault round trips per run.**

## Cold and warm

Both are published, because they answer different questions.

**Cold** is the first time an estate sees this data: every card mints a token,
every person mints a key. It happens once.

**Warm** is every night after that — the steady state, where the vaults already
know these people and resolve rather than assign.

| source | cold | warm | rows/s (warm) | peak RSS (cold / warm) |
|---|---|---|---|---|
| EBCDIC, fixed-format, 4.89 GB | 280.3s | **173.4s** | 57,656 | 383 / 368 MB |
| EBCDIC, RDW + OCCURS DEPENDING ON, 1.58 GB | 234.8s | **144.5s** | 69,199 | 99 / 93 MB |
| Postgres, 10M rows | 101.3s | **45.4s** | 220,312 | 107 / 107 MB |

## What that is in absolute terms

| run | rows/s | MB/s | protected values/s |
|---|---|---|---|
| EBCDIC fixed, cold | 35,679 | 17.4 | 178,395 |
| EBCDIC fixed, warm | 57,656 | 28.2 | 288,281 |
| EBCDIC RDW, cold | 42,582 | 6.7 | 212,912 |
| EBCDIC RDW, warm | 69,199 | 11.0 | 345,997 |
| Postgres, cold | 98,755 | — | 493,777 |
| Postgres, warm | **220,312** | — | **1,101,562** |

Two hundred and twenty thousand rows a second, fully protected across two
vaults, on **two worker threads**.

## What these cost, and what they bought

An earlier revision of these runs was faster, and the difference is one
architectural decision rather than any tuning:

| | key fetched to the data | **data sent to the key** |
|---|---|---|
| EBCDIC fixed, warm | 168.6s | 173.4s (+2.9%) |
| EBCDIC RDW, warm | 137.9s | 144.5s (+4.8%) |
| Postgres, warm | 40.7s | 45.4s (+11.6%) |
| Postgres, cold | 87.2s | 101.3s (+16.1%) |

In the earlier shape, Artio Keyring handed a per-subject data encryption key to the
pipeline, which did the encryption locally. It was quicker because a key is per
*subject*: one fetch served every row belonging to that person. It also meant a
live key sat in the pipeline's heap for the length of a run, where a core dump
or a swapped page would have exposed it.

Now the values go to the vault and come back sealed. A ciphertext is per
*value*, so where the old path sent 12 million subjects it now sends every
protected value — and the key is unwrapped, used and zeroed inside one request.
Nothing outside the vault ever holds one.

**Between 3% and 16% for a key that never leaves.** The cost lands hardest on
the fastest source, which is what you would expect: when reading is cheap, the
protection is a larger share of the total.

## The number that is easy to miss

These ran on **2 workers of a 12-core laptop**, and the RDW runs on **one** —
that format's record boundaries have to be read to be found, so it cannot be
decoded in parallel at all. The same laptop was simultaneously running both
vault stacks, two replicated Postgres pairs, and four source databases
(Postgres, SQL Server, Oracle, DB2).

The small core budget is deliberate. This process runs on the customer's
database server or mainframe LPAR, not on infrastructure anyone provisioned for
it, so taking two cores rather than eight is the point rather than a limitation.
Peak memory is 93–383 MB (`bench.tsv`, all six runs).

## Reproducing

```sh
./coldwarm.sh      # both passes, from empty vaults
```

Needs the Artio Custody stack (`deploy/testenv/up.sh` in the tokenization repo) and
Artio Keyring (`make dr-up`). `bench.sh` records wall clock, CPU, parallelism and peak
RSS, and refuses to record a run that exited non-zero — a failed run must never
become a row.
