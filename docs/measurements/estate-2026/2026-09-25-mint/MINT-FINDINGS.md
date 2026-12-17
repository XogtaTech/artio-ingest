# Mint session findings — 25 Sep

## The estate

Five boxes, brought up in ~25 minutes with `bootstrap5.sh` against yesterday's
hour. Roles and the reasoning are in FLEET.md. Both Postgres pairs came up
`streaming sync` with `synchronous_commit=on` on first attempt.

## Two counters that did not exist

Neither of the numbers a mint session exists to measure was being exported.

- **custody** split its outcomes into resolved_from_shards / resolved_from_db /
  assigned in a log line only. Now `tokenize_pan_outcome_total{outcome=...}`.
- **keyring** exported nothing but the three stock HTTP metrics. There was no
  `keyring_keys_minted_total` anywhere in the codebase, so yesterday's harness
  scraped an absent series and every `mints=` figure it printed was zero. Now
  `keyring_subject_keys_total{outcome=minted|existing}`, counted off the
  `fresh` flag `mintBatch` already computed.

## Single-pass mint is depth-limited, not resource-limited

**Caveat on this run, found after the fact:** it was launched without
`-decode-workers`, which defaults to 0. That takes the *serial* decode path,
and it also makes `vaultBudget(0, 0)` return 0, so the vault client falls back
to its library default rather than the 448 the flag would have bought. The
depth of 2 below is therefore largely self-inflicted, not a product defect. It
is kept because it is a clean measurement of the serial floor, and because the
resource picture it gives is valid either way. A properly-threaded single-pass
baseline is the control that matters and is run separately.

1M-row cold mint, everything fresh, one decode worker: **6,134 rows/s**.
Against yesterday's 427,350 rows/s on the resolve path, ~70x slower. Where it
goes:

    custody box      97% idle   (vaultsvc 0.85 of 112 cores)
    keyring box      99% idle   (postgres 0.3 of a core)
    custody PG       ~240 connections idle/ClientRead, 1-13 ever active
    SyncRep waits    2 samples out of ~200
    in flight        tokenize max 2, keyvaultd max 2, sockets 4-5
    commits          56 per 1k rows custody, 1 per 1k rows keyring

Nothing is saturated. The source drives custody at a depth of **2 requests** —
one in the seam channel, one in the transform, which is exactly what
`internal/pipeline/overlap.go` declares:

    // One batch per seam: enough to keep three stages busy, no more, because
    // every batch in flight is resident.
    const depth = 1

That reasoning is right when the transform is CPU-bound decode. It collapses
when the transform is a network round trip: at 128 values per request each one
takes ~42 ms — insert, commit, and the standby's flush — and the decode waits
on it.

Two things this rules out:
- **Synchronous replication is not the ceiling.** SyncRep appears in 1% of wait
  samples, and the replication RTT is 0.093 ms.
- **Commits are not the ceiling either.** 344 commits/s is nothing, and custody
  is already batching ~18 cards to a commit rather than the ~2 assumed.

## Two-pass is the designed answer and it was already in the tree

`snook-extract premint` exists and its doc comment describes this exact failure:
every commit waits on the standby while the decode waits on the commit. It
sends windows of unseen values with nothing waiting on the result.

Measured on the first 10M slice:

    custody card_number   72,033/s falling to 63,918/s as depth grows
    keyring txt_01        17,959/s
    decode                10M rows in 30.0s (333k rows/s)

Custody's mint path is ~10x faster than the serial single-pass floor once it is
not serialised behind the decode, and it decays with vault depth:

    1M   72,033/s
    2M   69,358/s
    3M   63,918/s
    4M   54,321/s
    6M   39,300/s

Keyring holds near 17-18k/s and is now the slower side.

The decay is the thing to explain: custody is inserting into a growing index,
and this is the same shape as the old 37k->5k cold-mint note, just far gentler.

## The dominant cost is checkpoint-driven WAL amplification

Sampled on custody partway through the 10M premint:

    idle/ClientRead        171
    LWLock:WALInsert        46    <- active backends queued on the WAL lock
    LWLock:BufferContent    31    <- index page contention
    LWLock:WALWrite          8

And the reason the WAL lock is the queue:

                        custody      keyring
    num_timed                 3            3
    num_requested           128           30   <- forced by max_wal_size
    checkpoint write_time   839 s        832 s
    WAL written            64 GB        15 GB
    database size         3.2 GB       3.0 GB
    amplification           20x           5x

`max_wal_size` is 1 GB against `shared_buffers` of 64 GB, so custody forces a
checkpoint roughly every 20 seconds. With `full_page_writes` on, each checkpoint
makes the next touch of every page emit a whole 8 kB image into WAL. Sixty-four
gigabytes of WAL to store three gigabytes of tokens, and the WALInsert lock is
what all of it queues behind.

Both boxes were 87-99% idle throughout. The CPU to compress WAL is free here.

Fix under test in `tune-wal.sh`: max_wal_size 64GB, checkpoint_timeout 30min,
wal_compression on. Checkpoints should become timer-driven (num_requested near
zero) and WAL volume should fall by most of the amplification.

## The two standbys are not equivalent, and it shows

Mid-premint, with both pairs `streaming sync`:

    custody standby (b5, dedicated 3.5T NVMe)   sent 0 B   flush 0 B    replay 0 B
    keyring standby (b4, mirrored root, EPYC)              flush 75 MB  replay 91 MB

Custody's standby keeps up exactly, which settles one of the session's four
questions without needing the detach experiment: **synchronous replication is
not custody's ceiling.** Custody's own WAL is.

Keyring's standby is 75 MB behind on flush, and `synchronous_commit=on` makes
the primary wait for precisely that flush. A good share of keyring's decay from
17.9k/s to 10.9k/s is its standby's disk, not keyring.

That is a consequence of the role assignment in FLEET.md: custody was given both
dedicated-NVMe boxes because question 2 was about custody's commits, which left
keyring's standby on the weakest storage in the estate. The reasoning was sound
and the outcome still needs stating plainly — keyring's numbers today carry b4's
disk in them.

`wal_compression=on` is the cheap lever: it shrinks what b4 has to flush, and
every box in the estate has spare CPU to pay for it.

## What custody can do when it is actually driven

From tokenize's own batch log during the threaded premint:

    rows 10000  unique 10000  assigned 10000  duration 234 ms
    batch_id 358..375 all completing inside ~2 s

That is ~43k assigns/s within a single batch, and roughly nine such batches
finishing per second across the fan-out. Custody's engine is not slow. What it
cannot do is sustain that while 92 of its backends are queued on LWLock:WALInsert.

## A/B method

Mint rate decays with vault depth, so arms are only comparable from the same
starting depth. `ab-premint.sh` empties `pan_index`, `vault` and `subject` /
`dataset_sighting`, re-seeds `delta_watermark` (a single-row table, without
which tokenize refuses to start), and restarts tokenize and keyvaultd so that
neither the memory-mapped shard index, the in-memory delta, nor keyring's
resolve index survives into the next arm. Without the restart the next run
would resolve where it should mint and report a mint rate that never happened.

    arm A   stock:  max_wal_size 1GB,  checkpoint_timeout 5min,  wal_compression off
    arm B   tuned:  max_wal_size 64GB, checkpoint_timeout 30min, wal_compression on

Both on a fresh 10M-row slice with disjoint cards and customers, 56 decode
workers, from an empty vault.

## premint drives both vaults at a concurrency of 2

`-custody-concurrency` and `-keyring-concurrency` both document "0 uses the
default of 2", and **premint never calls `vaultBudget`** — unload does
(`vaultBudget(*vaultConc, *decodeWorkers)` in main.go) but premint passes the
raw flag straight to `buildStage`. So every premint run today drove each vault
with exactly two requests in flight, whatever `-decode-workers` said.

The two vaults respond to that completely differently:

    custody   2 client requests x 10,000 values, fanned out internally across
              64 partitions -> ~92 backends, queued on LWLock:WALInsert.
              Saturated. More client concurrency would only deepen the queue.

    keyring   2 client requests -> 2 transactions -> 2 backends, both parked in
              IPC:SyncRep, on a box that is 98% idle. Starved.

So the two need opposite treatment, which is worth stating because the night-2
note recorded "mint wants narrow" as a single rule:

- custody is **WAL-bound** and wants fewer, larger transactions, not more of them
- keyring is **concurrency-bound** and wants more requests in flight

`-vault-window` (default 10,000 values, one request = one transaction) is the
knob that sets how often each vault's primary waits for its standby.

Caution from [[keyring-pool-deadlock]]: keyvaultd deadlocks when concurrent mint
callers approach the pool size, because the replication gate takes a second
connection inside an open transaction. The DSN here sets pool_max_conns=600, so
keep keyring concurrency comfortably under ~300.

## Planned arms

All from an empty vault, fresh 10M slice, 56 decode workers, via `run-arm.sh`.

    A  stock                                        slice-3   (baseline)
    B  max_wal_size 64GB, ckpt 30min, wal_compression on   slice-4
    C  B + -keyring-concurrency 64                  slice-5
    D  B + -vault-window 50000                      slice-6

B isolates the WAL fix. C tests the one lever keyring actually wants, since it
is starved rather than contended. D is custody's version of the same idea from
the other direction: `-vault-window` is values per request and one request is
one transaction, so a larger window means fewer, larger transactions and fewer
waits on the standby — which is what a WAL-bound service wants, as against the
extra client concurrency that would only lengthen the WALInsert queue.

Deliberately **not** testing `premint -sort`: [[vault-cold-mint-baseline]]
records that it made no difference and cost the same WAL per subject.

Deliberately **not** changing premint's missing `vaultBudget` call yet. Making
it match unload would raise concurrency on both vaults at once, and the
measurement says custody does not want that. Arm C decides it per vault.

## Arm A result (stock)

    custody   10,000,000 cards   38,197/s   (72k at 1M decaying to 38k by 10M)
    custody checkpoints          timed=0  forced=101   write 416 s
    custody db 2,905 MB, roughly 100 GB of WAL to build it
    custody standby lag          0 bytes throughout
    keyring   ~7,100/s at the 6M mark, decaying from 17,400/s
    keyring standby lag          128 MB flush, 144 MB replay

## Keyring's commits are enormous and slow, not small and frequent

Measured over 77 s in the middle of arm A:

    keys minted      471,598        6,124/s
    commits                385          5/s
    keys per commit      1,224
    implied latency    ~400 ms per commit, at 2 in flight

So the earlier assumption — that keyring batches well (66 keys to a commit) and
custody does not — is the wrong way round on this estate. Keyring batches
*enormously*, 1,224 subjects to a transaction, and each of those transactions
takes 400 ms to come back.

400 ms is not the network: the replication RTT is 0.093 ms. It is the standby's
flush. b4's lag grew from 18 MB to 128 MB over the arm, which means it cannot
absorb the WAL rate at all, and under `synchronous_commit=on` the primary waits
for it on every commit.

That reframes arm C. More client concurrency puts more commits in flight, but if
the standby is already the thing that cannot keep up, concurrency mostly deepens
the queue. `wal_compression=on` attacks it directly by shrinking what b4 must
flush — so arm B may move keyring more than arm C does.

## b4's write latency is the keyring standby's real problem

With its mirror fully resynced and idle, single-queue direct writes:

    b3 / b5 (dedicated 3.5T NVMe)   2.1 GB/s    ~0.5 ms per 1 MB
    b1      (mirrored root)         1.4 GB/s
    b4      (mirrored root, EPYC)   0.23 GB/s   ~3.5 ms per 1 MB

`%util` on b4 was only 20-41% with `w_await` 1.7-3.4 ms, so it is not saturated
— it is latency-bound at queue depth 1, which is precisely the shape of a WAL
fsync. Seven times the per-write latency of the custody pair.

This is why keyring's commits take 400 ms and its standby fell 128 MB behind
while custody's held at 0 bytes. It is a property of the box, not of keyring.

Structural fix available without new hardware: **b5 still has a second unused
3.5 T NVMe**, is 99.9% idle and using 10 GB of 251 GB. Moving keyring's standby
there would put both standbys on fast disks while keeping each standby on a
different host from its primary. Worth doing after the WAL A/B, so it does not
confound it.

## Arm B result: the WAL fix removes custody's decay outright

Same 10M slice shape, empty vault, 56 decode workers. Only difference:
max_wal_size 1GB -> 64GB, checkpoint_timeout 5min -> 30min, wal_compression
off -> pglz.

    depth    A stock      B tuned
      1M     75,340/s     72,551/s
      2M     76,995/s     73,564/s
      3M     72,401/s     76,272/s
      4M     71,073/s     76,340/s
      5M     67,408/s     76,633/s
      6M     61,202/s     76,174/s
      7M     53,577/s     75,344/s
      8M     47,087/s     75,349/s
      9M     41,890/s
     10M     38,197/s

Custody does not merely go faster, it **stops decaying**. Arm A lost half its
rate between 2M and 10M; arm B is flat to 8M within noise.

This revises what [[vault-cold-mint-baseline]] concluded from the local runs —
that "the decline follows vault size, not commit count". On this estate the
decline followed neither. It was `max_wal_size=1GB` forcing a checkpoint every
~20 seconds, and `full_page_writes` re-emitting whole pages into WAL after each
one, which grows worse as more distinct pages are touched. Give the checkpointer
room and the curve flattens.

Keyring at 1M is slightly *slower* tuned (15,471/s vs 17,337/s), so pglz
compression is not free for it. Whether it flattens is the question its curve
answers.

## Arm B, the mechanism confirmed

At the end of arm B's 10M custody mint:

                          A stock              B tuned
    custody checkpoints   timed=0 forced=101   timed=0 forced=0
    checkpoint write         416 s                 0 s
    custody 10M rate       38,197/s             75,465/s   (1.98x)
    custody decay 1M->10M  -49%                 none (75.3k flat)
    keyring standby lag    128 MB, growing      0 bytes
    custody standby lag    0 bytes              0 bytes

**Zero checkpoints** across the whole run, against 101 forced ones. And the
keyring standby that could not keep up — on b4, the box with 7x the write
latency of the others — is now completely caught up, because wal_compression
shrank what it has to flush. The disk did not get faster; it was given less to do.

So b4's slow disk was a real constraint but not an independent one: it only
mattered because the WAL volume was inflated ~20x by forced checkpoints. Fixing
the amplification fixed the standby too, and moving keyring's standby to b5's
spare NVMe is no longer needed.

## Keyring flattens too

    cumulative      A stock      B tuned
      1M           17,337/s     15,471/s
      2M           17,379/s     15,335/s
      3M           17,095/s     15,487/s
      4M           15,376/s     15,675/s
      5M           13,135/s
      6M           11,414/s
      7M           10,006/s

    at ~6M depth, instantaneous:
      A  ~7,100/s     commits 5/s, ~400 ms each, standby 128 MB behind
      B  17,062/s     commits 13/s, ~154 ms each, standby 0 bytes behind

Keyring is marginally slower than stock for the first two million — pglz is not
free — and then simply does not decay, while the stock arm halves. By 6M it is
2.4x faster, and the crossover is around 3.5M.

Commit latency is the whole story: 400 ms to 154 ms, because the standby stopped
being behind. Same cause, same fix, both vaults.

## Final numbers

    B-tuned-wal rc=0 dw=56 636s | custody 10,000,000 | keyring 11,650,367
    wal written: custody 6,166 MB | keyring 8,681 MB

                              A stock         B tuned      change
    custody 10M premint       38,197/s        75,465/s     1.98x
    custody decay 1M->10M     -49%            none
    custody forced ckpts      101             0
    custody checkpoint write  416 s           0 s
    custody WAL for 10M       ~100 GB         6.2 GB       16x less
    custody amplification     ~35x            ~2.1x
    keyring at 6M (inst.)     ~7,100/s        17,062/s     2.4x
    keyring commit latency    ~400 ms         ~154 ms
    keyring standby lag       128 MB growing  0 bytes

## Two caveats on arm B, stated because they matter

**Arm A's container outlived my kill.** `docker rm -f` on it returned 255 and
did not take, so it kept minting through the truncate and into arm B: the
keyring table ended with 10,000,000 subjects in slice-4's range (exactly right)
plus 1,650,367 strays in slice-3's. Arm B therefore ran with extra concurrent
load on both vaults for part of its run, which makes its numbers conservative,
not flattering. Custody's own count is exact: 10,000,000 rows in pan_index and
10,000,000 on the counter.

**The summary line's headline rate is misleading and the per-phase curve is not.**
`636s | custody 10,000,000 (15,698/s)` divides custody's cards by the *whole*
run including keyring's phase. Custody actually minted at 75,465/s during its
own phase. Use the progress curves, not the summary rate; the script should
time the phases separately.

## What this changes

The mint path was never short of CPU, disk, network, or index speed. Every box
sat 87-99% idle throughout both arms. It was spending its time writing twenty
times more WAL than it needed to, because a 1 GB `max_wal_size` against 64 GB of
shared buffers forced a checkpoint every twenty seconds and `full_page_writes`
turned each one into a fresh round of whole-page images.

Three settings, no code change, and the decay that two sessions attributed to
"vault size" went away.

## Mint rate is not flow rate

premint's progress line prints `hi/len(values)` where `values` is the *distinct*
set, so every premint number in this document is a **mint rate**: distinct new
values minted per second, per vault, during that vault's own phase. They are not
rows through a pipeline, and they are not the rate of the run.

They happen to coincide with rows here only because the corpus is maximally
hostile: one distinct card AND one distinct customer per row, so 10M rows means
10M custody mints and 10M keyring mints. A real issuer file of 10M rows holding
2M distinct cards would show roughly 5x the row-flow for the same mint rate.

End to end, for a 10M-row all-new file:

    pass 1  premint            636 s    15,723 rows/s equivalent
    pass 2  unload (resolve)    60 s   166,666 rows/s  (56 decode workers)
    pass 2  unload (resolve)    51 s   192,307 rows/s  (112 decode workers)
    ------------------------------------------------------------------
    total two-pass             696 s    14,368 rows/s

Pass 2 confirmed the premint was complete: `newly assigned = 0`,
`resolved_from_shards = 10,000,000`.

**Keyring, not custody, is what paces this.** Custody finishes its 10M in ~132 s
at 75,465/s and then waits while keyring takes the full 636 s at ~15.9k/s — on a
box that is 98% idle, running two concurrent requests, because premint never
calls `vaultBudget`.

## On comparing to last night's 427k / 764k

Those were flow rates on a different shape of problem and cannot be read against
today's numbers directly:

- last night's single-pipeline 427,350/s and six-pipeline 764,331/s ran on the
  **single 1 TB box**, every service on loopback with no network between them
- that 100M file held ~40M distinct cards and ~30M customers, so most rows
  resolved against values already seen and collapsed in the client-side dedupe
  and the shard index before reaching a vault
- today's slice is 100% distinct on both columns, which is the worst case for
  both vaults, and the estate is spread across five machines

## Parallel RETRIEVAL scaling (all keys already minted)

Same slice through N pipelines, every row a resolve, 112 decode workers split
across the pipelines.

    n    aggregate     per-pipeline
    1    192,307/s     192,307/s
    2    317,460/s     158,730/s
    4    404,040/s     101,010/s
    6    480,000/s      80,000/s
    8    476,190/s      59,523/s   <- plateau

Plateau at ~480k. Where it is spent, sampled at n=6 and n=8:

    source box    76% busy, load 84 of 112 cores   <- the busiest thing
    custody box   87-88% IDLE
    keyring box   43-78% idle
    in flight     tokenize 70, keyvaultd 313, mostly queued not computing

With the WAL fix in, **custody has enormous headroom on the resolve path**. Flow
scales by adding source nodes, not vault capacity. The source's residual 23%
idle is time waiting on vault round trips, not spare capacity.

Not comparable to last night's 427k/764k: that was one 1 TB box with every
service on loopback, against a 100M file holding ~40M distinct cards, so most
rows collapsed in the client dedupe before reaching a vault. Today's slice is
100% distinct on both columns across five machines. How much of the gap is
cardinality and how much is network is not isolated.

## Parallel MINT — the thing that actually matters here

Single pipeline, single-pass unload, WAL tuned, 112 decode workers, every row
new in both vaults:

    custody   24,389 assigns/s
    keyring   24,596 mints/s
    source box    95.6% IDLE
    custody box   28.3% idle   <- 72% busy, the constraint
    keyring box   89.2% idle

4x the 6,134/s measured before the WAL fix and the decode-workers fix.

**The bottleneck inverts between the two paths.** Retrieval is source-bound with
custody idle; minting is custody-bound with the source idle. So the two scale by
adding different machines, and a single "how many pipelines" answer does not
exist — it depends which path you are running.

## vaultsvc was spending two thirds of its CPU collecting garbage

A 30-second CPU profile of vaultsvc taken during a single-pipeline mint:

    runtime.markroot           67.19% cum
    runtime.getempty           50.49% cum
    runtime.(*lfstack).pop     46.11% flat
    runtime.scanblock          31.56% cum

Not encryption, not inserts — garbage collection. `role_custody` started
vaultsvc with no GOGC at all; the knob had been added for tokenize and keyvaultd
but not for the service that does the most work on the mint path.

    GOGC                stock        800
    mint rate           24,389/s     38,069/s     +56%
    vaultsvc CPU        52.6 cores    9.8 cores   5.4x less
    custody box idle    28%           41%

Garbage collection was costing about 43 cores. This is the same failure keyvaultd
showed on the resolve path last night ([[estate-tuning-night2]]) and it was still
present, unfixed, in the service next to it.

Its pool was also dropped from 600 to 400, because vaultsvc and tokenize at 600
each exactly equalled `max_connections=1200` and custody's Postgres was refusing
new connections outright — "sorry, too many clients already" — including for an
operator.

## Single-pipeline mint, cumulative effect of today's fixes

    baseline, as first measured                    6,134 rows/s
    + -decode-workers (serial path, zeroed budget)
    + WAL tuning (max_wal_size, checkpoint, compression)
                                                  24,389 rows/s   4.0x
    + vaultsvc GOGC=800                           38,069 rows/s   6.2x

## Parallel mint does not scale, and synchronous replication is why

    n   aggregate custody mint
    1   37,805/s
    2   37,233/s     <- no gain at all

With, at n=2:

    custody box   47.6% idle   (MORE idle than at n=1)
    keyring box   81.1% idle
    source box    94.0% idle
    custody PG    IPC:SyncRep    432 active
                  LWLock:SyncRep 291 active
                  ClientRead     145 idle
    in flight     gateway 896, tokenize 896, vaultsvc 48,875
    standby lag   113 kB — the standby is keeping up easily

723 backends are parked on synchronous replication. The standby is not slow;
what does not scale is the wait itself — every assignment's commit blocks for a
round trip, and hundreds of concurrent waiters then contend on `SyncRepLock`.
Adding pipelines adds queue depth at vaultsvc (48,875 requests in flight) and
nothing else.

**The bottleneck order this session**, each one only visible after the previous
was fixed:

    1. -decode-workers defaulting to 0    serial decode, zeroed vault budget
    2. checkpoint-forced WAL amplification 20x WAL, forced ckpt every 20 s
    3. vaultsvc garbage collection         67% of its CPU, 43 cores
    4. synchronous replication commit wait <- where it stands now

Note this does NOT contradict the earlier finding that "sync replication is not
custody's ceiling". At the concurrency of a single premint pipeline it was not —
SyncRep appeared in ~1% of wait samples and WAL amplification dominated. At the
concurrency of parallel loads it is. Both statements are true at their own
operating point, which is the useful thing to know.

## Parallel mint: confirmed, with clean completed runs

    n=1   36,231 rows/s   assigned 10,079,201   reused 0   failed 0
    n=2   36,764 rows/s   assigned 20,000,000   reused 0   failed 0

Two pipelines produce the same throughput as one. `assigned` at n=2 is exactly
20,000,000 against the slices' 20,000,000 distinct cards, and `reused` is zero,
so both runs were pure mints and the measurement is sound.

## Minting and retrieval are different regimes

    retrieval   1 -> 6 pipelines   192k -> 480k rows/s   scales, source-bound
    minting     1 -> 2 pipelines    36k ->  37k rows/s   flat,  commit-bound

Retrieval takes no commits, so it scales until the source box runs out of CPU.
Minting commits, and every commit waits for the standby, so it does not scale at
all — it saturates on the SyncRep wait regardless of how many loads arrive.

This is the answer to "we reached 700k yesterday": that was the retrieval path.
The two numbers describe different work and should never be quoted as one
ingestion figure.

## A measurement that had to be thrown away

The first run of the replication arms was started while a leftover 4-pipeline
mint sweep was still running: `docker ps` showed `mint-repl-on-*` and
`mint-mint-g4-*` side by side. Arm 1 would have been measured against a box
already doing four other mints, and it would have looked like a clean number.

Two things caused it. The watcher that was supposed to stop the sweep after n=2
killed the wrapper script, but n=4 had already been launched and its containers
outlived the parent. And `for c in $(docker ps ...); do docker rm -f "$c"; done`
over ssh reported nothing and removed nothing — the containers had to be named
explicitly. This is the third time today a `docker rm -f` has silently failed to
take, after the arm A container that kept minting through a truncate.

`repl-arms.sh` now refuses to sample if anything at all is running on the source
box, and prints what it found. A measurement that cannot tell it was
contaminated is worse than one that fails.

## Restarting tokenize costs a full reload of the vault

Arm 3 appeared to hang: the pipelines were running, the gateway answered 503,
and custody's mint counter sat at zero. tokenize was up and had logged its
warning, but `/ready` returned nothing for 80 seconds while it rebuilt its
in-memory delta from Postgres — 81,098,767 rows at that point.

This is [[custody-delta-never-persisted]] showing up as an availability cost
rather than a correctness one. `Compact()` is dead code and the shard index is
never written, so every restart replays the entire `pan_index`. Restart time
scales linearly with vault size: 80 s at 81M cards, and on the order of a
quarter of an hour at a billion.

Worth knowing before any production restart, and it makes the three arms here
more expensive than they look, because arm 3 restarts custody to change the flag.

## Arm 3 did not produce a number — it produced a deadlock

With `synchronous_commit=local` and the replication gate disabled on custody,
the run stalled after 335,872 mints. Custody was entirely healthy: gateway,
tokenize and vaultsvc all ready, zero requests in flight. The stall was on the
keyring side.

    keyvaultd     ready=000, 896 requests in flight
    keyring PG    599 connections "idle in transaction" (pool_max_conns=600)
                    1 idle

That is exactly [[keyring-pool-deadlock]]: two pipelines at 56 decode workers
give `vaultBudget` 448 each, so 896 concurrent callers against a pool of 600.
Each holds a connection inside an open transaction and then needs a *second*
one for the per-request replication gate. None is free, and nothing can finish.

**It only appeared once custody got faster.** Custody's synchronous commit had
been throttling the whole pipeline; removing it let requests reach keyring at a
rate that crossed keyring's deadlock threshold for the first time today. Earlier
runs at the same 896 concurrency never deadlocked because custody never let them
arrive fast enough.

So the arm-3 result is not a throughput number. It is the discovery that the
next thing to break, once custody's commit wait is removed, is keyring's
connection pool — and it breaks by hanging, not by slowing down. The rule from
the earlier session holds and should be enforced in code: **pool must exceed
2x concurrency**, and today's estate violates it (896 vs 600) whenever custody
is not the limiter.

## The replication arms, as far as they are trustworthy

    arm 1  synchronous_commit=on            50,632 rows/s   4M rows, reused 0
    arm 2  synchronous_commit=remote_write  36,697 rows/s   4M rows, reused 0
    arm 3  local + gate off                 deadlocked keyring at 335,872

Arm 2 being *slower* than arm 1 is the opposite of the theory and I do not
believe the difference. The arms ran in sequence against a vault that grew from
~50M to ~58M cards between them, each lasted only 80-110 s, and checkpoint
timing alone could account for it. To settle it properly each arm needs its own
empty vault and a longer run, which is the same discipline the WAL A/B used.

What the arms did establish, at 4M rows with zero reuse in both:

    custody commits   875-883 per 1,000 rows   ~0.9 commits per row
    keyring commits    47-48  per 1,000 rows

Custody commits roughly once per row, and under `synchronous_commit=on` every
one of those waits for the standby. That is the shape of the ceiling, whatever
the exact arm-2 number turns out to be.

## keyvaultd's readiness probe stops working as the vault grows

After the restart, keyvaultd came up, listened on both ports, answered
`/live` 200 — and returned `/ready` 503 permanently:

    "database":     { ok: false, error: "timeout: context deadline exceeded", latency_ms: 5000 }
    "kek_coverage": { ok: false, error: "timeout: context deadline exceeded", latency_ms: 5000 }

The check behind it is a full-table aggregate:

    SELECT COALESCE(dek_version, 0), count(*)
      FROM subject
     WHERE dek_ct IS NOT NULL AND shredded_at IS NULL
     GROUP BY 1

Timed directly on the estate at 81,516,750 subjects: **5,673 ms**, against a
5,000 ms timeout. The vault is not unhealthy — it is too big for its own health
check. A 50,000-row mint run straight afterwards completed in 4 s with
`assigned=50,000`, `reused=0`, `failed=0`.

So the probe is a false negative that switches on at a size threshold and never
switches off. In production that means a fully working key vault gets marked
unready, pulled out of a load balancer or restarted by an orchestrator, purely
because it grew past roughly 70M subjects — and every restart then costs the
97-second index reload measured above, making it worse.

Worth fixing before the next run: count from `pg_class.reltuples`, cache the
coverage result, or give this particular check a timeout that is not the same
as a liveness ping's.

## Scaling parallel mints: request size is the lever

Custody commits *per partition* inside a batch, so a request carrying 128
values spread across 64 partitions becomes roughly a hundred transactions — and
under `synchronous_commit=on` every one of them waits for the standby. The
request size was 128 only because `run-mint.sh` inherited
`SNOOK_VAULT_MIN_PER_REQUEST=128` from the *resolve*-tuned config written the
night before, where small requests cost nothing because lookups never commit.

Two pipelines, 2M rows each, nothing else changed:

    values/request   rows/s     custody commits per 1k rows   keyring
        128          35,087              879                    47
      2,048          67,796               65                     3
      8,192          93,023               18                     0

**2.65x on one environment variable**, and 49x fewer commits. That is the
mechanism behind the earlier ceiling: minting was never short of CPU or disk, it
was paying a synchronous-replication round trip roughly once per row.

`-keyring-concurrency` is capped at 128 per pipeline throughout, because
`vaultBudget` would otherwise give 448 each and two pipelines exceed keyvaultd's
600-connection pool, which deadlocks it outright ([[keyring-pool-deadlock]]).

## Parallel mints scale once commits are cheap

At 8,192 values per request, keyring concurrency capped at 128/pipeline,
112 decode workers split across pipelines, 2M rows each, all mints:

    n    rows/s     vs mpr=128    custody commits per 1k rows
    1    80,000      36,231           20
    2    95,238      36,764           18
    4   101,265         —             16

Where it was perfectly flat before (1.01x from one pipeline to two) it now gains
1.27x by four, on top of single-pipeline throughput more than doubling.

**And the bottleneck has moved again.** At n=4:

    LockManager   402 active      <- dominant
    SyncRep         2 active      <- was 432 at mpr=128
    custody 40% busy, keyring 14% busy, source 6% busy

Synchronous replication has stopped being the constraint. What limits it now is
Postgres lock-manager contention: custody spreads each batch across all 64
partitions, so every transaction acquires 64 relation locks and the lock
manager's own partition LWLocks contend. Nothing is remotely CPU-bound.

The next lever is therefore partition count, not replication or hardware. Fewer
partitions means proportionally fewer lock acquisitions per transaction; it
needs a schema and shard-store rebuild, so it is a destructive test rather than
a setting.

## Overall, start of session to now

    single pipeline, as first measured      6,134 rows/s
    + decode workers, WAL tuning, GOGC     36,231 rows/s
    + 8,192 values per request             80,000 rows/s
    + four parallel pipelines             101,265 rows/s     16.5x

## Mixed workload, re-measured

The shape asked for originally: mostly already-minted rows with a small
proportion genuinely new. Each file is an already-minted 10M slice concatenated
with its own 300k of fresh cards and customers — 10,300,000 rows, 2.9% new.
Fixed 489-byte records make the concatenation a valid file. Every pipeline gets
its own file with a disjoint new portion.

    n    rows          rows/s     assigned    reused        commits/1k rows
    1    10,300,000    177,586     300,000    10,000,000    1
    2    20,600,000    290,140     600,000    20,000,000    0
    4    41,200,000    374,545   1,200,000    40,000,000    0

`assigned` and `reused` come out exactly right in every run, so the mix is
genuinely 97/3 and nothing resolved that should have minted.

Mixed scales far better than pure minting (2.11x at n=4 against 1.27x) because
97% of the work takes no commits at all, and it approaches the pure-retrieval
plateau of ~480k. At n=6 the source box is the busiest at 77% with custody at
11% — mixed at scale is source-bound, like retrieval, not commit-bound like
minting.

This is the workload that was "still really bad" at the start. At 374,545 rows/s
for a 41M-row four-pipeline run it is now within striking distance of the
retrieval ceiling.

## keyring's replication gate exhausts the container's shared memory

Two 16-partition arms failed identically — three of four pipelines dying with
`keyring: vault returned HTTP 500` — and the cause was not partitioning at all:

    ERROR  key request failed
    error: pgstore: reading pg_stat_replication: ERROR: could not resize shared
           memory segment "/PostgreSQL.1590791684" to 1048576 bytes:
           No space left on device (SQLSTATE 53100)

    keyring-primary /dev/shm   64 MB, 99-100% full, 134 segments
    custody-primary /dev/shm   64 MB,  2% used

`RequireSynchronousReplication` queries `pg_stat_replication` on **every key
request**. At 512 concurrent requests that is 512 concurrent catalog queries,
each taking a dynamic shared-memory segment, against Docker's default 64 MB
`/dev/shm`. It exhausts, and then genuine key requests fail with 500 while the
server still reports itself healthy.

Two traps inside this one:

- `role_pg_primary` passed `SHM=64GB`, but that is `shared_buffers`. The
  container's `--shm-size` was never set, so it took Docker's 64 MB default.
  The two are unrelated and the name made it look handled.
- `docker restart` does **not** change `ShmSize` — it is fixed when the
  container is created. Restarting cleared the segments and the problem came
  straight back; the container has to be recreated.

`up-multi.sh` now sets `--shm-size` (default 2g) on both Postgres roles.

This compounds with the readiness probe above: as the vault grows, the probe's
full-table scan spawns parallel workers that also want shared memory, so a
larger vault makes the exhaustion arrive sooner.

## Partition count is not the lever

Both arms rebuilt from an empty vault, 4 pipelines x 2M rows, 8,192 values per
request, keyring concurrency 128 per pipeline:

    partitions   rows/s    commits per 1k rows   dominant wait
        64       90,909           16             LockManager    402
        16       83,333            5             BufferContent  522

**Fewer partitions is slower**, by about 8%, even though it cut commits by more
than three times. The lock-manager contention did not go away so much as change
its name: with a quarter as many partitions, the same concurrent inserts land on
a quarter as many index pages, and `BufferContent` contention replaces
`LockManager` contention and is slightly worse.

So the 101k mint ceiling is not a partitioning mistake. It is the shape of the
workload — many concurrent transactions inserting into a shared index, where the
contention has to appear somewhere: on the relation locks if partitions are many,
on the index pages if they are few.

That matters for the store question. The remaining headroom in Postgres is not
sitting behind a setting we forgot. Getting past this would mean changing the
shape — a single writer per key range appending to a replicated log, rather than
many writers contending on one index — which is the Kafka argument, and it
applies to the **local commit path**, not to DR replication, which today costs
almost nothing (`SyncRep` 2 active waiters, standby lag 0 bytes).

## The partition curve has a peak, and we are already on it

    partitions   rows/s     dominant wait           note
        16       83,333     BufferContent  522      clean
        64       90,909     LockManager    402      clean, best
       128      ~63,500     LockManager    402      see caveat

**Caveat on the 128 arm:** its reported 57,532/s carries `failed=1`, and the
cause was one of my own input files being truncated mid-generation
(`reader: truncated final record (299 of 489 bytes)`) when the ssh that wrote it
timed out — not a database failure. The honest figure is the mid-run sample with
all four pipelines alive, 63,488/s, which is still clearly below 64.

So 64 partitions is at or near the optimum, and the contention simply moves:
too few partitions and concurrent inserts collide on index pages
(`BufferContent`), too many and they collide on relation locks (`LockManager`).
Note the LockManager waiter count is identical at 64 and 128 — it is bounded by
the number of active backends, not by partition count, which is why adding
partitions cannot relieve it.

**Conclusion for the store question.** The remaining mint headroom in Postgres
is not sitting behind a configuration we overlooked. 101k is the shape of "many
concurrent transactions inserting into one shared index under synchronous
commit". Beating it means changing that shape — single writer per key range
appending to a replicated log — not swapping Postgres for another database that
would reproduce the same contention under different names.

And it is worth repeating what the measurements say about the original premise:
**DR replication is not what costs us.** `SyncRep` sat at 1-2 active waiters
with 0 bytes of standby lag throughout these arms. Kafka's per-partition
replication would parallelise something that is already nearly free; what it
would actually remove is the local commit path's lock contention.

## Partition skew, measured

Exact counts over the 7.7M rows written by the 128-partition arm:

    128 partitions   min 60,129   max 61,635   avg 60,679   CV 0.40%

Hash skew is effectively nil — a 2.5% spread between busiest and quietest
partition. That is by construction: `pan_hmac` is a *keyed* HMAC computed before
partition assignment, so BIN clustering or sequential issuance in the source
file cannot reach the partition key. (An approximate reading from `reltuples`
suggested 2.53% CV; that was estimator noise, the exact count is 0.40%.)

The skew that does matter is **tail coupling**, and it is a property of where the
barrier sits rather than of partitioning:

- today a batch fans across every partition and the response waits for the
  slowest, so the coupling already exists — the shared worker pool only hides it
- a dedicated writer per partition would be strictly worse: same barrier, minus
  the pool's ability to absorb a stalled partition
- an append-per-partition design removes the barrier outright, releasing each
  token as its own partition acks, so a slow partition delays only its own rows

Which means skew is an argument *for* the log-append shape and *against* the
single-writer-per-partition halfway house.

Sensitivity to it also scales inversely with request size, which explains part of
today's 2.65x: at 8,192 values across 64 partitions each partition receives ~128
values and variance averages out, while at 128 values each partition received
about two, where Poisson noise dominates and the slowest-partition tail is the
whole cost.
