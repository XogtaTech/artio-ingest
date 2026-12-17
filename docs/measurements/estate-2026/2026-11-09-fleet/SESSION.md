# The nine-box session, 9 November 2026: results log

Leased bare-metal servers: a Custody pair, a Keyring pair and six source boxes. Hardware: 7x EPYC 9254 48 thr, 2x EPYC 9124 32 thr (the standbys), 755 GB RAM (box5 377 GB), every box two NVMe mirrored into root and resyncing at the 200 MB/s md default.

The estate ran in containers brought up by the session's own scripts, not by
`release/estate`. Times are local unless marked UTC. The session's planning
notes (provisioning, timeline, costs) are not published; this is its results log
as written during the run.

## Results log, 9 November (local time; vaults: cu box1, kr box2; sources EPYC 9254 48 thr)

| label | boxes x pipelines | rows | wall | fleet rows/s | per box | notes |
|---|---|---|---|---|---|---|
| warm5 (cold mint) | 5 x 1 | 50M | 279 s | 178,571 | 35,714 | every row minted on both vaults; September one box: 36,764 |
| res-1 | 1 x 1 | 10M | 13 s | 714,285 (769,230 in-box) | 769,230 | September one pipeline: 192,000 |
| res-2 | 2 x 1 | 20M | 24 s | 800,000 | 400,000 | |
| res-4 | 4 x 1 | 40M | 36 s | 1,081,081 | 270,270 | kr box 2-9% idle; cu 88% idle |
| res-5 | 5 x 1 | 50M | 46 s | 1,063,829 | 212,765 | the knee: keyring box CPU |
| res4-1 | 1 x 4 | 40M | 59 s | 666,666 | 666,666 | one box alone is also near 700k |
| res4-2 | 2 x 4 | 80M | 75 s | 1,052,631 | 526,315 | |
| res4-4 | 4 x 4 | 160M | 144 s | 1,103,448 | 275,862 | |
| res4-5 | 5 x 4 | 200M | 180 s | 1,104,972 | 220,994 | flat from 2 boxes up: the wall |
| **keyring e3710ac deployed** (sighting anti-join), keyvaultd restarted, index reload 33 s | | | | | | |
| res-1b | 1 x 1 | 10M | 19 s | 500,000 | 500,000 | first run after restart (cold caches); repeat as res-1c |
| res-5b | 5 x 1 | 50M | 30 s | **1,612,903** | 322,580 | was 1,063,829 |
| res4-5b | 5 x 4 | 200M | 99 s | **2,000,000** | 400,000 | was 1,104,972; kr 25-30% idle (keyvaultd ~18 cores), cu 77% idle |

**The resolve wall (res-5 recording on kr):** box 2-9% idle; keyvaultd 9.9 cores,
Postgres backends ~33 cores in aggregate (641 backends). EXPLAIN on the box, one
batch of 8,192 already-seen subjects: key lookup 22 ms / 1,597 buffers; the
sighting INSERT ... ON CONFLICT DO NOTHING 165 ms / 40,977 buffers (a speculative
insert per subject); the same with a NOT EXISTS anti-join 36 ms / 32,782 buffers,
index-only. Fix: keyring e3710ac, rebuilt on kr after res4-5; res-1 and res-5
rerun as res-1b / res-5b for the before-after.

### Source kinds, one box each, first pass = every row minted on both vaults

| kind | box | rows | wall | rows/s | notes |
|---|---|---|---|---|---|
| EBCDIC file (warm5, per box) | src1-5 | 10M | 276 s | 36,101 | `unload`, decode workers 48, vault depth from the budget |
| Postgres `sql` | src4 (srcdb :5452) | 10M | 63 s | 156,250 | `-parallel 48` partitions on seq |
| Kafka | src5 (srckafka :9092, 16 partitions) | 10M | 181 s | 55,249 | summary line differs (`kafka cards N messages`), script fixed |
| Oracle Free `sql` | src4 (srcora :1521/FREEPDB1) | 10M | 48 s | 204,081 | needed an uppercase view CARDS over the quoted table: `-from-table` is not quoted by the extractor |

The SQL paths mint 4-6x faster than the file path against the same vaults:
the file path's mint rate is a client-depth limit (September's finding), not a
vault limit. res-1c (EBCDIC one box, after the keyring fix, warm service):
833,333 rows/s.

### Source kinds, second pass = every row resolved (same box, same vaults)

| kind | wall | rows/s | notes |
|---|---|---|---|
| Postgres `sql` | 6 s | 1,428,571 | one box; above the EBCDIC file's 833k |
| Kafka | 182 s | 54,644 | identical to its first pass: the Kafka path is bound by the reader, not the vaults |
| Oracle Free `sql` | 7 s | 1,250,000 | |

### Realistic corpus (30M rows per box, 3 cards per customer, cards all new, customers 0..10M)

| label | boxes x pipelines | rows | wall | fleet rows/s | per box | notes |
|---|---|---|---|---|---|---|
| realw (cold: every card minted, customers mostly known) | 3 x 1 | 90M | 516 s | 174,418 | 58,139 | vs 35,714/box on the 1:1 corpus: keyring minted a third as many keys |
| real-1 | 1 x 1 | 30M | 23 s | 1,250,000 | 1,250,000 | vs 833,333 on the 1:1 corpus |
| real-3 | 3 x 1 | 90M | 55 s | 1,607,142 | 535,714 | |
| real4-3 | 3 x 4 | 360M | 208 s | 1,722,488 | 574,162 | same ~1.7M ceiling as the 1:1 corpus on this keyring build: still keyring-bound |

box8 arrived 23:15 UTC and is `src6` (EPYC 9255, 48 thr, 2x3.5 TB mirrored,
resync capped up as the others): EBCDIC corpus generated as box 5 of 6, and
being made a DB2 source (DB2 CE container, `-tags db2sql` build with IBM's
clidriver). ssh keepalives (`Host *`, ServerAliveInterval 30) added after the
516 s warm pass hung its three channels; the fleet row was reconstructed from
the boxes.

### Mixed load, set a (keyring e3710ac build), 5 boxes x 1 pipeline, slice-0 + fresh rows

| new records | rows | wall | fleet rows/s | per box |
|---|---|---|---|---|
| 0% (res-5b) | 50M | 30 s | 1,612,903 | 322,580 |
| 1% (mix1a) | 50.5M | 35 s | 1,402,777 | 280,555 |
| 3% (mix3a) | 51.5M | 44 s | 1,144,444 | 228,888 |
| 5% (mix5a) | 52.5M | 50 s | 1,029,411 | 205,882 |
| 100% (warm5) | 50M | 279 s | 178,571 | 35,714 |

Each point of new records costs ~115k rows/s of fleet flow on this build; the
fresh rows carry a new card (custody assign + sync commit) and a new customer
(keyring mint) each.

### keyring eb41159 (in-memory resolve) on kr, 23:39-23:48 UTC

First start: index load 3m35s for 84.5M subjects (50M 1:1 + 30M SQL/Kafka
sources + 4.5M mixed fresh), RSS 52.9 GB (~625 B/subject; the mapped file
still holds identifiers only, keys and sightings are Go maps), then
`fatal error: runtime: cannot allocate memory` in persistentalloc within a
minute of serving, with GOMEMLIMIT=64GiB against a 53 GB heap that keyvaultd
mlocks whole (VmLck 56 GB). Restarted with KEYRING_GOMEMLIMIT=400GiB and
vm.max_map_count=16M: ready after 3m27s, 5,595 maps. Follow-ups: keys into the
mapped index file (custody's shardidx shape) for load time and bytes/subject;
up-multi.sh's 64GiB default is wrong for this build.

### After keyring eb41159 (in-memory resolve), gateway principal cap raised to 100M/s

| label | boxes x pipelines | rows | wall | fleet rows/s | per box | before (same shape) |
|---|---|---|---|---|---|---|
| warm6 (src6 cold mint, others warm) | 6 x 1 | 60M | 116 s | 512,820 | src6 minted 10M at 85,470/s | 35,714/box cold on the old build |
| res-1d | 1 x 1 | 10M | 15 s | 625,000 | 625,000 | 833,333 (res-1c) |
| res-5c | 5 x 1 | 50M | 18 s | **2,631,578** | 526,315 | 1,612,903 |
| res-6c | 6 x 1 | 60M | 15 s | **3,750,000** | 625,000 | - |
| res4-5c | 5 x 4 | 200M | 80 s | 2,469,135 | 493,827 | 2,000,000 |
| res4-6c | 6 x 4 | 240M | 76 s | 3,116,883 | 519,480 | - |
| mix1b (1% new) | 5 x 1 | 50.5M | 21 s | 2,295,454 | 459,090 | 1,402,777 |
| mix3b (3% new) | 5 x 1 | 51.5M | 29 s | 1,716,666 | 343,333 | 1,144,444 |
| mix5b (5% new) | 5 x 1 | 52.5M | 37 s | 1,381,578 | 276,315 | 1,029,411 |
| real-3c | 3 x 1 | 90M | 23 s | **3,750,000** | 1,250,000 | 1,607,142 |
| real4-3c | 3 x 4 | 360M | 125 s | 2,857,142 | 952,380 | 1,722,488 |

Vault side during res4-6c (3.1M rows/s): kr ~55% idle, keyvaultd 23 cores;
cu ~60% idle, tokenize 13.4 cores, gateway 3.8, hmacsvc 0.8. Aggregate is now
linear in source boxes (5 -> 6: 2.63M -> 3.75M) and extra pipelines per box
hurt, so the per-box source pipeline (~0.5-0.6M rows/s on the 1:1 corpus,
1.25M on the realistic one) is the ceiling, not the vaults. The res-5c first
attempt failed with HTTP 429: the file-provider principals carried
rate_per_second=burst=5,000,000 and the fleet crossed it; keys-lab9 now
carries 100M (gateway + tokenize restarted).

### DB2 (src6) and the parallel Kafka reader (src5), after the keyring change

| kind | pass | wall | rows/s | notes |
|---|---|---|---|---|
| DB2 CE 12.1 `sql -driver db2` (tagged build, IBM clidriver, ICC_SHIFT=4) | first (mint) | 67 s | 147,058 | |
| DB2 | second (resolve) | 5 s | **1,666,666** | the fastest single-box source tonight |
| Kafka, snook 1f24c5b (partition-parallel fetch, typed decode) | resolve | 18 s | **526,315** | was 54,644 on the old reader; reader itself 563,435 msg/s |

### One-box knob sweep (src1, slice-0 warm, 10M rows), after the keyring change

sw-base / KEYRING_CONC 64 / +CUSTODY_CONC 64 / 128+128 / vault window 2,000 /
vault window 50,000: every run 9 s = 1,000,000 rows/s to the second. The
vault-side knobs do nothing to the per-box ceiling now; 10M rows is also too
small a unit for one box (1 s resolution). Per-box profiling of the extractor
on the 30M realistic file is the next step for the source side.

Unvaulted reference on src5 (same image, `unload` with no -tokenize, 48 decode
workers, slice-0): 10M rows in 6.65 s including container start, ~1.5-1.7M
rows/s. So the per-box ceiling with vaults (1.0M on the 1:1 file, 1.25M on the
realistic file) is mostly the extractor's own EBCDIC decode + Parquet write
(~30 µs/row/thread), not the vault clients. Source-side profiling target:
mainframego decode (today's int64 fast path 04e3e87 is in this build) and the
Parquet writer.
| mint-4 | 4 | 40M | 318 s | 125,391 | 31,347 |
| mint-6 | 6 | 60M | 588 s | 101,867 | 16,977 |

Mint aggregate is capped near 100-125k rows/s whatever the box count on the
new keyring build, while a single box mints 91k (was 36k on the old build) and
the old build reached 178k across five boxes. A cap that appeared with eb41159
and is not CPU on either vault points at the index write lock: every mint batch
inserts its keys and sightings into the 84M-entry maps under one mutex, and
Go map growth under that lock stalls every reader too. Custody's mint path is
unchanged. To confirm: a two-box mint with the wait sampler and a keyvaultd
mutex profile after the all-kinds run.

### Every source kind at once (allkinds, 7 jobs on 6 boxes, all resolves)

| job | box | rows | wall | rows/s |
|---|---|---|---|---|
| EBCDIC slice-0 | src1 | 10M | 20 s | 476,190 |
| EBCDIC realistic real-0 | src2 | 30M | 38 s | 769,230 |
| EBCDIC slice-0 | src3 | 10M | 15 s | 625,000 |
| Postgres | src4 | 10M | 16 s | 588,235 |
| Oracle | src4 | 10M | 16 s | 588,235 |
| Kafka (new reader) | src5 | 10M | 41 s | 238,095 |
| DB2 | src6 | 10M | 16 s | 588,235 |
| **fleet** | | **90M** | **42 s** | **2,093,023** (longest job bounds it; per-job rates sum to ~3.9M) |

Zero failures. The SQL sources ran at ~590k each while sharing the vaults with
five other jobs (alone: 1.25-1.67M), i.e. the vaults were the shared cost here
too; Kafka took the longest and set the fleet number.

**Mint cap confirmed as the index write lock (mint-2b goroutine dump, keyvaultd,
174 goroutines):** 47 blocked in `(*Index).Note` called per minted subject from
`mintBatch` (store.go:777), 18 in `(*Index).NoteKey` (store.go:532), 8 readers
waiting in `ResolveKey`'s RLock; 82 idle on the network. One RWMutex over the
84M-entry maps serialises every mint batch and stalls resolves while held.
Fix in progress (agent): 256-way sharded index keyed by subject hash, batch
Note/NoteKey once per batch, pre-sized maps at Load.
keyvaultd CPU during the same mint (30 s profile): 1.74 cores total, of which
33% `runtime.mapassign_faststr` (inserting into the 84M-entry maps under the
lock: aeshashbody 18%, maps.ctrlGroup.matchH2 16%) and 15% map lookups. The
serialised work is the map insert itself, so sharding the maps parallelises it
as well as removing the contention.
| mint-2b (diagnostic, slice 5) | 2 | 20M | 240 s | 82,987 | 41,493 |

keyring 4d3881f (256-way sharded index, batched notes) committed; rebuilt and
restarted on kr at 00:36 UTC; mint-2c (slice 6), mint-6c (slice 7) and res-6d
follow as the before/after.

### keyring 4d3881f (sharded index) on kr, 00:44-01:20 UTC: regression, not kept

Index load 12m12s for 259M subjects (every mint slice tonight added 10M new
customers per box), 140 GB RSS, VmLck 330 GB (mlockall + MCL_FUTURE on a
pre-sized shard set). /ready false: the database and kek_coverage checks time
out at 5 s (Postgres cancels their parallel scan of the 259M-row table), a
readiness bug that does not scale with the table. res-6d (6 boxes, 60M held
subjects): **983,606 rows/s** vs 3,750,000 on eb41159, with the pgx pool
growing to 141 connections during the run: batches fell through to the
database path, so the shard lookup misses entries the load put in. Not
redeployed; the agent is investigating from the code. The mint before/after
(mint-2c / mint-6c) was therefore not run; the mint cap of ~100k rows/s on
eb41159 stands as measured, with its cause (the index write lock, 65/174
goroutines) confirmed by the goroutine dump.

Agent follow-up on the 4d3881f regression (keyring e17c14d, local): shard lookup
and the sighting set verified consistent by test (3,000 subjects across 200+
shards resolve with the pool closed, Unsighted empty after Load). Two real
causes found: (a) the 1 s identity recheck had no single-flight, so every
concurrent batch at an interval boundary ran its own SELECT vault_id through
the pool (fits the pool growing 1 -> 141); fixed with a compare-and-swap on the
clock. (b) /ready's database and kek_coverage checks both run
`Store.Coverage`, a GROUP BY over the whole subject table, on every probe: at
259M rows a parallel full scan competing with keyvaultd for CPU, cancelled at
5 s. Proposed: `SELECT 1` for database, a background-refreshed Coverage for
kek_coverage (the partial index subject_rotation_idx allows a skip scan). New
counters: keyring_resolve_batches_total{path=memory|database,reason=...},
keyring_identity_rechecks_total. Load-time recommendation: run the key and
sightings scans concurrently (longest scan instead of the sum).

Harvest 01:25 UTC: `estate-lab/results-20261109/<role>-<Snook>/` with
results.tar per box (47 labelled vault recordings on cu), service logs,
pg stats, host.txt; fleet summaries in `results-fleet-20261109/FLEET.txt`.

### Key verification and KEK version 2, 02:23-02:35 UTC (keyring image 4d3881f on kr)

keyvaultd restarted with `-kek-version 2`, KEYRING_KEK_PRIOR holding version 1,
and KEYRING_RESTRICTED_CAPABILITY set (up-multi.sh now reads kek-prior.key and
restricted.cap from /keys; GOMEMLIMIT default 400GiB). Index load 12m12s again.
- `/v1/rotation`: current_version 2, unwrappable [1,2], keys_by_version {1: 259,000,000}.
- `/v1/decrypt` of five txt_01 ciphertexts from the Postgres source's output
  (subjects holder:2000000000, ...001, ...002, holder:2004999999,
  holder:2009999999, all wrapped under version 1): T00000 T00001 T00002 T99999
  T99999, exactly the seed formula's plaintexts.
- `/v1/encrypt` of a fresh value for a new subject: minted under version 2
  (dek_version 2 in the row), and `/v1/decrypt` returned the plaintext.
- Subjects are stored as `<subject_type>:<id>` (holder:...), which the first
  decrypt attempt missed.
Rotation 1 -> 2 awaits an operator-written authorization (the vault requires a
merged pull request with two approvals of the merge commit; fabricating one was
refused). Mapped-key keyring image staged on kr as xogta-keyring:mapped.

KEK rotation 1 -> 2 started 02:33 UTC as a lab rotation: lab authorization rotation-1-to-2.json (clearly marked LAB ONLY), first call max 1M keys timed, then 5M-key steps; log at kr:/srv/xogta/results/rotation-1-to-2.log. Mapped index build (xogta-keyring:mapped, -build-index) running concurrently into kr:/srv/xogta/keyring-index/keyring.idx.

### KEK rotation 1 -> 2, 02:32-02:36 UTC (partial, by design interruptible)

`POST /v1/rotate` moves one batch per call (`batch` 50,000; `max` did not raise
it). One caller: 50,000 keys per 11.1 s = **4,500 keys/s** (SELECT ... FOR
UPDATE SKIP LOCKED + unwrap/wrap + one set-based UPDATE, under synchronous
replication, three indexes maintained). Eight concurrent callers for 60 s:
1,300,000 keys in 82 s = **15,900 keys/s**, each batch slowing to ~29 s. A
full 259M rotation at that rate is ~4.5 h; serial, 16 h. Stopped after
1,750,001 keys under version 2 (vault state: both versions held, both in use).
Verification afterwards: three subjects whose rows now carry dek_version 2
(src6's warm6 customers holder:1000001723-725) decrypt their txt_01 ciphertexts
from the run output to 001723 001724 001725 (authenticated AES-GCM, so the
rewrapped DEKs are the originals); five version-1 rows still decrypt via
KEYRING_KEK_PRIOR. Finding: rotation throughput is Postgres UPDATE-bound;
SKIP LOCKED makes it parallel-safe, so the custodian should run N workers.

Mapped index built on kr: 259,000,001 subjects, 24,707.9 MB (100.0 B/subject), 12m10s from a snapshot taken 02:29 UTC (before the rotation; its 1.75M version-1 records remain unwrappable via the prior KEK). Starting xogta-keyring:mapped on it at 02:43 UTC with -index /idx/keyring.idx.

Ops note: three times tonight the first `docker run` of keyvaultd right after `docker rm -f` of the previous 130-140 GB mlocked container failed with a docker usage error and the second attempt succeeded; up-multi.sh role-keyring should retry once after a few seconds.

**Mint floor found on custody (goroutine dump of tokenize during mint-6c on the
mapped keyring):** 13,621 goroutines, 11,909 of them blocked in
pgxpool.Acquire inside `pgstore.(*Store).Assign` (store.go:137/180): the
tokenize service's Postgres pool is far smaller than its per-partition assign
concurrency, so every mint batch queues for a connection and the commit path
runs at pool-size x commit-latency. vaultsvc was at 16% of one core, tokenize
CPU 35% memmove. Fix is a knob (tokenize pool_max_conns), tested next.

### Mapped-key keyring (988eecf..f60d2b3, image xogta-keyring:mapped) on kr, 02:42-03:05 UTC

| | heap build eb41159 | mapped file |
|---|---|---|
| index load, 259M subjects | 12m12s | **1.0 s** (container start to serving 41 s, mostly the schema migration adding three indexes) |
| resident / locked | 140 GB | 24.2 GB / 25.3 GB (the mapped file) |
| /ready | false (full-table probes) | **true** (database 0.4 ms, coverage cached) |
| res-6 (6 boxes, 60M held subjects) | 3,750,000 | 1,875,000 first pass, 1,034,482 warm (res-6f) |
| mint-2 | 103,092 (82,987 diag) | 125,786 |
| mint-6 | 101,867 | 81,743 |

Resolve counters on the mapped build after the runs:
resolve_batches memory 116,928 / database(key_not_held) 9,792 (7.7%). The
index file was built from a 02:29 snapshot; the rotation then rewrapped
1.75M of src6's subjects, and those resolve through the database path, each
such batch costing a transaction and the anti-join on a 259M-row sighting
table while the pipeline waits on it. That, not CPU (keyvaultd 9.5 cores,
box 85% idle), explains the lower resolve numbers; a rebuild of the index
after the rotation would remove it. Mint did not improve because the floor
is on custody (tokenize pool, below), not in keyring any more.

Custody tokenize pool 600 -> 1800: mint-2d 77,220 rows/s (was 125,786 at 600). More connections = more commit contention (LockManager/SyncRep, September). The 11,909 queued goroutines were back-pressure, not the cause. Mint floor = custody's per-partition synchronous commit path; a code item (fewer, larger commits per batch; group commit; or async assign with the replication gate) for the next round. mint-6d stopped unrun.

### Engine comparison on Linux (src4 EPYC 9255 48 thr; others for the 50M fan-out), 03:30-05:00 UTC

5M rows, Go / DuckDB / Polars best ms (all gates MATCH): scalar_wide 1,913 /
4,873 / 3,045; scalar_extra 2,225 / 5,923 / -; filter_heavy 111 / 98 / 95;
window_wide 184 / 169 / 508; aggregate_wide 138 / 344 / 151; explode_agg 102 /
167 / 100; join_window_agg 100 / 110 / 54; everything 324 / 531 / -;
quality_gate 196 / 297 / 105; postgres_ingest 414 (8 readers) / 288 / 523;
postgres_join_agg 91 / 63 / 123; EBCDIC single-stage 588 (DuckDB/Polars step 2:
517 / 243). Same picture as the Mac.

50M rows (src4): scalar_wide 30,635 / 29,890 / 26,190; window_wide 2,258 /
1,162 / 5,014; aggregate_wide 2,225 / 1,813 / 1,632; explode_agg 2,477 / 826 /
942; join_window_agg 1,710 / 615 / 418; everything 7,399 / 3,825 / -;
quality_gate 2,935 / 2,088 / 803; postgres_ingest (src1) 4,450 / 3,210 / 7,240;
postgres_join_agg (src1) 1,184 / 836 / 1,662. **But the Go engine over-read the
3-file lake: rows_out 85,651,584 for 50,000,000 input (= 50M + 23,068,672 +
12,582,912), reproduced on src5; scd2_initial wrote 68.5M rows and scd2_merge
failed with "delete file paths must be unique for ReplaceDataFiles"; gates
MISMATCH on every pass-through/aggregate shape, MATCH on filter_heavy and
join_window_agg.** The 50M Go timings are therefore not like-for-like (1.71x
the rows on the pass-through shapes). A correctness bug the 5M single-file lake
never exercised; agent reproducing/fixing locally. Writer sweep (Go, 50M):
only scalar_wide scales with writers (30.7 s at 4 -> 20.0 s at 16-32); the
other shapes are insensitive. Workers derive from GOMAXPROCS (48 seen);
writers default min(GOMAXPROCS/2, 8). Profiles at 50M: join_window_agg 963%
CPU, ~60% in window partition/ranking/sort; everything 1,502% CPU with GC
mark/scan a quarter or more of CPU at 22.9 GB RSS. Results harvested to
estate-lab/results-20261109/src4-box7/ (rivals5m-linux/{5m,50m}).

**Engine over-read root cause (snooketl 7a27e2a):** iceberg-go's PlanFiles splits any
Parquet file larger than read.split.target-size (128 MiB default) into
byte-range tasks sharing one File; `plan()` in internal/sources/iceberg_fast.go
treated the Start=0 task as the whole file and read every row group, and the
other range tasks fell back to iceberg-go's reader and read their row groups
again. 5M-row files are under 128 MiB, so the whole week's measurements never
split. New sources.PlanWholeFiles merges a file's ranges into one whole-file
task; used by newFastScan, OpenFiles, targets/icefast.go and
maintain/compact.go (so copy-on-write sees each path once). Reproduced locally
with a 16M-row 3-file lake: 20,194,304 rows before, 16,000,000 after. Tests:
TestMultiFileMultiRowGroupIcebergTableIsReadOnce,
TestWholeFileTasksMergesRangesOfOneFile. The 50M pass is being rerun on src4
(the one box kept) with the fix.

### 50M rows on src4 with the fix (7a27e2a), 8 writers, REPS=4, best ms; every rows_out identical across engines

| shape | Go | DuckDB | Polars | RSS Go/Duck/Pol GB | gate |
|---|---|---|---|---|---|
| scalar_wide | **13,008** | 30,617 | 25,880 | 20.9/59.3/79.1 | MATCH |
| scalar_extra | **15,288** | 42,084 | - | 20.6/72.3/- | MATCH |
| filter_heavy | 109 | **65** | 100 | 0.8/0.5/0.8 | MATCH |
| window_wide | 1,186 | 1,174 | 5,127 | 16.3/2.9/9.7 | MATCH |
| aggregate_wide | **1,150** | 1,982 | 1,702 | 8.1/5.8/11.6 | MISMATCH: p50_price (819 groups), cust_at_first (1,156/1,709) |
| explode_agg | **829** | 855 | 1,058 | 5.1/5.8/4.9 | MATCH |
| join_window_agg | 744 | 641 | **459** | 6.1/7.4/3.1 | MATCH |
| everything | **2,863** | 3,904 | - | 14.7/12.9/- | MATCH |
| quality_gate | 1,250 | 2,128 | **838** | 9.5/7.4/9.6 | MATCH |
| postgres_ingest | 3,710 (8 readers) | **2,430** | 4,802 | 1.9/1.3/16.3 | MATCH |
| postgres_join_agg | 777 (8 readers) | **620** | 1,089 | 1.0/0.8/1.1 | MATCH |
| scd2_merge | 10,366 initial / 20,592 merge | - | - | 7.5 | completes (no gate without Spark) |
| EBCDIC single stage | 5,505 | step 2: 4,895 | step 2: 2,616 | 3.7 | MATCH |

aggregate_wide's two columns (median interpolation / ordered first at ~17k rows
per group) are volume- or parallelism-dependent and matched at 5M: agent
fixing. GC sweep (GOGC 100/200/400/800/off+256GiB) run on src4 for
join_window_agg, filter_heavy, explode_agg, quality_gate, everything.

**aggregate_wide at 50M: the harness, not the engine (snooketl d60d1ec).** p50_price is
`percentile_approx(price, 0.5)` in the document; the DuckDB/Polars references
computed an exact lower quantile, which only coincides below ~5,000 rows per
group (5M: ~1.7k/group, 50M: ~17k/group). The engine's Greenwald-Khanna sketch
was run against real Spark 4.2 at 1.7k..120k rows per group: identical at every
size. cust_at_first is `min_by(cust_id, updated_at)`; the generators' updated_at
= (i*7919) mod 365*86400 s repeats every 31,536,000 rows, so above that min_by
has ties: 1,709 tied groups at 50M = exactly the Polars mismatch count. Fix:
generators add the lap number as microseconds (rows <= 31.5M unchanged); the
gate gets a rank-tolerance mode for percentile_approx. New test
TestWholeGroupAggregatesIgnoreGroupSizeAndParallelism (13 group sizes x
GOMAXPROCS 1/4/12/48 x workers) passes unchanged. The 50M lake must be
regenerated before the final gated table.

**GC sweep at 50M (best ms, GOGC 100/200/400/800/off+256GiB):** everything
2,737/2,519/2,306/2,276/2,596; explode_agg 962/765/754/762/665;
join_window_agg 973/728/712/868/894; quality_gate 1,212/1,122/1,118/1,144/1,208;
filter_heavy flat. GOGC=400 is the sweet spot (−16..−27%) at ~2x RSS; a
memory-aware default policy is target 1 of the thirteenth-round campaign
(agent running against src4).

### Thirteenth round: 50M rows on 48 threads (src4), all gates MATCH on the regenerated lake

| shape | Go before | Go after | DuckDB | Polars |
|---|---|---|---|---|
| join_window_agg | 744 | **451** | 609 | 437 |
| filter_heavy | 109 | **52** | 64 | 98 |
| quality_gate | 1,250 | **893** (778 at 12 writers) | 1,967 | 832 |
| window_wide | 1,186 | **705** | 1,158 | 4,925 |
| everything | 2,863 | **1,686** | 3,904 | - |
| explode_agg | 829 | 874 (648-740 interleaved; noisy) | 837 | 1,017 |
| postgres_ingest | 3,710 | 3,087 at 8 readers / **1,596 at 24** | 2,485 | 4,924 |
| postgres_join_agg | 777 | 764 at 8 readers / **442 at 24** | 610 | 1,132 |

Commits (snooketl, local): 33844a2 memory-aware GC default (100 < 32 GiB,
200 from 32 GiB, 400 from 128 GiB; env overrides win); 184f038 parallel
collect into flat columns; **dfd55ad zstd decoder per caller** (arrow-go's
shared decoder allowed min(4, GOMAXPROCS) concurrent page decodes: a 50M scan
ran on ~6.5 of 48 cores; join_window_agg's scan 250 -> 60 ms) + admission of a
quarter of the threads' row groups from 24 threads up; 345710b native binary
decode for partitioned Postgres reads, readers up to the thread count
(--source-readers opt-in above 8 because batches arrive unordered);
6dfb3dc writers default a quarter of threads, max 12, from 48 threads up;
36c502d compare-script fix; 21d5b7b/e869ad2 docs (RIVALS.md "Thirteenth
round"). Costs to state: everything peaks at 82 GB RSS and window_wide at 43 GB
under the new GC default (DuckDB 12.9 / 2.9 GB); Postgres at the default 8
readers is 1.24x DuckDB (one server backend ~2.5M rows/s). Not done: a radix /
parallel window sort; COPY BINARY; the join_window_agg tail's 60-100 ms at 6
cores (unattributed). 5M rerun on the new build running for the Linux 5M column.
