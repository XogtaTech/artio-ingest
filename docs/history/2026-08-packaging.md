# Should this be one package?

> **Record, August 2026: an argument about packaging, overtaken in part.**
> artio-extract has since gained an object-store writer (`-out s3://...`,
> `gs://`, `abfss://`), readers for CSV, JSONL and Avro, and a SQLite driver, and
> `direct-ingest`, one write at the destination, is the default flow. The tools
> stayed separate binaries, and Artio Custody and Artio Keyring separate
> repositories.

Short answer: **yes for extract and load, no for the rest** — and the evidence
for the first half is stronger than I expected before the scale run.

## What the split costs, measured

Every bug the overnight run found was a disagreement between two components
that each believed they knew the schema:

| bug | the two disagreeing parties |
|---|---|
| Every SQL contract failed drift on run 1 | artio-ingest-api said `integer`, artio-extract said `int4` |
| Copybook contracts failed drift on run 1 (earlier) | artio-ingest-api derived the schema, artio-extract reported another |
| Manifest said `CUSTOMER-ID`, Parquet held `customer_id` (earlier) | artio-extract's manifest writer vs its own Parquet writer |
| One DSN, two formats | artio-ingest-api's Python driver vs artio-extract's Go driver |
| sqlite contracts validated and could not run | artio-run's validator vs artio-extract's driver list |

Five failures, one shape. None of them is a hard problem; each is two
implementations of a question that has one answer. That is what a process
boundary buys you when it is not paying for anything.

The runtime cost is smaller than the correctness cost, and it was measured:
79 KB per run written to local disk and read back, plus two SHA-256 passes and
a process spawn, purely to hand bytes between two programs on one host. At
2,000 rows it is nothing. Staging is O(dataset), so on a real table it is
gigabytes of pointless I/O.

## What the split buys

Less than I first wrote, and the correction matters.

I claimed `artio-ship` exists for the machine boundary. It mostly does not. It
exists because **artio-extract can only write to a local filesystem** — every
writer goes through `os.Create` — while **artio-load can already write to object
storage**, through the Iceberg FileIO it uses for upsert. The capability is in
the codebase; it is in the wrong component.

Count the I/O on `extract-transfer-ingest` today:

| step | bulk I/O over the dataset |
|---|---|
| extract | 1 write (local disk) |
| ship | 1 read + 1 write (to object storage) |
| load | none — `add_files` is metadata |
| | **2 writes, 1 read, 2 hash passes** |

If extract wrote through the same FileIO, that is one write and one hash,
computed while streaming. Three passes over the data become one, and the local
disk disappears. `extract-transfer-ingest` collapses into `direct-ingest`
pointed at a remote prefix, and there is no transfer step to run.

So the honest case for `artio-ship` is narrower: the extracting host **cannot or
must not** reach the destination store — a genuine air gap, or a policy that
refuses the host cloud credentials. That is real, and it is a deployment
constraint rather than an architectural default. It is also not obviously our
problem to solve in 3,603 lines: the manifest already makes the handoff
verifiable by digest, so any transport satisfies it — scp, managed file
transfer, a disk in the post.

The manifest is *not* what the split buys, and survives consolidation untouched:
digests, fingerprints, the hash chain across runs. `direct-ingest` already
proved the two separable — it removed the staging round-trip and kept every
manifest, drift check and lineage event.

## Recommendation

**Fuse extract and load into one binary.** They are 5,040 lines between them,
they already share the manifest format, and `direct-ingest` has them writing to
the same destination anyway. In one process the schema is read once and used
twice, which deletes the entire bug class above rather than fixing instances of
it.

**Keep `artio-run` as the orchestrator, or fold it in.** It is the largest
component at 4,116 lines, but most of that is drift, DQ, lineage and evidence —
work that belongs in the run, not in a wrapper around it. Folding it in is
defensible; keeping it is also defensible if scheduling integration stays
separate. This one is a judgement call, not an evidence call.

**Give extract an object-store writer, and `artio-ship` mostly stops having a
reason to exist.** In a fused binary this is nearly free: load already holds the
FileIO, so extract writing through it is a change of destination rather than new
capability. Doing that turns two writes and a read into one write, removes the
local staging disk, and deletes the transfer step from the common path.

Keep `artio-ship` only for hosts that genuinely cannot reach the destination,
and treat it as optional rather than as a stage in the pipeline. If that case
turns out to be rare in practice — and it should be checked before more is
invested in it — the honest move is to retire it and document scp-plus-manifest
as the supported answer, because the digest is what makes a handoff verifiable
and any transport satisfies it.

**The decode library is mainframeconv's.** artio-decode's packages were folded
into mainframeconv (Apache-2.0) on 2026-12-07; artio-extract imports
mainframeconv, and artio-decode remains only as the sampling and conversion
command, not a stage in the pipeline. Its dependency weight
(mainframe formats, EBCDIC code pages) belongs behind a build tag for installs
with no mainframe, the way Delta already is.

**Keep `artio-ingest-api`/`artio-ingest-ui` separate.** Dev-phase only, never on a production
path, and written in a different language. Consolidating it would put Python in
the run path, which the design has always refused.

**Keep `artio-custody` separate.** Different repository, different licence, and
the open-core boundary runs exactly there.

## The resulting shape

    artio           extract + load + run, one binary, one schema read,
                    writing straight to the destination store
    artio-ship      optional, and only for hosts that cannot reach the
                    destination at all
    artio-ingest-api/ui    dev-phase authoring, separate language, never in production
    artio-custody   token vault, separate repo

Four things instead of seven, and two properties worth stating plainly. The
fused binary can no longer disagree with itself about what a column is called or
what type it has. And the data is written once, to where it is going, instead of
being written locally, read back and written again.

## What this does not fix

Consolidation removes disagreements between components. It does nothing for the
two gaps that are absences rather than disagreements: no converter for
csv/jsonl/avro, and no sqlite driver. Those need code either way — though a
fused binary makes the first one much easier, because "read a CSV" becomes a
source reader rather than a new component with its own manifest contract.
