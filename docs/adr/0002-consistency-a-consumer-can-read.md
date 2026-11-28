# 2. A consistency model a consumer can read

Accepted, 2026-09-08.

## Context

Ingestion lands in three catalogs at once — Glue, BigLake and Unity — and it
does so as three separate `artio-load` processes, run one after another by
`artio-run`. Each commits into its own catalog against its own copy of the
files. That is deliberate: the replay guard's state then lives in the same
place as the effect it guards, so a rerun after a failure part way through the
fan-out fills in the catalogs that were missed and leaves the rest alone.

The consequence is that the three catalogs are not the same at every instant.
They converge; between the first commit and the last they disagree, and if one
of them fails they disagree until the next run. That is the platform's actual
consistency model and it is a reasonable one.

What was missing was any way for a consumer to see where in it their catalog
sat. The only thing on a snapshot was the batch key, which answers "has the
loader applied this" and nothing a reader wants. The business date — the fact
a reader actually needs — was in the run manifest, a JSON file on the machine
that ran the load, unreachable from another cloud and often from another team.

So a reader of the Azure mirror could see rows and snapshots and could not
find out whether day 3 had arrived, except by asking a person.

## Decision

The promise is eventual convergence per catalog, and it is published on the
data rather than asserted in a document.

Every commit carries `artio-load.business-date`: the day the batch was for.

A commit that made that day whole in the table also carries
`artio-load.day-complete=true`. Only a snapshot load sets it, because only a
snapshot load knows: it replaces the day's partition entire. An append may be
one batch of several and the loader cannot tell whether more are coming, so it
records the date and claims nothing further.

`ice.LatestBusinessDate` reads the answer back from the table's own ancestry,
newest first, stopping at the first commit that names a day — so a later
commit that names none, a compaction or a property change, does not hide it.

## Consequences

A consumer asks the catalog it is already reading. No run manifest, no second
cloud, no service: the question "how far has this catalog been brought" is
answered by the table.

The weaker statement is the one that is made. "Rows for this day have landed"
and "this day is finished" are different claims and are recorded differently,
so a consumer that needs the second cannot accidentally read the first as it.

The three catalogs still diverge during a fan-out. Nothing here changes that,
and making it not so would mean a commit across three clouds that blocks on
the slowest — a promise the platform does not want to make and could not keep
when a cloud is unreachable. What changes is that the divergence is visible to
the people it affects.

`artio-run` passes `-business-date` to every load, including the mirrors, so
each catalog records the same day for the same batch.
