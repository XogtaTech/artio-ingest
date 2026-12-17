# Mint session, 25 Sep — what changed and what it cost

## Result

    single-pipeline mint    6,134 -> 36,764 rows/s        6.0x
    custody premint        38,197 -> 75,465 mints/s       2.0x, and decay removed
    custody WAL per 10M    ~100 GB -> 6.2 GB              16x less
    vaultsvc CPU           52.6 -> 9.8 cores              5.4x less
    retrieval, 6 pipelines                480,000 rows/s

No application code was rewritten to get this. Three Postgres settings, one Go
environment variable, and one command-line flag that was never being passed.

## The four fixes, in the order each became visible

**1. `-decode-workers` defaults to 0.** That takes the serial decode path *and*
makes `vaultBudget` return 0, so the vault client falls back to its library
default. Every run without it measures one core talking to a vault two requests
at a time. Decode of 10M rows: 30.0s -> 4.5s once passed.

**2. Checkpoint-forced WAL amplification.** `max_wal_size=1GB` against 64 GB of
shared buffers forced a checkpoint every ~20 s — `timed=0, forced=101` in a
single 10M mint — and `full_page_writes` re-emitted whole pages after each.
Custody wrote ~100 GB of WAL for a 2.9 GB database. Raising it to 64 GB with a
30 min timeout and `wal_compression=on`: zero checkpoints, 6.2 GB of WAL, double
the throughput, and the decay that two sessions blamed on "vault size" vanished.

**3. vaultsvc was 67% garbage collection.** A CPU profile put `runtime.markroot`
and friends at two thirds of its samples. It had no GOGC setting; the knob
existed for tokenize and keyvaultd but not for the service doing the most work
on the mint path. GOGC=800: +56% throughput for 5.4x less CPU.

**4. Synchronous replication is where it now stands.** At parallel-load
concurrency, 432 backends in `IPC:SyncRep` and 291 in `LWLock:SyncRep`. Not a
slow standby — lag was 113 kB — but the per-commit round trip plus contention on
the wait queue.

## Minting and retrieval are not the same question

    retrieval   1 -> 6 pipelines   192k -> 480k rows/s   scales, source-bound
    minting     1 -> 2 pipelines    36k ->  37k rows/s   flat,  commit-bound

Last night's 427k/764k were retrieval. Minting saturates at ~37k/s however many
loads arrive, because every assignment commits and every commit waits for the
standby. The two should never be quoted as one ingestion number.

## Measurement notes

- Counters for both vaults had to be written first. Custody's assigned/resolved
  split existed only in a log line; keyring's mint counter did not exist at all,
  so last night's harness scraped an absent series and reported zero mints all
  night.
- The corpus is deliberately the worst case: one distinct card AND one distinct
  customer per row, so nothing collapses in the client dedupe. A real issuer
  file would show higher row-flow for the same mint rate.
- Mint rate is not flow rate. premint reports distinct values minted per vault
  per second; only the unload figures are rows end to end.
