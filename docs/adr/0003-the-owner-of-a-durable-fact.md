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
`snook-load.watermark-column` and `snook-load.watermark-value`, taken from the
input manifest. `ice.LatestWatermark` reads it back from the table's own
ancestry, newest first, stopping at the first commit that names one — so a
compaction, which writes a snapshot naming none, does not read as a contract
that has never run.

The value is opaque to the loader. A SQL source's watermark is a column's
maximum; a Kafka source's is a JSON array of per-partition offsets. Both are a
`(column, value)` pair and the loader has no business knowing which it holds.

`snook-run` asks the destination before an incremental extract, through a new
`snook-load watermark` subcommand — opening catalogs is snook-load's job, and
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

What this does not do: the run manifest, the ingest manifest and the lineage
events all still live in the state directory. They are records of a run rather
than facts about a table, nobody reads them to decide what to do next, and
losing them costs history rather than correctness.
