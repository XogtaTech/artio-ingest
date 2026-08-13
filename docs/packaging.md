# Should this be one package?

Short answer: **yes for extract and load, no for the rest** — and the evidence
for the first half is stronger than I expected before the scale run.

## What the split costs, measured

Every bug the overnight run found was a disagreement between two components
that each believed they knew the schema:

| bug | the two disagreeing parties |
|---|---|
| Every SQL contract failed drift on run 1 | snook-api said `integer`, snook-extract said `int4` |
| Copybook contracts failed drift on run 1 (earlier) | snook-api derived the schema, snook-extract reported another |
| Manifest said `CUSTOMER-ID`, Parquet held `customer_id` (earlier) | snook-extract's manifest writer vs its own Parquet writer |
| One DSN, two formats | snook-api's Python driver vs snook-extract's Go driver |
| sqlite contracts validated and could not run | snook-run's validator vs snook-extract's driver list |

Five failures, one shape. None of them is a hard problem; each is two
implementations of a question that has one answer. That is what a process
boundary buys you when it is not paying for anything.

The runtime cost is smaller than the correctness cost, and it was measured:
79 KB per run written to local disk and read back, plus two SHA-256 passes and
a process spawn, purely to hand bytes between two programs on one host. At
2,000 rows it is nothing. Staging is O(dataset), so on a real table it is
gigabytes of pointless I/O.

## What the split buys

Exactly one thing: **the ability to run the stages on different machines.**
That is why the manifests and the custody chain exist, and it is a real
requirement — mainframe extract on-prem, load in cloud, something moving bytes
between them. `snook-ship` exists for precisely that.

It is worth being clear that the manifest is *not* what the split buys. The
manifest is the evidence artifact and it should survive consolidation
untouched: digests, fingerprints, the hash chain across runs. `direct-ingest`
already proves the two are separable — it removes the staging round-trip and
keeps every manifest, drift check and lineage event intact.

## Recommendation

**Fuse extract and load into one binary.** They are 5,040 lines between them,
they already share the manifest format, and `direct-ingest` has them writing to
the same destination anyway. In one process the schema is read once and used
twice, which deletes the entire bug class above rather than fixing instances of
it.

**Keep `snook-run` as the orchestrator, or fold it in.** It is the largest
component at 4,116 lines, but most of that is drift, DQ, lineage and evidence —
work that belongs in the run, not in a wrapper around it. Folding it in is
defensible; keeping it is also defensible if scheduling integration stays
separate. This one is a judgement call, not an evidence call.

**Keep `snook-ship` separate and optional.** It is the only component that
exists for the machine boundary, and a deployment that does not cross one
should not carry it. 3,603 lines of cloud SDKs that most installs will never
execute.

**Keep `snook-decode` as a library, which it already is.** snook-extract
imports it; it is not a separate binary in the pipeline. Its dependency weight
(mainframe formats, EBCDIC code pages) belongs behind a build tag for installs
with no mainframe, the way Delta already is.

**Keep `snook-api`/`snook-ui` separate.** Dev-phase only, never on a production
path, and written in a different language. Consolidating it would put Python in
the run path, which the design has always refused.

**Keep `snook-custody` separate.** Different repository, different licence, and
the open-core boundary runs exactly there.

## The resulting shape

    snook           extract + load + run, one binary, one schema read
    snook-ship      optional, for deployments that cross a machine boundary
    snook-api/ui    dev-phase authoring, separate language, never in production
    snook-custody   paid vault, separate repo

Four things instead of seven, and the one that matters is that the fused binary
can no longer disagree with itself about what a column is called or what type
it has.

## What this does not fix

Consolidation removes disagreements between components. It does nothing for the
two gaps that are absences rather than disagreements: no converter for
csv/jsonl/avro, and no sqlite driver. Those need code either way — though a
fused binary makes the first one much easier, because "read a CSV" becomes a
source reader rather than a new component with its own manifest contract.
