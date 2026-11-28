# 3. The owner of a durable fact is where its effect is

Accepted, 2026-09-08.

## Context

Ingestion keeps several durable facts, and they were not kept in comparable
places.

Whether a batch has been applied lives in the destination table's snapshot
summary. That works well: the fan-out into three catalogs is three separate
processes, and because each catalog's own history answers for that catalog, a
rerun after a failure part way through fills in the ones that were missed and
leaves the rest alone. The state is in the same place as the effect it guards,
so the two cannot disagree.

The watermark was not like that. How far the source had been read — the fact
that decides what the *next* extract reads, and therefore whether a day is
loaded once, twice or not at all — lived in `$StateDir/<contract>/latest`, a
symlink on the filesystem of whichever machine ran the last run. Lose that
machine and every contract begins again from nothing. Run one contract from two
machines and each holds its own answer with no way to notice they differ. Load
a table from a second orchestrator and the first has no idea.

The two facts are the same kind of fact and were being kept a filesystem and a
catalog apart.

## Decision

A durable fact is owned by the thing it is a fact about. Where a fact describes
what happened to a table, the table owns it; anything else holding a copy is a
cache and must be able to be wrong without consequence.

The watermark therefore goes onto the commit, as
`artio-load.watermark-column` and `artio-load.watermark-value`, taken from the
input manifest. `ice.LatestWatermark` reads it back from the table's own
ancestry, newest first, stopping at the first commit that names one — so a
compaction, which writes a snapshot naming none, does not read as a contract
that has never run.

The value is opaque to the loader. A SQL source's watermark is a column's
maximum; a Kafka source's is a JSON array of per-partition offsets. Both are a
`(column, value)` pair and the loader has no business knowing which it holds.

`artio-run` asks the destination before an incremental extract, through a new
`artio-load watermark` subcommand — opening catalogs is artio-load's job, and
the orchestrator's relationship with it is already "build argv and run it". Two
lines come back, column then value, so a value containing spaces, quotes or
JSON needs no escaping. The local manifest chain remains as a fallback, and is
now a cache.

## Consequences

A contract can be run from any machine that can reach the destination. The
watermark is not a property of the runner any more.

The fallback stays for two cases and is not decoration: a destination last
loaded by a version that did not record the watermark, and the window before
the first load that does. Both resolve themselves after one run.

A destination that cannot be reached at all yields no watermark, and the run
falls back to the local chain rather than failing. That is deliberate — an
unreachable catalog will fail the load a moment later with a better message
than "could not read a watermark".

A contract with mirrors has more than one owner of the same fact, so the three
answers they can give are separated and each has its own handling:

- **Every destination gives the same watermark.** That is the contract's
  position, and the next window starts there.
- **No destination gives one.** Nothing has been loaded by a version that
  records it, and the local chain answers until something has.
- **They disagree.** The contract is not at any single window: some
  destination is missing a batch another one has. This is the state a
  half-finished fan-out leaves behind, and it is the one that used to be
  answered by reading the primary and moving on — which lost the mirror's
  window, because the replay guard only refuses work it is offered and that
  work was never offered again.

Disagreement is repaired before it is reported. Every incremental run begins by
finding the most recent run that did not finish — `latest` is flipped only on
success, so anything newer than it is unfinished — and re-offering that run's
batch to every destination. The guard makes it a no-op wherever it has already
been applied, so no separate record of who acknowledged what has to be kept.

What is re-offered is a batch that was **cleared for delivery**, which is not
the same as a batch that exists. A run writes `ready-for-delivery.json` into its
run directory only once reconciliation against the sender's marker, the drift
check, both scopes of DQ, the transfer and the loader invocation the contract
resolves to have all succeeded — that is, once nothing is left but delivery.
The recovery reads that marker and nothing else.

The distinction is the difference between recovering a delivery and laundering
a rejection. A run that extracted rows and then failed its DQ wrote an extract
manifest too, and ingestion was never called for it precisely because it was
refused. A recovery keyed on "there is a manifest" would hand that batch to the
loader on the next run, and the refusal would still look like it had held,
because the fresh extraction fails the same check immediately afterwards. What
is owed is not what was extracted; it is what was extracted and then cleared.

The marker also names the batch rather than implying it. In a transfer-ingest
or ingest-only flow the manifest handed to the loader sits beside the source
files, not in the run directory, so a recovery that assumed the run directory's
extract manifest would have found nothing to replay in exactly the flows that
have no extract step.

What is *not* done there is extracting the missing window afresh. The next
extraction's window would run from the last successful run to wherever the
source is now, which is wider than the batch a mirror is missing: it re-reads
rows the destination already holds. A wider window is a different batch — a
different upper bound and a different row count make a different batch key — so
the guard admits it and the rows that landed land again. Losing a window and
duplicating one are both wrong; replaying the batch that was actually owed is
neither.

If the destinations still disagree after that replay, the run stops. Nothing
has been written, the state is nameable, and an operator can act on it. Making
progress from there would mean guessing which of two disagreeing owners of the
same fact is right.

### Where a run can fail, and what each failure may leave

Two questions have to be answered together for every failure point, because
either one alone can look right while the pair is wrong. What do the
destinations hold? And is the pipeline allowed to go and read a *new* window?

| Failure point | Destinations hold | Fresh extraction |
|---|---|---|
| Before admission — a check refused the batch | unchanged | **allowed**: nothing was cleared for delivery, so nothing is owed |
| During delivery — a mirror never received it | some have it, some do not | **allowed, after the replay**: the owed batch goes first |
| After commit, before acknowledgment | the batch, exactly once | **allowed, after the replay**: the re-offer is a no-op the guard absorbs |
| During recovery — the replay failed too | unchanged from before it | **refused**: the delivery is still owed |

Both wrong answers to the second column are data bugs rather than availability
ones. Extracting on top of an unfinished delivery duplicates rows. Refusing to
extract after a clean rejection wedges a pipeline that has nothing wrong with
it — a rejected batch is not a pending delivery, and treating it as one would
mean a single bad day's data stops every later day.

`TestTheRecoveryMatrix` is that table, and it fails if either column changes.

What this does not do: the run manifest, the ingest manifest and the lineage
events all still live in the state directory. They are records of a run rather
than facts about a table, nobody reads them to decide what to do next, and
losing them costs history rather than correctness.
