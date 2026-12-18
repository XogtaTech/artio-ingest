# Why end-to-end retrieval stops around 87k rows/s

> **Hardware correction (added when this file was published).** The custody
> host whose log this analyses, m1, was 2× AMD EPYC 7443 (96 threads), per its
> `hosts/m1/facts.txt`; the line below names the other seven hosts' CPU.

> **Status since (added 18 December 2026).** The three Artio Custody changes
> this file asks for landed on 6 November 2026 and are in every Artio Custody
> release, v1.0.0 onward:
>
> - **HMAC client pool**: tokenize sends a batch's chunks through the HMAC
>   service concurrently, each on its own pooled connection (`-hmac-conns`;
>   artio-custody commit `3ca2391`).
> - **Replication gate moved into assignment**: a batch that only looks up
>   existing tokens no longer waits on the gate, so the per-batch fixed cost in
>   section 1 is gone (same commit).
> - **Compaction finished**: `Compact` writes and renames into place and the
>   index survives a restart, with tests for reopen, merge during compaction,
>   a failed compaction and compaction under load (commit `a119d96`).
>
> The 9 November fleet session ran on that code: see `../2026-11-09-fleet/`.

> **Correction (after deeper analysis).** An earlier version of this file blamed
> the memory index and quoted "8.57 us per row". That figure came from a
> least-squares fit that mixed uncontended batches with queued ones and
> describes neither. Tokenize peaked at **2,439,168 rows/s** for pure lookups in
> its best wall-clock second. The index is not the bottleneck; it exceeds the
> 400k target by ~6x. The limit is on the source side.

All numbers below come from `estate-results/m1/evidence/batch-stats.jsonl`
(124,357 batch records, 23 Sep 2026, 2×Xeon Gold 6330 @ 2.00GHz, 112 threads).

## The index itself is not the problem

Across 52,479 batches / 74.3M rows:

    resolved_from_shards (shards or delta) : 29,231,685
    resolved_from_db                       :      2,021   (0.003%)
    assigned (new mints)                   : 45,053,149

Postgres is not serving lookups. The design — merge-scan the shards, send only
the misses to Postgres — is implemented and working.

## The cost model

Least-squares fit over the 59,075 batches that resolved entirely from
shards/delta (assigned=0, db=0):

    fixed cost per batch  : 0.754 ms
    marginal cost per row : 8.57 us

Measured, by batch size:

    batch size   batches       rows/s   per-row
            16    29,155       16,575    60.3 us
           128     8,704       52,160    19.2 us
           512     3,584      103,139     9.7 us
         1,024     4,418      168,003     6.0 us
         2,048    12,618      108,312     9.2 us

Two separate problems, and they need different fixes.

## 1. Fixed cost: the replication gate runs on every batch

`Tokenizer.Tokenize` calls `store.RequireSynchronousReplication` before the
merge-scan. That is two Postgres round trips —

    SELECT current_setting('synchronous_commit', true), ..., pg_is_in_recovery()
    SELECT ... FROM pg_stat_replication

— paid by every batch, including batches that assign nothing and therefore
never touch Postgres again. It is 84.6% of a 16-row batch and 0.1% of a large
one, which is why 29,155 tiny batches dragged the aggregate to 101k rows/s.

The gate exists to protect *assignment*: "if the standby has dropped, no token
may be assigned". Resolution needs no such protection. Move the call into
`assign()`, where the misses are known, so a pure-resolve batch skips it; or
cache the status behind a short TTL.

Worth fixing, but note it is NOT the ceiling: removing it entirely still leaves
~117k rows/s.

## 2. The ceiling: 8.57 us per row

To reach 400k rows/s the per-row path must come down to 2.5 us — a 3.4x cut.
The path is `hashAll` -> `plan` (dedupe, partition, sort) -> `mergeScan`.

Prime suspect, `core/hmacwire/client.go`:

    type Client struct {
        mu   sync.Mutex
        conn net.Conn      // one connection, no pool
        ...
    }

    func (c *Client) SumBatchVersions(...) error {
        c.mu.Lock()
        defer c.mu.Unlock()
        ...
        err = c.exchange(...)
    }

Every batch from every concurrent worker serialises through one mutex and one
unix socket. This matches what the hardware showed during a run: tok-tokenize
at 1.48 cores while tok-hmacsvc sat at 0.01 cores. The hashing is cheap;
waiting to hash is not. A connection pool (or one client per worker) is the
obvious experiment.

Also unexplained and worth a profile: 2,048-row batches cost *more* per row
(9.2 us) than 1,024-row batches (6.0 us). Something in plan/mergeScan is
superlinear.

## 3. Separately: the index is never persisted

`shard.Store.Compact()` is never called, and is incomplete — it writes each
shard to `path + ".new"` and never renames it. After ~5 hours and 45M mints the
shard files still held 64 bytes each with the installer's mtime, while
tok-tokenize carried a 3.0 GB in-process delta. Restarting the service loses
the hot index; `/v1/lookup` then resolves nothing until the delta refills.

Needs: finish Compact (rename into place), trigger it on a watermark and at
shutdown, and add a rebuild-from-`pan_index` tool — the equivalent of keyring's
`keyvaultd -build-index`.

## Suggested order

1. HMAC client pool — the only candidate that can plausibly deliver 3.4x.
2. Profile plan/mergeScan at 1k vs 2k to explain the superlinearity.
3. Move the replication gate into assign() — removes the tiny-batch cliff.
4. Finish Compact + rebuild tool — correctness and restart survival.
5. Fix the client-side splitting that produced 29,155 sixteen-row batches.

Verify each in the container rehearsal, not on leased hardware.


## Addendum: the index is not the bottleneck

Per-second wall-clock throughput of tok-tokenize, pure-lookup rows only
(34,686,438 rows over 714 active seconds):

    mean over active seconds :    48,580 rows/s
    median                   :     6,144 rows/s
    p90                      :   131,072 rows/s
    max                      : 2,439,168 rows/s

Uncontended cost of a 2,048-row batch is 2.2 ms — 1.07 us/row. Under
concurrency it queues, and the queueing is consistent with the single-connection
HMAC client:

    concurrent lookup batches/sec    per-batch rows/s
                                2             457,752
                                4             190,714
                               64             152,823
                              256             106,927
                            1,024              66,628

So: pool the HMAC connections to remove the queueing, but do not expect it to
lift end-to-end retrieval on its own. The service was idle most of the time.

## Where the 400k work actually is

End-to-end retrieval measured 86,956 rows/s (10M rows, 114 s, mints=0) while:

  - snook-extract on the source used **1.43 of 112 cores**, zero disk I/O
    (the file was in page cache)
  - tok-tokenize peaked at 2.4M rows/s and was idle most seconds
  - keyvaultd used 5.6% of one core; tok-vaultsvc 1.42 cores
  - Postgres served 2,021 lookups in the entire session

Nothing is saturated. The pipeline is latency-bound, not capacity-bound: five
protections per row, two vault services, three TLS hops, 2.0 GHz cores. The
investigation belongs in snook-extract's pipelining — how many batches it keeps
in flight end to end — not in custody.

## The actual cause: snook-extract runs one batch at a time

`internal/pipeline/overlap.go`:

    // One batch per seam: enough to keep three stages busy, no more, because
    // every batch in flight is resident.
    const depth = 1

    read  := make(chan staged, depth)
    write := make(chan staged, depth)

    go func() {                          // ONE transform goroutine
        for b := range read {
            out := b.src
            for _, t := range transforms {
                out, err = t.Apply(out)  // transforms applied serially
            }
            write <- b
        }
    }()

Three stages overlap (read | transform | write), but the transform stage is a
single goroutine handling one batch at a time, and the transforms within it run
in sequence. While the tokenize transform blocks on a custody or keyring round
trip, no other batch is being decoded, FPE'd, masked or written.

This accounts for everything measured:

  - snook-extract: 1.43 of 112 cores, 114 threads, **1 runnable**, futex wait
  - tok-tokenize: capable of 2.4M rows/s, idle most seconds
  - end-to-end: ~131,072 rows per batch / ~1.5 s per batch = ~87k rows/s

`-decode-workers` and `-tokenize-workers` parallelise *inside* a transform.
Neither can overlap one batch with another.

### The fix

Run N transform workers concurrently and restore read order before the writer
(the ordering guarantee in Run's doc comment is real and must be kept — a
sequence number plus a small reorder buffer). Make `depth` configurable.

Memory is not the obstacle the comment assumes: at 131,072 rows a batch is
~64 MB, so 16 in flight is ~1 GB on a box with 251 GB. Keep it bounded and
configurable, but 1 is three orders of magnitude below what the hardware allows.

Expected: custody already demonstrated 2.4M rows/s and keyvaultd ran at 5.6% of
one core, so the vaults have ample headroom. 400k rows/s end to end is a
pipelining change in snook-extract, not a vault change.

## Why the 112-core servers were slower than a laptop

Prior measurements (docs/measurements):

    50m-ebcdic  : ~210,000 rows/s on the resolve path
    100m-ebcdic : 187,844 rows/s (100M rows, 532.4 s, cards recur ~100x)

Today, on 2x Xeon Gold 6330 @ 2.00GHz: 86,956 rows/s.

The ratio is ~2.2x, which is the single-core performance gap between an
M-series laptop and a 2.0GHz Xeon. That is the signature of `depth = 1`: with
one transform goroutine the end-to-end rate is set by single-core speed and
core count does not enter into it. 112 slow cores lose to 8 fast ones.

`depth = 1` is not a regression. It arrived with overlap.go in b5ff3f0
(2026-08-19, "Run the three stages at once, instead of one after another"),
which was itself an improvement on the fully serial path. The laptop hid it
behind fast cores; the servers exposed it.

Note also that "a million rows a second" in the repo refers to `xogta-gen`
writing data, not to retrieval — see 100m-ebcdic/harness/gen.go. The highest
retrieval figure ever recorded here is 210,000 rows/s.

## Correction: depth=1 does not apply to the EBCDIC unload path

`cmd/snook-extract/stages.go` says it plainly: "The unload path cannot use
pipeline.Run: snook-decode owns the read loop and the writer". The unload path
takes `runDecodeParallel`, which fans out to `workers` goroutines over
`recordSpans`, each running the transforms inside its own flush. With
`-decode-workers 56` and `shardBytes=0`, `rangeCount` returns 56, so the run had
56 concurrent decode+transform workers. `depth = 1` governs the kafka, sql and
parquet paths, not this one.

## Local measurements (12-core laptop, 2M rows, decode + write, no vaults)

    decode-workers    rows/s    scaling
                 1    55,099      1.00x
                 2   104,893      1.90x
                 4   191,457      3.47x
                 8   328,763      5.97x
                12   329,170      5.97x   (8 performance cores)

Decode and write scale near-linearly with cores and need no fixing. GC tuning
does not help: GOGC=100 (default) beat 400 and 800.

The mutex profile of a decode-only run is dominated by
`runtime._LostContendedRuntimeLock` reached through
`parquetw.WriteRecord -> appendElement -> appendNode` — allocator pressure in
the Parquet writer, worth a look, but not the end-to-end limit.

## The real limit: a global vault concurrency budget

On the servers: 56 decode workers, each capable of ~25k rows/s of decode
(55k on a laptop core, Xeon ~2.2x slower), so ~1.4M rows/s of decode capacity.
End-to-end delivered 87k rows/s — about **1.5k rows/s per worker, so ~94% of
each worker's time was spent waiting on a vault**, while custody sat idle and
demonstrably capable of 2.4M rows/s.

The mechanism is in `snook-tokstage/tokclient`:

    // sem bounds requests in flight across the client, not per call.
    sem chan struct{}

One Client per process, one semaphore, shared by every decode worker.
`-custody-concurrency 64` with 56 workers is **roughly one in-flight request per
worker**, so each worker blocks on its own single round trip and the fan-out
collapses to a serial chain of round trips.

### What to change

1. Size the vault budgets relative to decode workers rather than absolutely —
   in-flight per worker (4-8) x workers, not a flat 64. Make that the documented
   relationship so raising `-decode-workers` cannot silently starve itself.
2. Re-measure end to end. Decode has ~16x headroom over what was delivered and
   custody has ~28x, so the arithmetic says 400k/s is reachable without either
   of them changing.
3. Only then revisit the HMAC client pool and the per-batch replication gate.

## Local microbenchmarks: the data structures are not the problem

    BenchmarkLookup      60.39 ns/op   0 allocs   16.5M lookups/s per core
    BenchmarkMergeScan   45.6  ns/key  0 allocs   21.9M keys/s    per core
    BenchmarkSum (HMAC)  81.74 ns/op   0 allocs   12.2M hashes/s  per core

400k rows/s needs 2.4% of one core's index capacity. Nothing here needs
optimising; every microsecond lost is a round trip or a concurrency budget.

## Local decode+write ceiling (12-core laptop, 2M rows, no vaults)

    workers 1: 55,099   2: 104,893   4: 191,457   8: 328,763   12: 329,170

    batch-rows  8,192: 276,289   32,768: 324,046   131,072: 324,069
                262,144: 330,563

Saturates at ~330k rows/s. The 8,192 default costs ~15%; anything >= 32,768 is
equivalent. CPU profile of that run: 31.6% runtime.usleep, 14.5% syscall,
7.6% madvise, 12.5% pthread cond — ~62% runtime overhead, ~4% actual Arrow
work. It is I/O and scheduling bound, not compute bound.

## Changes made

1. `vaultBudget()` in cmd/snook-extract/tok_cmd.go — the unload path now sizes
   both vault budgets as decode-workers x 4 (clamped to 512) when the flag is
   unset. An explicit flag still wins. 56 workers now get 224 in flight instead
   of 64. Unit tested; full suite green.
2. `SNOOK_BLOCKPROFILE` / `SNOOK_MUTEXPROFILE` in cmd/snook-extract/main.go —
   a CPU profile of a process that is 94% blocked samples nothing useful.
   These say where goroutines park. This is what made the analysis possible.

## Still to verify

The budget fix cannot be measured without custody and keyring running. The
harness exists: `make db-up` and `make dr-up` in snook-custody bring up Postgres
and a DR pair. That is the next step, and it belongs locally.

## Verified locally: custody + keyring stack up, measured

Brought up on a 12-core / 24GB laptop, everything contending: Postgres primary
and synchronous standby (make dr-up, standby1 streaming sync,
synchronous_commit=remote_apply), hmacsvc on a unix socket, vaultsvc, tokenize.
tokenize reported ready=true with both database and vault components healthy —
which also exercises the readiness fix (it now probes through the vault client).

2M rows, EBCDIC, card_number vault-token + ssn FPE + txt_02 mask:

    cold mint, 8 workers            : 121,625 rows/s
    warm retrieval, 8 workers       : 308,306 rows/s
    decode+write only, 8 workers    : 328,763 rows/s

The vaults cost ~6% over decode-only. They are not the bottleneck.

Warm retrieval scales with cores:

    workers    rows/s   scaling
          1    51,019     1.00x
          2    98,634     1.93x
          4   182,327     3.57x
          8   308,306     6.04x
         12   318,391     6.24x   (8 performance cores)

Concurrency budget on the warm path, 8 workers:

    budget    2:  287,885    8:  300,754   32: 294,540
             64:  291,866  256:  279,452

Flat — and that is expected. Over loopback with no TLS the round trip is
~0.05ms, so two requests in flight already saturate; there is no latency to
hide. The budget matters only in the distributed case, where the measured mean
request latency was 706ms. The local run cannot validate the budget fix; it
validates everything the budget fix was competing with.

### What this says about the targets

A laptop running the entire suite under contention does 308k rows/s of
retrieval. The eight-machine estate did 87k. The difference was not hardware.

Extrapolating per-core: ~51k rows/s per laptop core, a Xeon 6330 core at ~2.2x
slower is ~23k, and 56 workers is ~1.3M rows/s of capacity. 400k needs ~31% of
that, provided the concurrency budget is large enough to cover a 0.25ms network
RTT plus TLS — which is what vaultBudget now sizes automatically.

Mint is the harder target and the budget does not address it: the measured decay
was 9,472 -> 5,851 -> 2,849 PAN/s as the vault passed 48M cards, driven by index
maintenance in Postgres. 100k/s mint at 200M cards needs separate work.

## Fixed: the Parquet writer's decimal path

A CPU profile of a warm 2M-row unload put 57% of samples inside
`parquetw.WriteRecord`, and `math/big.nat.norm` in the flat top ten. The cause
is in gomainframe's decoders: every numeric field was accumulated in a
`big.Int`, one `Mul`/`Add` pair and one allocation **per digit**, then converted
straight back to int64 or decimal128.

    for i := 0; i < nibbles-1; i++ {
        v.Mul(v, ten)
        v.Add(v, big.NewInt(int64(nib)))   // an allocation per digit
    }

int64 holds 18 digits exactly, which covers essentially every COMP-3 and
DISPLAY field in practice. `DecodePacked`, `DecodePackedUnsigned` and
`DecodeZonedStrict` now accumulate in an int64 and allocate one big.Int at the
end, falling back to the original loop beyond 18 digits.

    BenchmarkReferencePacked9   155.2 ns/op   88 B/op   3 allocs
    BenchmarkDecodePacked9       22.7 ns/op   40 B/op   2 allocs   (6.8x)

End to end, warm retrieval, 12 workers, mean of three runs:

    before   327,892 rows/s
    after    411,269 rows/s      (+25.4%)

**411,269 rows/s exceeds the 400k retrieval target**, on a 12-core laptop
running Postgres primary and synchronous standby, hmacsvc, vaultsvc, tokenize
and the extract together.

### Correctness

Parquet output is not byte-deterministic — the same binary produces different
file hashes on consecutive runs — so hash comparison cannot verify a decoder
change. Verified instead by property test against the original algorithm:
280,000 random inputs per function across widths spanning the int64/big.Int
boundary (10-byte packed = 19 digits; 19+ byte zoned), signed and unsigned,
with error cases required to agree too. See decode/fastpath_test.go.
Suites green: mainframego 8, snook-decode 6, snook-extract 7.
