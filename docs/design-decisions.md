# Design decisions

Why the code looks the way it does. Code comments say *what* and point here;
this file holds the *why*. Measurements are in `docs/measurements/`.

---

## Extract stages run concurrently

`pipeline.Run` did read → transform → write for one batch before starting the
next, so while a batch was enciphered nothing was read or written. Three
goroutines with one batch buffered at each seam; order preserved, no interface
change.

`Reader.Next` documents that a batch is the caller's only until `Next` is called
again, and the Parquet source means it — it returns the record reader's current
record. Serial `Run` was safe by construction; overlapping is exactly that case,
so batches are retained on the way in and released after the write. A transform
may return its input unchanged, so the output is released only when it is a
different record.

`RunSerial` is kept as the oracle: a test asserts both produce identical shards,
digest for digest. A concurrency bug that reordered or dropped a batch would
otherwise have nothing to fail against.

**Measured:** 1180 ms → 697 ms, CPU flat, +2.2% resident.

---

## Transforms run on N workers, reordered before the writer (`-transform-workers`, `-in-flight`)

One transform goroutine with one batch per seam was right on a laptop and wrong
at scale: while tokenize waited on a custody or keyring round trip nothing else
was transformed, which capped a 112-core box at ~87k rows/s with the vaults
>85% idle (`estate-lab/FINDINGS-retrieval.md`, "The actual cause").

`pipeline.RunWith` numbers each batch as it is read, runs the whole transform
chain for a batch on whichever of N workers takes it, and the writer takes
batches strictly by number from a small reorder buffer, so the files are still
byte for byte `RunSerial`'s. A semaphore taken before `Next` and returned after
the write bounds the batches resident at `InFlight`, which is the memory
budget (at 131,072 rows a batch is ~64 MB; 16 in flight is ~1 GB). Defaults:
`ARTIO_TRANSFORM_WORKERS` / `ARTIO_IN_FLIGHT`, else min(GOMAXPROCS, 8) workers
and twice that in flight; the CLI flags override both. Transforms must be safe
for concurrent `Apply` (tokstage, the dq evaluator and the key collector
already lock their own state). The earliest-stage, then earliest-batch, error
wins. The unload path is unaffected: the decode loop (mainframeconv's, formerly
artio-decode's) owns it and runs one chain per `-decode-workers`.

premint now sizes its vault clients with the same `vaultBudget` the unload
uses; at the library default of 2 the keyring paced minting at 15.9k/s on a
98%-idle box. The derived keyring budget is capped at 128 per pipeline
(`MaxKeyringInFlightPerPipeline`): 896 callers against a 600-connection pool
deadlocked keyring.

---

## Framing is a separate question from encoding (`record_format`)

An EBCDIC file may be fixed (F/FB), RDW (V) or BDW (VB). The contract had no
field for framing, so `cfgFor` built a decode config with `RecordFormat` at its
zero value — `FormatFixed`. Every contract-driven unload decoded as fixed.

That is the failure mode `encoding` was added to prevent, one field over: a
variable-length file read as fixed does not error. It produces a Parquet file
that opens cleanly and is wrong from the first record. The UI had the same
conflation in a smaller form, gating parallel decode on "has a copybook or
layout" — a copybook describes V and VB files too.

Now `source.record_format` is authored, defaulted to `fixed` at load, validated
against `fixed|rdw|bdw`, passed as `-record-format`, and threaded into the
sample path as `artio-decode -format` so a preview decodes the way the run will.

`decode_workers > 1` is refused at author time on non-fixed framing. The reason
is arithmetic, not EBCDIC: a variable-length record carries its length in its
own bytes, so a range boundary cannot be computed without scanning to find it.
The non-fixed path builds a boundary index by reading the whole file into
memory, which is not available at 24GB.

---

## What the variable-length test found

Two defects the field alone did not fix, both found by running a real V-format
file rather than by reading the code.

`cfgFor` built a bare `config.Config` literal instead of starting from
`config.Default()`. The RDW and BDW descriptors are big-endian and count
themselves; a zero-valued struct says the opposite of both, so the first RDW
read failed with `short RDW record`. `VariableSizeOccurs` was false too, which
silently disabled the ODO refusal in `parallelSafe`.

A copybook with ODO read as fixed panicked inside the Arrow builder with a
row-count mismatch, naming neither the file nor the cause. ODO means the record
length varies, so fixed framing contradicts the copybook; it is now refused
before the source is opened.

**The silent case, measured.** 1008 records, V-format, 48-byte bodies. Read as
fixed the file divides evenly, so nothing catches it: exit 0, no warning, 1092
rows. Every field is shifted by the 4-byte RDW. 252 of those rows carried six or
more consecutive PAN digits in `merchant` and `txn_date` — columns the
tokenization config does not protect, because the PAN is supposed to be in
`card_number`. A run in that state reports success and writes cleartext card
data to the destination, which is §4.1 broken by a defaulted field.

---

## The file is asked what its framing is (`skip_framing_check`)

Declaring the framing is not enough, because a wrong declaration mostly does not
fail. Measured on a 1000-record VB file with 158 blocks:

| declared | rows | exit | what happened |
|---|---|---|---|
| `bdw` | 1000 | 0 | correct, 0 field mismatches |
| `rdw` | 158 | 0 | one row per block; 842 records dropped, nothing said |
| `fixed` | — | 2 | refused by the ODO check |

The `rdw` row is the dangerous one: a plausible row count, exit 0, and the last
four PAN digits shifted into `merchant` again. The other direction (a V file
read as `bdw`) fails on its own with `short blocked record`.

So the head of the file is sniffed and a declared framing it contradicts is
refused. The discriminator is not a heuristic: both V and VB tile at the outer
level, and what separates them is that a VB block's payload tiles *again* into
records while a V record's payload does not. Descriptors must also carry two
zero bytes after the length and land exactly on the next one, which is what
keeps text records from reading as descriptors.

Only a confident reading contradicts anything — three tiling frames minimum,
64KB read, `unknown` otherwise. Checked against all 28 decode fixtures: zero
false refusals. `skip_framing_check` is the way out if it is ever confidently
wrong, because a check with no override is its own outage.

---

## Fixed framing decodes in parallel (`decode_workers`)

Every record is the same width, so boundaries are arithmetic — no index, no
scan, no bounds query — and a range decodes without reference to any record
outside it. The decode was using 1.96 cores of twelve.

`convert.RunFilesSharded` already existed but opens its own output files, so it
bypasses the sink, digests, spill and manifest a contract run must produce. This
is the same idea wired through them.

Refused rather than degraded when a file cannot be split: variable framing, a
length in the record's own bytes, ODO, a global record-id counter, hierarchical
segment ids. Gzip is sniffed from the magic number, not trusted from the flag —
a file that is gzip without anybody saying so would be cut at offsets that are
not record boundaries and are not anything else either.

`recordSpans` is separated and tested directly because it is the whole
correctness argument: a gap drops records, an overlap duplicates them, and
neither fails — both produce a Parquet file that reads perfectly and is wrong.

**Measured:** 50M records, 1056s → 258s (4.1x). Twelve workers no better than
eight, 12% more CPU.

---

## `decode_workers` and `shard_bytes` compose

They answer different questions — how many pieces are decoded at once, and how
large a piece is — but both divided the output, so they were mutually exclusive
and you had to choose between the speed and the memory.

Ranges are sized from the shard target and run through a pool, so however many
parts there are, only `workers` outputs are open. Residency belongs to the open
writers, not to the parts.

The shard opener recorded names and digests by call order, which equals the
shard index only while one goroutine calls it. It is keyed by index now: a
digest recorded against the wrong shard is a manifest that lies about which
bytes are where.

Range boundaries depend only on file size and shard target, never on worker
count, so output does not depend on how much of the machine it was given.

**Measured:** 10M rows, 49.5s at 440 MiB. Residency flat from 5M to 20M rows.

---

## Commit granularity (`batch_rows`, `vault_window`)

One tokenize request is one transaction, and one transaction is one synchronous
replication round trip — so request size is the commit granularity of the assign
path. Nothing could set it.

`tokclient.plan()` divides a batch to use the configured concurrency, so 8192
rows at concurrency 4 became four requests of 2048. Design line 387 assumes
100k+ rows per commit.

`Window` defaults to 10k because §4.1 suggests it, not because the engine
enforces it — the endpoint bounds a body by bytes (64MiB against a ~20-byte
PAN).

**Measured:** the benefit saturates by 32k. 100k is fractionally slower and
costs 2.9x 32k's memory, which undoes the bounded-memory work above.

---

## `vault_concurrency` is a budget on someone else

The in-flight gate was created inside `Tokenize`, one per call —
indistinguishable from a client-wide gate while one goroutine fed the stage.
Parallel decode broke that: eight workers meant eight gates, so a run told 4 put
32 requests on the vault.

Not a throughput bug. The contract says why: the vault is shared, an
authorisation service with card traffic on it, so a bulk load that helps itself
to all of it is a bulk load that takes down payments.

---

## The retry budget must outlast a restart

3 attempts over 0.75s, against a tokenize service that spends 7.3s rebuilding
its delta and refuses to start until a synchronous standby returns.

Because the stage fails closed rather than writing cleartext, exhausting the
attempts aborts the run — hours of work for an eight-second blip. Retrying is
safe: the engine assigns a token once per value for life.

Six attempts, five waits doubling from 500ms to an 8s ceiling: 15.5s, inside
a 90s budget for the whole batch (`MaxElapsed`). The ceiling matters as much as the
count: doubling forever turns a dead vault into a run that never finishes.

---

## The destination is checked before the extract

A 50M-row run extracted for 196s, wrote 24GB across 183 shards, then failed with
`NoSuchTableException`. The same question through the same binary answers in
69ms.

Refusal, not warning: there is nothing useful to do with output staged against a
table that will not accept it. Skipped when `create_if_absent` is set, and not
asked at all for a files destination — a prefix that does not exist is created
by writing to it.

Exit 2 from `artio-load` means it did not understand the request, which is what
a binary older than the `catalog` verb does. Not being able to ask is not being
told no.

**Measured:** 196.59s → 0.297s for the same misconfigured contract.

---

## `direct-ingest` is the default; staging is opt-in

The staged shape was the default because it was once the only shape, from when
the stages ran on different machines. On one host it is a full write and a full
read of the whole dataset, plus a second hash pass, to hand bytes between two
processes that could have shared them.

A declared `transfer` keeps the staged shape — a transfer means the bytes go
elsewhere before being committed, which is the opposite of writing them at the
destination.

The legacy `"direct"` alias still means extract-ingest. Renaming it would
quietly change what existing contracts do.

The append guard tests the effective flow now, not the declared field. `Run.Flow`
is empty whenever a contract does not name a flow, so a scaffolded contract that
inferred extract-ingest and asked for append walked past the guard written to
stop exactly that pairing.

**Migration:** direct-ingest needs `landed_prefix`, which append already required
and upsert did not. Those contracts fail at validate rather than at run, and the
message names both remedies.

---

## scd2 is refused at author time

It could never run: `artio-load` has no scd2 mode, and the runner refused it in
`ingestArgv` — after the extract had read the whole source.

This is not a gap waiting to be closed. SCD2 needs the target's history:
either the run reads it back to find what changed, or the target computes the
delta. Both are a second pass over data this platform deliberately reads once,
so it is not on the ingestion roadmap — not deferred, not scheduled. The design
that described how to build it has been taken out of the scaffolding document
rather than left there reading as intent.

Refused with what to use instead. The fields still parse, so an existing
contract loads and is told why rather than failing to load. Removed from the UI
selector and the scaffold, because offering a mode the contract refuses is
offering a trap — and later from the authoring API, which had gone on accepting
it as a free string after both of those, so the trap was still reachable by
anything speaking to the API directly.

The `load.scd2` history block is not part of this and stays. The engine accepts
it on an upsert, defaults its columns and validates the ones it names; the
liverun driver exercises exactly that shape. Only the mode is gone.

---

## A run that transmitted no lineage says so

`governance.Emit` takes an empty URL as "no collector configured" and returns
nil. Right behaviour, wrong report: 113 runs across six catalogs wrote a valid
document beside every manifest, sent none of it, and reported success.

Not fatal and the events are on disk either way. A run that emitted nothing only
needs to be distinguishable from one that did.

**Open:** the collector is environment-only, so a contract cannot declare that
lineage is expected. Tokenization has the equivalent and fails closed.

---

## One read, several destinations (`mirrors`)

`Sink` is two lines — `Create(n) (io.WriteCloser, name, error)` — so writing to
more than one place is a sink that wraps sinks. Each shard opens a writer at
every location and the writes and closes run concurrently, which is the whole
point: for an object store the upload completes on `Close`, so doing them in
turn would cost the sum rather than the slowest.

The alternative is running the extract once per destination. That reads the
source twice, costs twice, and can return two different answers if the source
moved in between — which for a DR copy is the one thing it must not do.

The digest is taken above the fan-out, so the copies are byte-identical by
construction rather than by comparison afterwards. Verified on a 1000-record
blocked file to three locations: same size, same SHA256, one read.

**Fails closed.** Any location failing fails the shard and the run, and the
error names which. A mirror that quietly did not receive the bytes is believed
to exist until the day it is needed, which is worse than not having asked for
one. The same reasoning refuses a location named twice, and a mirror equal to
the landed prefix: two writers racing for one object, with the run reporting a
copy it does not have.

The manifest records the mirrors beside the digest that covers them, because an
unrecorded copy is one nobody can be held to.

---

## Authoring paths are dev's paths, and dev's are everyone's

A pipeline is authored against files on somebody's laptop, because that is what
the sampler has to read to show a schema. Deployed, none of those paths exist.

The default is that they do. Authored paths are used by every environment, and
an environment that keeps things elsewhere states only what differs:

    source:
      data: /Users/someone/Desktop/CUSTOMER.EBCDIC   # dev, and the default
    paths:
      prod:
        data: /mnt/mainframe/drop/CUSTOMER.EBCDIC
        landed_prefix: s3://prod-landing/customer

Omit `paths` and nothing changes anywhere — which is what every contract written
before this says, so they all keep working untouched. What an environment does
not mention it inherits, so a `prod` that only moves the data file keeps the
authored copybook.

`artio-run run c.yaml -env prod` selects it; no `-env` uses what was authored.
Overrides are applied *before* validation, so they are checked exactly like
authored values rather than slipping in behind them.

**A name with no entry inherits**, which is the same rule one level up: only
what differs is written down, so an environment with nothing of its own has
nothing to say. It is said out loud rather than silently — `-env prd` against a
contract that knows `prod` runs on the authored paths and prints which paths it
used and what the contract describes. An environment with nothing to say and a
misspelt one are indistinguishable from inside the loader, so the log is where
that gets resolved.

The run manifest records which environment was used. A run that read somewhere
other than what the contract says on its face has to say so.

---

## These numbers belong to this machine

12 cores, 24GiB, NVMe, whole stack inside a 15.58GiB Docker VM.

Re-measure on a bigger box: `decode_workers` (cores), `batch_rows` (memory per
worker), `shard_bytes` (memory), `shared_buffers` (RAM vs working set — this one
*reverses*), `vault_concurrency` (the vault's capacity, not this host's).

What holds: the decode divides arithmetically; batch benefit is a curve with a
knee; the assign path does not want fan-out; one WAL per cluster means
partitions are not replication streams. So does everything found by reading
rather than timing.
