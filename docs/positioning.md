# Where this actually wins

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

**Not true for upsert today, and this one is a real gap.** `RewriteDrop` takes
an entire data file as a byte slice, materialises it as an Arrow table, and
builds a key string for every row. Memory scales with the size of the affected
files, and on a large partition that is exactly the profile we are claiming to
avoid. It is fixable — the rewrite could stream row groups and never hold more
than one — but it is not fixed, and it should not be sold as if it were.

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
4. **Upsert memory.** Watch RSS during a merge on a large partition. It will
   show the gap in claim 3, and it turns a weakness into a prioritised fix with
   a number attached.

Two of these need a Spark cluster we would otherwise not start, so budget
another $10–15 of Databricks time for the comparison. It is the best-spent
money in the plan: it converts three arguments into three numbers, and the
numbers are what a buyer's architect will ask for.
