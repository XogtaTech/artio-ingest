# Where this actually wins

> **Record, August 2026: an internal argument, not a statement of what the
> product does now.** Since it was written, `artio-extract kafka` reads bounded
> windows of a topic, so there is a Kafka source (there is still no continuous
> streaming), and the measurements it asks for are in `docs/measurements/` and
> `deploy/`.

Three claims worth making, each narrowed to the version that survives a proof
of concept. The broad version of each is more exciting and would lose the deal
the first time a prospect tested it on their largest table.

## 1. Direct write, while their existing tool still extracts

**The claim that holds:** we write straight into an Iceberg table and commit it
to the catalog — snapshot, manifest, schema, column classification — from a
single process with no cluster. ADF, Glue ETL, Fivetran and the rest are
perfectly capable of landing Parquet in object storage; what they do not do is
*commit it to an Iceberg catalog with governance metadata attached*. That
normally requires Spark.

**Why that is the interesting sentence:** it means we do not have to displace
anything to be adopted. Their pipeline lands files where it already lands them;
we commit them, classify them, and produce the lineage. The wedge is the
catalog commit, not the copy.

**What I would not claim:** that ADF always stages twice. It has a direct copy
path and uses staged copy selectively — for PolyBase sinks, for format
conversion, for cross-cloud. A prospect who runs ADF daily will know this and
the overreach costs more than the point gains.

## 2. Go against Spark for append and upsert

**Append is not close, and the reason is structural.** `add_files` is a metadata
commit; the work is proportional to the number of files, not rows. A Go process
does it in about a second. A Spark job spends one to five minutes starting a
cluster before it does anything at all — and bills for it. Every enterprise I
have seen has far more small tables than large ones, and this is precisely the
shape where cluster startup is the entire cost.

The overnight run is the evidence: **54 pipelines, three engines, 2,000 rows a
table, one second of extract and one second of ingest each.** No cluster
existed at any point.

**Upsert is where I would be careful.** Our merge is copy-on-write on a single
machine: read the affected data files, filter the superseded rows, write them
back. Spark parallelises that across a cluster. On a table where the merge
genuinely needs many machines, Spark wins, and it should — that is what it is
for.

**So the defensible line is a shape, not a superlative:** we win decisively
wherever cluster startup dominates the work, which is most tables most of the
time. We do not claim to beat a fifty-node cluster on a ten-terabyte merge, and
saying so plainly makes the first claim more credible rather than less.

## 3. Memory, and streaming

**True for extract and append.** The extractor streams in batches — memory is
bounded by batch size, not table size — and append never opens the data at all.
A Go process ingesting a hundred-million-row table holds a batch, not a
partition.

**Not true for upsert today, and the reason is worth separating carefully,
because part of it is Iceberg and part of it is us.**

*Inherent to the mode.* Copy-on-write means the data files holding superseded
rows are rewritten. That is what copy-on-write is, and no implementation avoids
it. If the merge touches one row in each of fifty files, fifty files get
rewritten. That cost is Iceberg's design, not ours.

*Ours, and avoidable.* Rewriting a file does not require holding it in memory.
Parquet is row-group structured, so a rewrite can stream — read a row group,
drop the superseded rows, write it out, move on — and never hold more than one
row group. `RewriteDrop` instead takes the whole file as a byte slice, decodes
it into an Arrow table, and builds a key string for every row: three
representations of the same data, all resident, sized by the file rather than
by a row group. Everything above one row group is ours.

*Also ours: choosing copy-on-write at all.* iceberg-go v0.6 supports
merge-on-read — `performMergeOnReadDeletion`, selected by the
`write.delete.mode` table property on format version 2 and up. Merge-on-read
writes small delete files instead of rewriting data, so the rewrite disappears
and with it the memory. We do not use it, and we do not use the library's
copy-on-write path either: `artio-load` hand-rolls the rewrite and calls
`ReplaceFiles` directly, bypassing machinery that already exists.

So the fair statement to a prospect is that copy-on-write costs what
copy-on-write costs everywhere, and that our current implementation is worse
than it needs to be by a factor of the file-to-row-group ratio. Both are true.
Leading with the first would be an excuse; omitting it would be inaccurate.

**Streaming ingestion does not exist.** There is no Kafka, Kinesis or CDC
source. If "streaming" means continuous ingestion, that is a roadmap item, not
a capability. If it means the data is streamed through rather than buffered,
that is true for extract and worth saying in those words.

## What to measure in the cloud tests

The positioning above is structural reasoning plus one local benchmark. The
cloud tests are the chance to make it a number, and it is the highest-value
thing the budget buys:

1. **Same table, both ways.** Ingest a 2,000-row and a 5-million-row table into
   the same Databricks Unity Catalog table, once with `direct-ingest` and once
   with an equivalent Spark job. Record wall clock, DBU consumed, and dollars.
2. **The crossover.** Increase the row count until Spark's throughput overtakes
   our single process. That number is the honest boundary of claim 2, and
   knowing it is worth more than assuming it is far away.
3. **Many small tables.** Run all 18 EMR tables both ways. This is the shape we
   expect to win most convincingly, and a measured multiple is far better than
   "no cluster startup".
4. **Upsert memory, three ways.** Watch RSS during a merge on a large partition:
   as it stands, with a streaming row-group rewrite, and with `write.delete.mode`
   set to merge-on-read. That separates the cost Iceberg imposes from the cost we
   add, and turns "a weakness" into two numbers and a decision about which fix to
   make first. Merge-on-read is the larger win and the larger change — it moves
   work to the reader, which is the trade every MOR table makes.

Two of these need a Spark cluster we would otherwise not start, so budget
another $10–15 of Databricks time for the comparison. It is the best-spent
money in the plan: it converts three arguments into three numbers, and the
numbers are what a buyer's architect will ask for.
