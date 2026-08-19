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

## Still to do

- **Let each decode worker roll its own shards.** `-decode-workers` and
  `-shard-bytes` are currently exclusive, so today you get the 4.6x speed or the
  3x smaller footprint, not both. The fix needs the manifest's per-shard digest
  bookkeeping to become index-addressable rather than append-ordered.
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
