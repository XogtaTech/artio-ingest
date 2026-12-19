# Reading protected data back at scale: detokenize and decrypt

The reverse path ([ADR 0004](../../adr/0004-the-reverse-path.md)) measured the
way the protect path was: on the installed estate, a no-reveal control first,
then 1M and 10M rows, each vault alone and both together, with the client's
batch and concurrency and the Custody gateway's upstream fetch swept. Every run
was matched against the vaults' own audit.

## Result

| run (10M rows unless noted) | rows/s | values/s | vault answer p50 / p99, ms |
|---|---|---|---|
| control: same read and Parquet write, nothing revealed | **1,085,483** | — | — |
| card numbers (Custody) and sealed column (Keyring), defaults before this work: 2 in flight | 150,802 | 301,604 | 28 / 55 · 17 / 35 |
| both, 8 in flight (the new default), gateway fetch 4,096 | **273,138** | **546,277** | 54 / 132 · 30 / 121 |
| both, best seen: batch 16,384, 16 in flight | 297,322 | 594,643 | 273 / 717 · 368 / 1,262 |
| card numbers alone, 8 in flight | 347,385 | 347,385 | 77 / 164 |
| sealed column alone, 8 in flight | 377,900 | 377,900 | 52 / 161 |
| 1M rows: control | 961,166 | — | — |
| 1M rows: both, 8 in flight | 236,145 | 472,290 | 47 / 175 · 35 / 114 |
| 1M rows: card alone · sealed alone | 313,473 · 304,909 | | |

Values/s counts each revealed cell: a row of the "both" runs reveals two.
Latency is the vault's own, from the `duration` on each audit line (Custody
first, then Keyring). All 31 runs are in [`summary.tsv`](summary.tsv), with the
CPU of every vault process.

**Audit reconciled on every run.** For each run, the vaults' `"msg":"reveal"`
lines carrying the run's id were summed and matched to the engine's own counts
(the run result's `reveal` entries): allowed lines equal the engine's requests,
their `requested` and `returned` equal the values it sent, every row of the
table was revealed, and no line was refused or failed. A run as a principal
with no grant (`marketing/campaigns`) failed `REVEAL_REFUSED` (HTTP 403,
`no-grant`), each attempt on the gateway's audit as `refused`.

## What sets the rate

**Before the fix, the engine.** artio-etl revealed one batch at a time and one
column after the other, so a vault sat idle while the other answered, while the
source decoded the next batch and while the target wrote. More requests in
flight could not help: 8 and 16 in flight gave 194k and 197k rows/s. The engine
now reads ahead and reveals up to `max(2, concurrency)` batches at once, their
columns in parallel, handing them on in order (artio-etl
`internal/reveal/stream.go`):

| 10M rows, both columns, gateway fetch 4,096 | serial engine | pipelined engine |
|---|---|---|
| 2 in flight | 139,395 | 150,802 |
| 8 in flight | 194,214 | **273,138** (+41%) |
| 16 in flight | 196,547 | 286,015 |

**Then a default that serialises.** Two requests in flight, across both
vaults, left them waiting on each other's round trips. The rate rose to eight
and then stopped, while answer times kept climbing: the vaults are the limit
past that point. `ARTIO_REVEAL_CONCURRENCY` now defaults to 8.

| in flight (gateway fetch 1,000) | 2 | 4 | 8 | 16 | 32 |
|---|---|---|---|---|---|
| rows/s | 172,655 | 231,963 | 254,363 | 262,383 | 266,622 |
| Custody p50, ms | 18 | 31 | 64 | 130 | 271 |

**Then the vault hosts' CPU.** With eight in flight, each vault host was at
the four CPUs its container was given. Revealing card numbers alone, Custody's
gateway, vaultsvc and Postgres used 3.1 cores for 347k cards/s, about 9 µs of
CPU per card: the gateway 0.8 (a third of it decoding JSON),
vaultsvc 0.7 (AES-GCM-SIV and allocation), Postgres 1.6 (the token lookups).
Keyring alone used 3.1 cores for 378k values/s: artio-keyringd 2.4, of which
27% was garbage collection over its in-memory subject index, and Postgres 0.7.
These per-value costs, not the container's ceiling, are what carry to larger
hardware.

**Request size is a small lever here.** Values per engine request (1,024 to
65,536) moved the rate by 20% at most and stretched answer times tenfold. The
gateway's fetch to vaultsvc mattered more: 250 tokens per fetch revealed 264k
cards/s, 1,000 (the gateway's default) 318k, 4,096 350k. The estate now sends
an engine's whole request in one fetch (`REVEAL_UPSTREAM_BATCH` and
`REVEAL_FETCH_MAX` 4,096). Fetches in flight per request (1, 4, 16) made no
difference: the gateway was CPU-bound, not waiting.

**Two jobs at once share the vaults.** On the final release, one job on the
target and one on the source host (reading a copy of the target's catalog),
both revealing the same 1M-row table, ran at 131k and 137k rows/s, 268k
together, against 222k for one alone: a shared resource, the vault hosts'
CPU, not a per-pipeline limit. Both reconciled.

## Not run: 100M

The extract that writes the 100M-row table mints 40M card tokens and 30M
subject keys. At 10M (4M cards, 3M subjects) the tokenize service held 1.96 GB
and artio-keyringd 6.4 GB, both in locked memory; ten times that does not fit a
32 GB machine that had about 5 GB free with the estate up. The leased session
runs it (estate-lab session plan).

## Method

**Estate.** The installer estate (`release/estate`, ADR 0004 support added
here), rehearsed with `rehearse-lxd.sh` on one Linux machine: AMD Ryzen 7
7735HS (8 cores, 16 threads), 32 GB, NVMe, Ubuntu 24.04, LXD containers. Six
hosts, each role alone: Keyring and its standby (which also ran Orchestra on
k3s), Custody and its standby, an EBCDIC source and the target (SeaweedFS S3,
the SQLite Iceberg catalog). Four CPUs per container; memory 9 GB for Keyring,
7 GB for Custody, 6 GB for the target, 5 GB for the rest. Both vaults with
synchronous standbys, mutual TLS everywhere, GOGC=800 on the vault services.
Containers share the machine's cores, so these are rehearsal numbers: the
shapes and the per-value costs carry, the totals do not.

**Data.** `rehearse-lxd.sh smoke` on the source: the 100-column wide EBCDIC
record (`docs/measurements/100m-ebcdic/harness`), 1M and 10M rows, 40% as many
distinct cards and 30% as many customers, tokenised and encrypted through both
vaults by artio-extract and committed to Iceberg (`bench.r1m_src1`,
`bench.r10m_src1`).

**Run.** `estate.sh reveal tgt <table> <label> <both|card|subject|none>`, one
run per line of [`harness/runs.txt`](harness/runs.txt) through
[`harness/sweep.sh`](harness/sweep.sh). Each run: Orchestra's issuer signs a
workload token for `estate/reveal`; artio-etl's Go engine reads the six columns
every source kind writes (`cust_id`, `card_number`, `ssn`, `phone`, `txt_01`,
`txt_02`) and writes Parquet, revealing `card_number` through Custody
(`vault-token`, class `pci`) and `txt_01` through Keyring (`encrypt` under
`holder:<cust_id>`, class `pii`), or neither for the control. The vault hosts'
process CPU is sampled every second from `/proc`. Rows/s is rows over the
engine's wall time, start-up included. The "serial engine" rows ran the
previous artio-etl binary on the same estate, back to back with the pipelined
one. In every revealing run the engine used at most 1.1 cores of the
target's four.

## Repeating it at scale

The leased-server session repeats this table with the same commands on the
11-box layout: the control, 1M, 10M and 100M, each vault alone and both, one
reveal job and then one per source host at once, with the vault processes
profiled (`/debug/pprof/profile` on the custody admin ports and Keyring's)
during the 8-in-flight run.
