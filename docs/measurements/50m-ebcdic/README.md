# Fifty million records, wide EBCDIC, FF1 and snook-custody

What a mainframe extract costs when both protections are applied, and what
happened when the decode was allowed to use more than one core.

Machine: 12-core Apple Silicon, 24GiB, macOS. Every figure carries CPU time and
parallelism beside wall clock, because wall clock alone cannot tell a change
that used more of the machine from a machine that was busy with something else.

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

**Where the minting time actually goes.** Batches reaching the vault are **2048
rows**, set by gomainframe's 1MiB record-reader buffer (`bufio.NewReaderSize(r,
1<<20)` at 489 bytes a record), not by the configured `BatchSize` of 8192 and
nowhere near the design's "commits amortized once per batch, 100k+ rows" at
line 387. That is a synchronous replication round trip every 2048 rows, ~50x
more often than the design assumes.

And the decode parallelism that helps everywhere else hurts here: with 8
workers there are 8 concurrent assign transactions against one synchronously
replicated primary, and per-batch server duration went from 0.7-1.4s to
9-13.5s. 1M assigns took ~180s, about 5,500 rows/s, against 210,000 rows/s on
the resolve path.

Measured against a vault already holding ~32.9M tokens in 5.7GB, so index depth
is part of these numbers.

## Still to do

- **Raise the commit batch.** The largest gap between the design and what runs:
  2048 rows per synchronous commit against the design's stated 100k+. Fixing it
  means either a larger record-reader buffer or accumulating several reader
  batches before the vault call.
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

```sh
go build -o gen harness/main.go
./gen -rows 50000000 -cards 1000000 -data big.dat -copybook cust.cpy
```
