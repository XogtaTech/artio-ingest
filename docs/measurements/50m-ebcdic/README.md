# Fifty million records, wide EBCDIC, FF1 and snook-custody

*Recorded before the 25 November 2026 rename to Artio: snook is now artio-ingest (snook-extract is artio-extract, and so on), snooketl is artio-etl, raaga is artio-orchestra and keyvaultd is artio-keyringd. The files are kept as they were produced.*

What a mainframe extract costs when both protections are applied, and what
happened when the decode was allowed to use more than one core.

Machine: 12-core Apple Silicon, 24GiB, macOS. Every figure carries CPU time and
parallelism beside wall clock, because wall clock alone cannot tell a change
that used more of the machine from a machine that was busy with something else.

## Finalized: what to do

Settled by measurement, in the order the numbers justify — **on this machine**:
12 cores, 24GiB, NVMe, with the whole stack including both Postgres nodes inside
a 15.58GiB Docker VM. Every number below is a reading taken there, not a
constant. On a bigger server the settings move; the section after this one says
which ones and which findings do not.

| do | why | measured |
|---|---|---|
| `decode_workers: 8` on fixed-length sources | the decode was one core of twelve | 1056s → 258s, **4.1x** |
| `shard_bytes: 134217728` with it | bounds residency; the two compose now | 1031 MiB → 421 MiB at 20M rows, and flat as the file grows |
| `batch_rows: 32768` where memory allows | fewer, larger vault round trips | 13% on resolve, for 2.1x memory |
| overlap the extract stages | read, tokenize and write were serial | 1180ms → 697ms, CPU flat |
| leave `vault_concurrency` at 4 | raising it spends CPU for nothing | 16 and 32 no better than 4 |
| leave `batch_rows` below 100k | benefit saturates by 32k | 100k slower than 32k at 2.9x its memory |
| leave `shared_buffers` at 3GB | nothing to cache that is not cached; 7GB drops the standby | 19% slower on resolve, vault refuses writes at 7GB |
| do not fan out the assign path | 8 workers = 8 concurrent assigns | per-batch 0.7-1.4s → 9-13.5s |
| do not build parallel sync streams | the standby is idle | 60/60 samples waiting for WAL, 0ms lag |

Fixed on the way, each with a test:

- **`vault_concurrency` was not a budget.** The in-flight gate was per call, so
  eight decode workers put 32 requests on a vault told 4. It is the one budget
  that is load on somebody else's service.
- **The retry budget could not survive a restart.** 3 attempts over 0.75s
  against a service that takes 7.3s to come back. Now ~30s of patience.
- **A run that transmitted no lineage reported success.** Now says so.

Still open, and deliberately not guessed at:

- **Caching the working set needs a bigger host.** 10.9GB against a 15.58GiB VM
  that also holds the standby and everything else.
- **The minting path cannot be A/B'd on this database.** An identical run was
  11x slower 25 minutes later; it needs a restore between arms.
- **A contract cannot say that lineage is expected.** Tokenization fails closed
  without its vault; lineage has no equivalent declaration.

## What travels to a bigger server, and what does not

The settings above are readings on a 12-core laptop whose Docker VM holds the
whole stack. Move to a real server and some of them are wrong. The distinction
worth keeping is between a *number*, which is a property of the machine, and a
*shape*, which is a property of the system.

**Re-measure these. They are numbers.**

| setting | scales with | what changes on a bigger box |
|---|---|---|
| `decode_workers: 8` | core count | 8 saturated 12 cores. More cores should take more workers; the curve flattened at 8 here only because there were 12 |
| `batch_rows: 32768` | memory per worker | a batch is held once per worker, so headroom decides this. 100k lost on *this* host because 2.5GB across 8 workers was most of what was free |
| `shard_bytes: 128MiB` | memory, and object-store preference | unchanged as a default, but a host with room can afford larger shards and fewer objects |
| `shared_buffers: 3GB` | host RAM vs working set | the finding here was "do not raise it", and that is entirely about a 15.58GiB VM holding a 10.9GB working set plus both Postgres nodes. On a server with real memory, caching the working set is exactly the right move and this reverses |
| `vault_concurrency: 4` | the **vault's** capacity | the one number that is not about this host at all. It moves when the vault moves, not when the client does |

**These hold. They are shapes.**

- **The decode is the run**, and it is divisible arithmetically for fixed-length
  records. That is a property of the file format, not of the CPU.
- **The benefit of a larger batch saturates well before 100k**, because what it
  buys is fewer round trips and that is a curve with a knee, not a slope. Where
  the knee sits will move; that there is one will not.
- **The assign path does not want fan-out.** Concurrent assigns contend on one
  synchronously replicated primary. More client cores make that worse, not
  better.
- **Partitions are not replication streams.** One WAL per cluster is a Postgres
  fact, and the three couplings that block sharding the vault — independent
  partition keys, the global `UNIQUE(token)` on the vault primary key, and the
  single `token_id` sequence — are design, not sizing.
- **Everything found by reading rather than timing.** The concurrency budget
  that was per call, the retry window shorter than a restart, the run that
  reported success for transmitting nothing, the destination checked after the
  work, scd2 that could never run. None of those are measurements; they are the
  same on any hardware.

**And the method transfers even where the numbers do not.** Record CPU time
beside wall clock, keep a control arm, and distrust a comparison whose control
drifted — that is what caught the 11x degradation that made the minting numbers
meaningless, and it will catch the equivalent on a bigger box.

## Can the UI author this pipeline?

Yes, now. Audited field by field against what this 50M run actually used:

| what the pipeline needs | where |
|---|---|
| copybook, code page, encoding, ASCII charset, positional layout | Sources |
| 100 discovered fields, renames, skips, added constants | Mapping |
| `card_number` → vault-token, `ssn`/`phone` → FF1 with tweak scope | Classify |
| PCI without a licence → downgrade, acknowledged and reported | Classify |
| shard size, tokenize workers, vault requests in flight | Contract |
| **decode workers, batch size, values per vault request** | Contract — added here |
| destination catalog, table, load mode, landed prefix | Destination |
| DQ rules, schema-check and drift policy | Contract |

The three budgets in bold were CLI-only: the settings with the largest measured
effect on a run were the three a contract could not express and nobody could
review. They now travel UI → API → contract → runner → extract, with validation
that names the setting and the range.

The one thing still not authorable anywhere is the **OpenLineage collector**,
which is environment-only. That is why 113 runs emitted nothing and said they
had worked.

## The file

A hundred fields, 489 bytes a record, cp037, fixed framing:

| fields | picture |
|---|---|
| 1 | `PIC 9(10)` customer id |
| 3 | `PIC X(9..16)` the protected columns |
| 30 | `PIC X(6)` |
| 40 | `PIC 9(4)` |
| 26 | `PIC S9(5)V9(2) COMP-3` |

50,000,000 records is 24.45GB. **A million distinct card numbers, not fifty
million** — a file where every card differs is a file no issuer has ever had,
and it would make the vault mint where it should resolve, which is a different
and much slower path with a different limit (Postgres, not us).

`harness/main.go` emits the copybook and the data from one table, because a
copybook that disagrees with its file by one byte decodes every field after the
first into plausible-looking rubbish and reports nothing.

## The protections, which are not the same thing

| column | mode | before | after |
|---|---|---|---|
| ssn | FF1 | `690415876` | `452031252` |
| phone | FF1 | `3309322609` | `1805979323` |
| card_number | snook-custody | `4111111111110000` | `ea01f46dd95d3094` |

FF1 preserves the format and is reversible with the key. A custody token is a
64-bit surrogate that preserves nothing and is irreversible without the vault.

Both are applied **in one stream**, inside the decode, so a protected value
exists in the clear only in the batch being held and never reaches a file — not
even the one that stays on this machine. Splitting the work into
decode-then-tokenize writes cleartext PANs to disk, which is what the single
stream exists to prevent.

## Results

### Parallel decode

50M rows, FF1 on two columns (`logs/run50m.log`):

| decode-workers | wall | cpu | par | rows/s | peak rss |
|---|---|---|---|---|---|
| 1 | 1056s | 2069s | 1.96x | 47,342 | 1.31 GB |
| 8 | **258s** | 2404s | **9.33x** | 194,079 | 2.11 GB |
| 12 | 260s | 2695s | 10.37x | 192,391 | 2.10 GB |

All three wrote exactly 50,000,000 rows, within 600KB of each other.

5M rows, FF1 **and** custody tokenization in one stream (`logs/stream.log`):

| decode-workers | vault-concurrency | wall | par | rows/s | peak rss |
|---|---|---|---|---|---|
| 1 | 4 | 110.0s | 1.71x | 45,472 | 218 MB |
| 8 | 4 | **23.7s** | **7.90x** | 210,614 | 532 MB |
| 8 | 16 | 27.7s | 6.89x | 180,310 | 539 MB |
| 8 | 32 | 25.7s | 7.71x | 194,856 | 506 MB |
| 12 | 32 | 23.9s | 8.63x | 209,205 | 774 MB |

**4.63x**, and the vault was never the bottleneck. Raising its concurrency past
the default of four spends CPU to arrive at the same wall clock — on the resolve
path, which is the steady state for every reload after the first.

FF1 is not where the time goes either: the same 1M-row file took 20.6s with
three enciphered columns and 19.4s with none, so **FF1 is 6% of the run**.

### Memory

`logs/scale.log`, 8 workers, one stream:

| rows | peak rss |
|---|---|
| 1,000,000 | 346 MiB |
| 5,000,000 | 489 MiB |
| 10,000,000 | 709 MiB |
| 20,000,000 | 1031 MiB |

About **33 MiB per million rows, linear** — residency is a function of the file
rather than of the batch in hand. The model predicts 1950 MiB at 50M; the 50M
run measured 2111 MiB.

**A hypothesis that was wrong** (`logs/mem.log`). arrow-go's default
`MaxRowGroupLength` is 67,108,864 rows, so every file here is one row group, and
the obvious reading is that the writer holds its columns until the group closes.
Bounding the group to 131,072 rows changed nothing: 221 -> 216 MiB at one worker,
505 -> 514 MiB at eight, no change in wall clock. Recorded because a document
that only kept the correct guesses would suggest the cause was obvious.

**What does bound it** (`logs/shardmem.log`), 10M rows, one worker:

| output | wall | peak rss | files |
|---|---|---|---|
| one output | 219.8s | 331 MiB | 1 |
| `-shard-bytes 256MiB` | 222.0s | **108 MiB** | 23 |
| `-shard-bytes 64MiB` | 221.0s | 101 MiB | 94 |

3.1x less memory at no cost in time. 256MiB is where it stops paying.

### Both at once

`-decode-workers` and `-shard-bytes` were mutually exclusive, so the speed and
the bounded memory could not be had together. Ranges are now sized from the
shard target and run through a pool, so only `workers` outputs are ever open
however many parts there are (`logs/both.log`, 10M rows):

| config | wall | peak rss | parts |
|---|---|---|---|
| 8 workers, one output | 51.1s | 633 MiB | 8 |
| 1 worker, 256MiB shards | 222.5s | 103 MiB | 23 |
| 8 workers, 256MiB shards | 51.9s | 524 MiB | 19 |
| **8 workers, 128MiB shards** | **49.5s** | **440 MiB** | 37 |

440 MiB rather than 103 MiB because eight writers are open instead of one —
about 55 MiB each, which is arithmetic rather than a defect.

**And it is now bounded, not merely smaller** (`logs/bound.log`), which was the
claim worth proving:

| rows | before | 8 workers, 128MiB shards |
|---|---|---|
| 5M | 489 MiB | 407 MiB |
| 10M | 709 MiB | 416 MiB |
| 20M | 1031 MiB | 421 MiB |

14 MiB across a file four times the size, against 542 MiB before. The largest
file the pipeline can take is no longer a function of the host.

Range boundaries depend only on the file size and the shard target, never on
the worker count, so the output does not depend on how much of the machine it
was given: at 200k rows, 4 workers and 8 produce the same 24 parts with the
same digests and the same row counts.

### The stall

A batch-path run spent **68% of its elapsed time in three stalls**, the longest
255s, while every server-side number looked healthy. A goroutine dump put the
client in `net/http` waiting on the response; the cause was two layers down
(`logs/tok-pg.log`):

```
20:39:11  checkpoint complete: wrote 293720 buffers (74.7%);
          write=289.135 s, total=289.897 s
20:38:52  standby "standby1" is now a synchronous standby with priority 1
```

Assignment is gated on synchronous replication. Under the minting load Postgres
ran a 290-second checkpoint, the synchronous standby dropped out, and every
commit blocked until it returned — the 255-second stall ended one second after
that rejoin. The engine's own `duration=` metric starts after the wait, so it
reported 1.5s for batches the client waited 255s for.

## The synchronous commit, and which wait is being paid

DR is not negotiable: a token handed to a file before its assignment is durable
off the box is an orphan waiting for a failover, and a PAN that can never be
detokenized is not recoverable by backfill because the mapping never existed
anywhere else. So a commit that blocks while the standby is absent is the
system refusing to create that orphan, and must not be "fixed" by removing the
block.

What can be examined is which wait is being paid. Sampled every 500ms through a
half-minting run (`logs/repl_samples.csv`):

| lag | median | p95 | max |
|---|---|---|---|
| write_lag — standby's OS has it | 7.3 ms | 56.6 ms | 209 ms |
| flush_lag — standby has fsynced it (`on`) | 12.1 ms | 100.7 ms | 209 ms |
| replay_lag — standby has replayed it (`remote_apply`) | 44.3 ms | 182.5 ms | 349 ms |

Replay is 3.7x the flush latency, and nothing in this system reads the standby
— both service DSNs point at the primary and the standby exists to be promoted.
`on` waits for the standby's fsync, which is what makes promotion safe;
`remote_apply` additionally waits for replay, which matters only to queries on
the standby. Replay is single-threaded there, so under bulk insert with three
B-tree indexes per `pan_index` partition it is the slowest link, and
`remote_apply` couples every client commit to it.
`pgstore.ReplicationStatus.Enforcing()` already accepts `on`, so this is a
configuration change and not a code one.

**One level in the accepted list does not meet the requirement.** `Enforcing()`
accepts `remote_write`, and the design recommends it at line 387.
`remote_write` guarantees only that the standby's *OS buffers* hold the WAL; a
standby OS crash loses it, which is exactly the orphaned-token case section 9
exists to prevent. `on` is the correct floor.

**But it is not the lever that makes minting fast, and the end-to-end A/B could
not measure it at all.** Four runs of 1M never-before-seen cards, in order
(`logs/ab.log`, `logs/ab2.log`):

| # | synchronous_commit | wall |
|---|---|---|
| 1 | remote_apply | 169.5s |
| 2 | remote_apply | 187.2s |
| 3 | **on** | 187.6s |
| 4 | remote_apply | 264.1s |

Taken naively, run 3 against run 4 says `on` is 29% faster. It says nothing of
the kind: **every run is slower than the one before it whatever the setting
was**, because each arm adds a million rows to an index that grew from about
29M to 33M over the sequence, and the service restart between arms clears its
in-memory shard state. Runs 2 and 3 are adjacent and differ by 0.2%.

The arithmetic agrees rather than contradicting the lag data: at 2048 rows per
commit, 1M rows is 488 commits, and 488 x (44.3 - 12.1) ms is about 16s of a
180s run — 9%, under a drift larger than the effect. Measuring this properly
needs a restored database per arm and several repeats, which is worth doing
before anyone claims a number for it.

`on` is worth taking because it is free, safe, and removes the coupling to
single-threaded replay under stress. It is not where the minting time goes.

**Where the minting time actually goes — and it is not replication.** Sampling
`pg_stat_activity` 360 times through a default-configuration minting run:

| wait | samples | share |
|---|---|---|
| IO/DataFileRead | 291 | **81%** |
| running | 67 | 19% |
| IPC/SyncRep | 1 | 0.3% |
| IO/DataFileExtend | 1 | 0.3% |

The assign path is **four-fifths blocked on reading data pages** — index
lookups against a `pan_index` of 5.7GB with `shared_buffers` at 3GB, so a
lookup misses cache and goes to disk. Synchronous replication is one sample in
three hundred and sixty. That is the honest answer to "speed the sync up": on
this workload the sync is not what anybody is waiting for, and the earlier A/B
failing to find a difference was not a measurement problem.

It also corrects an earlier guess in this document. The 2048-row batches are
not the record reader's 1MiB buffer: `tokclient.plan()` divides a batch to use
the configured concurrency, so 8192 rows at concurrency 4 becomes four requests
of 2048. The number was right and the cause was wrong.

**Batches reaching the vault are 2048 rows**, against the "commits amortized
once per batch, 100k+ rows" that design line 387 rests its "costs effectively
nothing" on — a synchronous commit every 2048 rows, ~50x more often than the
design assumes. `-batch-rows` and `-vault-window` now set it; verified at the
engine as `rows=100000 assigned=100000` per request.

**And the concurrency budget was not bounding anything.** `tokclient`'s
in-flight gate was created inside `Tokenize`, one per call. With one goroutine
feeding the stage that is the same as a client-wide gate; with eight decode
workers it is eight gates, and a run told `-vault-concurrency 4` put **32
requests** on the vault. The contract calls this "the load we put on somebody
else's service… a bulk load that helps itself to all of it is a bulk load that
takes down payments", so this is a safety bug rather than a tuning one. The
gate is now on the client, and a test fails without the fix with "32 requests
were in flight at once against a budget of 4".

And the decode parallelism that helps everywhere else hurts here: with 8
workers there are 8 concurrent assign transactions against one synchronously
replicated primary, and per-batch server duration went from 0.7-1.4s to
9-13.5s. 1M assigns took ~180s, about 5,500 rows/s, against 210,000 rows/s on
the resolve path.

Measured against a vault already holding ~32.9M tokens in 5.7GB, so index depth
is part of these numbers.

## The 100k batch, and why the minting path could not measure it

`-batch-rows` and `-vault-window` now set the commit granularity, and the
engine confirms it: `rows=100000 assigned=100000` per request instead of
`rows=2048`. What they are worth on the minting path is unknown, and this
database can no longer answer it.

The sweep ran four arms of 1M never-before-seen cards, with the baseline
repeated at the end precisely to catch drift (`logs/batch.log`):

| arm | configuration | wall | peak rss |
|---|---|---|---|
| A | default (commit every 2048) | 220.1s | 287 MiB |
| B | batch 100k, window 100k, conc 1, 8 workers | 183.9s | 1794 MiB |
| C | batch 100k, window 100k, conc 1, 1 worker | 291.5s | 425 MiB |
| A' | default again | **abandoned** | — |

A' is the result. Running the *same configuration as A*, twenty-five minutes
and 3.6M tokens later, it managed **417,792 rows in 17 minutes — 410 rows/s
against A's 4,545**. Eleven times slower, same flags, same data shape. It was
killed rather than left to finish.

So A, B and C are not comparable to each other and nothing should be concluded
from B being 36s faster than A. What the arms do show, because they are
internal to a single run rather than across runs:

- **The memory cost is real and large.** A 100k-row Arrow batch of a hundred
  columns, times eight decode workers, is 1794 MiB against 287 MiB — 6.3x, and
  it undoes the bounded-memory work in the same tree.
- **The design's own shape is the slow one here.** Arm C is exactly line 387's
  arrangement, one commit per 100k rows, ten requests for a million rows. It
  was the slowest of the three, because a single vault request in flight costs
  the decode parallelism and buys nothing the bottleneck cares about.

Measuring this properly needs a database restored to a known size between arms.
Until then, no number for the minting path should be quoted from here.

## Where the batch size could be measured

The resolve path does not drift: every card is already in the vault, so these
runs insert nothing, grow no index and leave the database as they found it. It
is also the steady state — every reload after the first is this path. Two full
sweeps of 5M rows, all with the concurrency gate fixed (`logs/resolve1.log`,
`logs/resolve2.log`):

| configuration | run 1 | run 2 | mean | peak rss |
|---|---|---|---|---|
| default (8192) | 24.68s | 24.76s / 25.03s | **24.8s** | 415 MiB |
| batch 32k, window 32k | 21.35s | 21.94s | **21.6s** | 872 MiB |
| batch 100k, window 100k | 21.67s | 22.92s | 22.3s | **2535 MiB** |

The three warm default arms agree within 1.4%, so this resolves a 13% effect
comfortably. (A fourth default arm, the very first of run 1, came in at 29.60s
on a cold cache and is excluded for that reason rather than quietly averaged
in.)

**100k is the wrong number.** The benefit saturates by 32k, 100k is fractionally
slower than 32k, and it costs 2.9x 32k's memory and 6.1x the default's. A
hundred thousand rows of a hundred columns is 2.5GB resident across eight decode
workers, which undoes the bounded-memory work in the same tree for a gain that
was already collected at a third of the size.

**32k is worth having and is not the default.** 13% for 2.1x memory is a trade
an operator should make deliberately — the same argument the contract makes for
every other budget here — so both settings exist and neither default moves.

## shared_buffers: do not raise it on this host

The reasoning was sound and the measurement disagreed twice.

**On the resolve path it is 19% slower** (`logs/sb.log`), and the counter says
why: physical index reads stayed at exactly 7,195,735 across every arm, before
and after. The resolve path touches a million hot cards that already fit in
3GB, so it reads nothing from disk and there is no miss for a bigger cache to
fix — only 4GB less memory for everything else on a 15.58GiB VM that also hosts
the extract process and every other container.

| shared_buffers | wall (5M rows, resolve) | physical index reads |
|---|---|---|
| 3GB | 25.07s, 25.40s | 0 added |
| 7GB | 29.92s, 30.31s | 0 added |

**On the minting path it breaks the stack.** That is where the misses are — one
valid arm at 3GB cost **1,026,218 physical block reads per million rows minted**,
which is the 81% `IO/DataFileRead` in another form. But at 7GB every arm failed:

```
vault error 500: batch assignment refused, replication not enforced:
no standby is connected
```

7GB on the primary plus 3GB on the standby plus ~6.5GiB of other containers
does not fit in a 15.58GiB VM. The standby loses its replication connection,
and because assignment is correctly gated on a live standby the vault refuses
every write. The DR guarantee turns a memory misconfiguration into a hard stop —
which is right, and makes the setting actively dangerous here rather than merely
unhelpful.

The working set is 10.9GB (pan_index 6.5, vault 4.4). It cannot be cached on a
VM this size while the standby and the rest of the stack live in it too.
**Caching the working set is a bigger-host problem, not a settings problem.**

Two harness bugs of mine are worth recording, because the first one produced
four clean-looking arms that had measured nothing: the script read a row count
out of a stale manifest from a different experiment instead of checking the exit
status, and it decided the service was healthy by grepping the log tail for
"listening" — a line the *previous* start had left there. Both fixed; the second
attempt reports failures as failures.

## Streaming or parallel sync: there is nothing to speed up

The idea was N parallel replication streams, one per shard. Two facts settle it.

**Partitions are not streams.** Postgres has one WAL per cluster. `pan_index`
and `vault` already have 64 partitions each and they all share one WAL, one
walsender, one synchronous wait and one checkpointer, so partitioning buys
exactly zero replication parallelism. Real parallel sync needs N Postgres
clusters, and three deliberate couplings block that: the two tables are
partitioned on *independent* keys (`pan_hmac` and `token`, unlinkable on
purpose, so no shard key makes a transaction local); the global `UNIQUE(token)`
backstop lives on the vault primary key *because* token is that table's
partition key; and `token_id` "must come from a single sequence" for the delta
watermark.

**And the standby is not busy.** Sampled under a real minting load:

| measurement | result |
|---|---|
| startup process wait event | `Activity/RecoveryWalStream` — **60 of 60 samples** |
| flush_lag / replay_lag | 0.0 ms median and max, 25 samples |
| bytes behind | 0.00 MiB median and max |

`Activity/RecoveryWalStream` is the recovery process **idle, waiting for WAL to
arrive**. It is not I/O bound and not CPU bound; it has nothing to do. So
parallel apply, logical replication with a publication per shard, or tuning
`recovery_prefetch` — which is already `try` — would all be optimising a process
that is already waiting.

The earlier replay_lag of 44.3 ms was measured while the client had 32 requests
in flight against a budget of 4, which was the concurrency bug. With the gate
fixed the lag is zero.

If the goal is a shorter synchronous wait, the lever remains
`synchronous_commit = on` — stop waiting for *apply*, keep waiting for the
standby's *fsync*, which is what makes promotion safe. Not more apply streams.

## Still to do

- **Use `-batch-rows 32768 -vault-window 32768`** where the memory is
  affordable: 13% on the resolve path, measured twice against a control that
  agrees within 1.4%. Not 100k — that is slower and costs three times as much.
- **Give the minting path its own settings.** `-decode-workers 8` is worth
  4.6x on decode and costs an order of magnitude on minting, and nothing in the
  tool says so.
- **Fix the working set before anything else — on a bigger host.** 81% of the
  minting run is `IO/DataFileRead` against a 10.9GB working set with 3GB of
  `shared_buffers`. Raising `shared_buffers` on *this* host is measurably worse
  and destabilises the standby; the fix is memory the VM does not have.
- **The inline retry budget cannot survive an engine restart.** `tokclient` had
  3 attempts over 0.75s against a service that takes 7.3s to rebuild its delta
  and refuses to start before a standby returns. Raised to 6 attempts doubling
  to a 8s ceiling, ~30s of patience. Reproduced by accident twice while
  measuring.
- **Do not fan out the assign path.** `-decode-workers` is worth 4.6x on decode
  and costs an order of magnitude on minting. The two paths want opposite
  settings, and nothing currently says so.
- **`synchronous_commit = on`** — free, safe, and decouples commits from
  single-threaded replay. Not for the wall clock; the effect is below noise.
- **Drop `remote_write` from `Enforcing()`'s accepted list.** A safety change.
- **Quorum, `ANY 1 (standby1, standby2)`.** Keeps the guarantee while removing
  the single point that turns a standby blip into a 255-second stall.
- **`wal_compression` is off**, with `full_page_writes` on and three B-tree
  indexes per partition.
- **Report total latency from the engine**, not only the part after the queue.
- **Tune the checkpoint.** 290 seconds writing three-quarters of shared buffers
  is what pushed the standby out.

## Reproducing

`harness/` holds the generator and the scripts. They read `SNOOK_FPE_KEY`,
`SNOOK_VAULT_AUTH` and `TOKENIZE_BATCH_CREDENTIAL` from the environment and
refuse to run without them.

Two things to know before running them elsewhere. The scripts are pinned to
the machine they ran on: each begins with a `cd` into a scratch directory
and calls the binaries it finds there (`./snook-extract`,
`./snook-extract-new`, `./filetokenize`, the last from snook-custody), so
those lines need editing for another checkout. And the flag names are the
ones that were current: snook-extract has since renamed `-vault-concurrency`
to `-custody-concurrency`, and `-shard-bytes` takes a byte count (the
`256MiB` and `64MiB` labels above were run as `268435456` and `67108864`).

```sh
go build -o gen harness/main.go
./gen -rows 50000000 -cards 1000000 -data big.dat -copybook cust.cpy
```
