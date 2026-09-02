# Protected ingestion at ten million rows

Every run below reads 10,000,000 rows, applies **five kinds of protection**
across **two independent vaults**, and writes Parquet with a manifest saying
exactly what it did. Nothing is mocked: Custody is the real deployment —
gateway, tokenize service, vault service, HMAC service, and Postgres with a
synchronous standby — and Keyring is a real key vault with its own replicated
Postgres.

Per row: a card number tokenised by Custody, a national ID format-preserved, a
phone pseudonymised, a code masked, and a per-person attribute encrypted under
that person's own key from Keyring. **50 million protection operations and 20
million vault round trips per run.**

## Cold and warm

Both are published, because they answer different questions.

**Cold** is the first time an estate sees this data: every card mints a token,
every person mints a key. It happens once.

**Warm** is every night after that — the steady state, where the vaults already
know these people and resolve rather than assign.

| source | cold | warm | rows/s (warm) | peak RSS |
|---|---|---|---|---|
| EBCDIC, fixed-format, 4.89 GB | 262.3s | **168.6s** | 59,305 | 372 MB |
| EBCDIC, RDW + OCCURS DEPENDING ON, 1.58 GB | 208.6s | **137.9s** | 72,490 | 88 MB |
| Postgres, 10M rows | 87.2s | **40.7s** | 245,881 | 117 MB |

## What that is in absolute terms

| run | rows/s | MB/s | protected values/s |
|---|---|---|---|
| EBCDIC fixed, cold | 38,126 | 18.6 | 190,629 |
| EBCDIC fixed, warm | 59,305 | 29.0 | 296,525 |
| EBCDIC RDW, cold | 47,932 | 7.6 | 239,659 |
| EBCDIC RDW, warm | 72,490 | 11.5 | 362,450 |
| Postgres, cold | 114,666 | — | 573,329 |
| Postgres, warm | **245,881** | — | **1,229,407** |

A quarter of a million rows a second, fully protected across two vaults, on
**two worker threads**.

## The number that is easy to miss

These ran on **2 workers of a 12-core laptop**, and the RDW runs on **one** —
that format's record boundaries have to be read to be found, so it cannot be
decoded in parallel at all. The same laptop was simultaneously running both
vault stacks, two replicated Postgres pairs, and four source databases
(Postgres, SQL Server, Oracle, DB2).

The small core budget is deliberate. This process runs on the customer's
database server or mainframe LPAR, not on infrastructure anyone provisioned for
it, so taking two cores rather than eight is the point rather than a limitation.
Peak memory is 88–372 MB.

## Reproducing

```sh
./coldwarm.sh      # both passes, from empty vaults
```

Needs the Custody stack (`deploy/testenv/up.sh` in the tokenization repo) and
Keyring (`make dr-up`). `bench.sh` records wall clock, CPU, parallelism and peak
RSS, and refuses to record a run that exited non-zero — a failed run must never
become a row.
