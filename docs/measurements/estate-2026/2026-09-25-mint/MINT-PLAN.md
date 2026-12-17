# Mint session — five boxes

Yesterday ended with resolve understood: 427,350 rows/s on one pipeline,
764,331 across six, and tokenization proven to be the dominant cost (the
no-tokenize control ran at 381,679 rows/s, local disk and S3 were within half a
percent, the index lookup was 60 ns, and the network sat at 8% of 10 Gbit).

Minting is the path that has never been profiled.

## Boxes

    src   source: generates the corpus, runs the pipelines, writes Parquet local
    cuP   custody primary   pg + hmacsvc + vaultsvc + tokenize + gateway
    cuS   custody standby   pg only
    krP   keyring primary   pg + keyvaultd
    krS   keyring standby   pg only

No target box. Local disk and S3 measured identical, so it would cost a machine
and answer nothing. Both standbys stay on their own hosts because separating
commit contention from replication cost is question 2, and that needs a standby
that can actually be detached.

## Bring-up

    sh bootstrap5.sh src:PRIV cuP:PRIV cuS:PRIV krP:PRIV krS:PRIV
    ssh src 'cd /opt/xogta/solo && sh gen-mint.sh 20 10000000 100000000'

The corpus is 20 slices of 10M rows, each with all-distinct cards from a range
no other slice or the baseline uses, plus the 100M resolve baseline. A run takes
a fresh slice; reusing one turns a mint into a resolve and the `reused` column
in the summary is what catches that.

## The four questions

**1. Where is the concurrency peak?** The resolve curve was still rising as
concurrency fell to 32 — the peak was never found, only bounded. Sweep down.

    for c in 32 24 16 12 8 4; do
      run-mint.sh mint-c$c CU KR <slice> 1 -decode-workers $c
    done

One slice per point, so no point benefits from the one before it.

**2. Commit contention or replication?** Custody commits about twice per card.
Whether that cost is the commit itself or waiting for the standby is not
something the numbers so far can separate.

    run-mint.sh mint-sync CU KR <slice> 1          # both standbys attached
    # detach cuS, clear synchronous_standby_names on cuP
    run-mint.sh mint-nosync CU KR <slice> 1

The gate in `pgstore.RequireSynchronousReplication` refuses to assign without a
standby, which is correct, so the second run needs tokenize restarted with
`-dev-allow-unreplicated` as well as the setting cleared. It logs a warning
saying every token it assigns may not survive a failover — which is true, and is
why this is a measurement and never a mode to ship. The slice is thrown away
afterwards.

**3. What is keyvaultd doing under mint load?** GOGC=800 halved its cores on the
resolve path, where it was spending 63% of CPU collecting. The mint path has
never been profiled at all, and minting a DEK is a different shape of work from
resolving one.

    KEYRING_GOGC=100|400|800|1600, with a CPU profile at the best and worst.

**4. Can custody batch its commits?** Keyring gets 66 keys per commit; custody
gets about half a card. If that ratio is the ceiling, this is where the headroom
is — and question 2 decides whether batching commits is even worth writing.

**5. How many pipelines before GC bites?** As with resolve, but minting.

    for n in 1 2 4 6 8; do run-mint.sh mint-n$n CU KR <slice> $n; done

## Reading the output

`run-mint.sh` appends one line per run to `/srv/xogta/results/MINT-SUMMARY.txt`:

    label n=N Ss rows=R | flow=/s | pans=(/s) | assigned=(/s) | reused=N | mints=(/s) | failed=N

`assigned` is new this session — custody split its outcomes into
resolved_from_shards / resolved_from_db / assigned in a log line only, which
made the one number a mint test exists to measure readable only by parsing logs
after the fact. It is a counter now (`tokenize_pan_outcome_total`).

A healthy mint run has `assigned` ≈ `pans` and `reused` ≈ 0.

## Standing constraints

Compiled binaries only, never source. TLS between services. Copy every log back
before the boxes go — nothing here can be revisited once they are gone.
