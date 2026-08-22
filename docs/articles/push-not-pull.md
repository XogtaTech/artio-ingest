# 100 million mainframe records, one laptop, and nothing opened to the cloud

*Decoding 45 GiB of EBCDIC, format-preserving-encrypting 200 million values, and
committing the result to Iceberg with column-level lineage — on a 12-core
machine, in under nine minutes.*

---

There is a shape almost every cloud ingestion tool has in common, and it is
easy to miss because it is the same shape in all of them.

The tool runs in the cloud. Your data is on-premises. So the tool reaches *in*.
Whether that is a self-hosted integration runtime, an agent, a VPN, a
PrivateLink endpoint or a firewall rule for a range of published IPs, the
direction of travel is the same: something outside your network initiates a
connection to something inside it, and your job is to make that possible.

Everything downstream follows from that one decision. The credential for your
mainframe extract, your Db2 instance, your customer database, has to be
reachable by the thing in the cloud. Your network team has to be persuaded. The
audit conversation is about what the cloud can reach, and it is a long one.

This article is about running it the other way, and about what that costs in
compute — which turns out to be a laptop.

I am going to show you a real run: **100,000,000 records of wide EBCDIC
mainframe data, 100 fields per record, 45.54 GiB**, decoded, protected and
landed. Every number here is measured, on the machine described, and I have
included the ones that are unflattering.

![The pipeline list](images/01-pipelines.png)

---

## 1. Push, not pull — and what that actually forecloses

The architecture is one sentence: **the process runs where the data already
is, and it only ever makes outbound connections.**

Concretely, on the source side:

| | Pull (the common shape) | Push (this) |
|---|---|---|
| Who initiates | The cloud, inward | The on-prem process, outward |
| Inbound firewall rules | Required | **None** |
| Where source credentials must be reachable from | The cloud tenancy | The on-prem host only |
| What an attacker who owns the cloud tenancy gets | A path to your network | Object storage and a catalog |
| What has to be exposed for a new source | Another route in | Nothing |

That last row is the one that compounds. In a pull architecture every new
source is a new negotiation with the network team. In a push architecture, the
tenth source is the same as the first: a process on a machine that already has
access, making the same outbound connection it made before.

**What I am not claiming.** I am not claiming nobody else can be deployed this
way — plenty of tools have a self-hosted runtime, and a determined architect
can push with most of them. The claim is narrower and, I think, more useful:
in this design push is the *only* mode, so there is no configuration in which
it degrades to pull, and there is no inbound path to review because none was
ever built. That is a property you can audit by reading a firewall table
rather than a product manual.

The interesting question is what push *costs*, because the reason the industry
drifted to pull is that the cloud has the compute. If pushing means putting a
Spark cluster in your data centre, you have not saved anything.

So: what does it actually take?

---

## 2. The machine, and the data

**Machine.** Apple M4 Pro (`Mac16,8`), 12 cores, 24 GiB RAM, NVMe, macOS 26.5.
No cluster, no cloud, nothing else started for the run.

That is the whole point of the exercise. It is a laptop. If a laptop does this,
the "small VM in the DMZ" that a bank will actually give you does it too.

**Data.** A synthetic card-issuer customer extract, generated to look like the
real thing:

- **100,000,000 records**, fixed-length, **489 bytes each** = **48,900,000,000
  bytes (45.54 GiB)**
- **EBCDIC, code page cp037** — a generator that wrote ASCII and called it
  EBCDIC would make the whole measurement meaningless, so the character table is
  explicit in the generator
- **100 fields per record**, deliberately mixed:
  - 30 × `PIC X(6)` — DISPLAY text
  - 40 × `PIC 9(4)` — DISPLAY numerics
  - 26 × `PIC S9(5)V9(2) COMP-3` — packed decimal, sign nibble and all
  - plus `CUST-ID PIC 9(10)`, `CARD-NUMBER PIC X(16)`, `SSN PIC X(9)`,
    `PHONE PIC X(10)`

COMP-3 matters here. Packed decimal is not a string you can read; it is two
digits per byte with a sign nibble, and it is the format that makes people give
up on mainframe files and ask the mainframe team for a CSV — which is its own
security conversation, because now there is a cleartext CSV.

---

## 3. Authoring it

Before the numbers, the thing that produces them. A pipeline here is **one YAML
contract**: what it reads, the schema, which columns hold personal data and what
is done about them, where it lands, and what has to be true for the run to be
allowed.

### The source: encoding and framing are different questions

![Choosing a copybook source](images/02-source-empty.png)

This is the first place most tools get mainframe data wrong. **Encoding** is how
bytes become characters — EBCDIC with a code page, or ASCII. **Record format**
is how the file says where one record ends — fixed, RDW for variable-length
records, BDW for blocked ones. They are independent. An EBCDIC file can be
fixed *or* variable, and a tool that treats "EBCDIC" as a synonym for "fixed"
will read half of them wrong.

![The source, filled in](images/03-source-filled.png)

Wrong here is not loud. Measured on a 1000-record VB file with 158 blocks:

| declared framing | rows out | exit code | what happened |
|---|---|---|---|
| `bdw` | 1000 | 0 | correct |
| `rdw` | **158** | **0** | one row per block — 842 records silently dropped |
| `fixed` | — | 2 | refused |

Exit zero. No warning. 842 records gone.

It gets worse. A 1008-record V-format file read as fixed happens to divide
evenly, so nothing catches it: exit 0, 1092 rows, every field shifted by the
4-byte record descriptor. **252 of those rows carried six or more consecutive
PAN digits in `merchant` and `txn_date`** — columns the tokenization config does
not protect, because the card number is supposed to be in `card_number`. A run
in that state reports success and writes cleartext card data to the destination.

That is why the file is *sniffed* before it is read, and why a declaration that
disagrees with the bytes is reported rather than trusted.

### Reading the schema

**6.0 seconds** to read 100 fields from the copybook. Not typed in, not
inferred from a sample — read from the COBOL that defines the record.

### Classification: proposals, not decisions

**45.0 seconds** to classify 100 columns against 200 sampled rows using 13
recognisers.

![The classifier's proposals](images/05-classify-result.png)

![All 100 columns proposed](images/05b-classify-full.png)

It flagged **3 of 100** columns and left 97 alone. That ratio is the useful
part: a classifier that flags everything has told you nothing, and one that
flags nothing is not running. Here is the one worth the whole feature:

![The classifier disagreeing with itself](images/06-col-ssn.png)

> **disagree** — Values look like `ABA_ROUTING_NUMBER`, the name suggests
> `US_SSN`. A person has to decide.

A nine-digit number is a nine-digit number. The values recogniser sees a bank
routing number; the column is called `ssn`. Both are reasonable and they cannot
both be right, and the useful behaviour is to say so rather than to pick one and
present it with a confidence score.

And `card_number`:

![card_number classified PCI](images/06-col-card_number.png)

`CREDIT_CARD`, confidence 1.00, matched in 10% of sampled values, name agrees.
Class PCI. The protection dropdown offers `vault-token` but this installation
has no licensed vault, so it says so in the option itself rather than failing
later.

And `phone`, where both halves agree and nothing needs deciding:

![phone classified PII](images/06-col-phone.png)

`PHONE_NUMBER` at 0.75 confidence in **91%** of sampled values — the high hit
rate that a real phone column produces, against the 10% that a card column
produces because most sampled rows have to match the Luhn check to count.

That downgrade is not silent. It is written into the contract:

```yaml
- name: card_number
  class: pci
  mode: fpe
  downgraded_from: vault-token
  downgrade_reason: no_licensed_vault
  descoping: none
  acknowledged_by: Rajesh (100M benchmark)
  acknowledged_at: '2026-08-22T13:00:00Z'
```

FPE is reversible with the key. It is pseudonymisation, not descoping, and a
contract that quietly used it where a vault token was intended would be lying
about the compliance position. So someone accepts it by name, and every run
reports it.

### The contract

![The contract page](images/07-contract.png)

Then `validate`, which runs the engine's own validator:

```
valid: card-txn-100m
  flow: direct-ingest
  load: append
  fields: 100
  fingerprint: sha256:1b73decc02e0e61623f2ebd1a683cf4c5884f7f7e4693983e4dc8e64e3d785a5
```

An invalid contract is not written to disk and not pushed to git. A file that
the runner will refuse is worse than no file, because it looks like a finished
pipeline right up to the moment somebody deploys it.

### Publishing

![The git remote](images/08-remote.png)

The contract's home is a repository, so the same action that validates it can
open a pull request or push it. Worth noting for the security story: **there is
no box to paste a token into.** The settings *point at* a credential — an
environment variable, or a file on the machine — and it is read at the moment
it is used. Same rule as the database DSNs. Nothing in this product stores a
secret.

---

## 4. The numbers

The run: decode 100M EBCDIC records, apply FF1 format-preserving encryption to
`ssn` and `phone`, write Parquet.

```
snook-extract unload \
  -copybook cust100.cpy -data big100.dat \
  -out out/part.parquet -decode-workers 8 \
  -tokenize '[{"name":"ssn","class":"pii","mode":"fpe","tweakScope":"column"},
              {"name":"phone","class":"pii","mode":"fpe","tweakScope":"column"}]'
```

### Headline

| | |
|---|---|
| Records | **100,000,000** |
| Input | 45.54 GiB EBCDIC, 489 B/record |
| **Wall clock** | **525.4 s — 8 min 45 s** |
| CPU time | 4,828 s (4,736 user + 92 sys) |
| Parallelism | **9.19×** of 12 cores |
| Throughput | **190,341 rows/s** |
| Input rate | 93.1 MB/s |
| **FF1 values enciphered** | **200,000,000** (380,681/s) |
| Peak RSS | **3.44 GB** |
| Output | 55.2 GiB Parquet, 8 shards × 12,500,000 rows |

Eight shards of *exactly* 12,500,000 rows each. That is not luck — a
fixed-length record file can be divided by arithmetic, because record *n*
starts at byte *n × 489*. No index, no scan to find boundaries, no coordination
between workers. It is the property that makes this parallelisable at all, and
it belongs to the file format rather than to any clever code.

### Does it scale?

The same harness was run at 50M previously. Same machine, same shape:

| rows | workers | wall | rows/s | peak RSS |
|---|---|---|---|---|
| 50,000,000 | 8 | 258 s | 194,079 | 2.11 GB |
| **100,000,000** | **8** | **525.4 s** | **190,341** | **3.44 GB** |

**2.04× the wall clock for 2× the rows.** Throughput within 2%. Linear, and
linear is the only interesting answer — a tool that is fast at 10M and quadratic
at 100M is a demo.

The memory is the part I did not expect to be so tidy. The 50M measurement
produced a model: about **33 MiB of resident memory per million rows**, linear,
because residency tracks the file rather than the batch in hand. Extrapolated to
100M that predicts 3.46 GB.

**Measured: 3.44 GB.** Within 0.6% of a model fitted on half the data.

Which means the sizing question has an answer you can compute rather than
benchmark: 3.4 GB for 100M rows on a 24 GB machine, and the shard-bytes setting
bounds it further if you need it to.

### Where the time actually goes

Two findings from the same harness worth carrying over, because they are the
opposite of what people assume:

- **FF1 is not the cost.** The same 1M-row file took 20.6 s with three
  enciphered columns and 19.4 s with none. **Encryption is ~6% of the run.**
  The decode is the run.
- **More vault concurrency does not help.** Raising in-flight tokenization
  requests from 4 to 16 to 32 spent CPU to arrive at the same wall clock.

The intuition "encryption will be the bottleneck" is wrong here by an order of
magnitude. Unpacking COMP-3 and building Arrow arrays is the bottleneck.

### One core versus the machine

The comparison that matters for the "small machine" claim is what happens when
you do *not* divide the work. At 50M: **1056 s on one decode worker versus 258 s
on eight — 4.1×.**

*(The 100M single-worker arm was still running when this was written; I will add
the row rather than estimate it.)*

---

## 5. What actually protects the data

Two different mechanisms, and the difference matters more than the marketing
usually admits:

**FF1 format-preserving encryption** (NIST SP 800-38G) replaces a 16-digit card
number with a different 16-digit number. Nothing else needs to exist for it to
work, and it is **reversible with the key**. It is pseudonymisation. It does not
descope you for PCI, because the data is still card data to anyone with the key.

**Vault tokenization** replaces the value with a surrogate that means nothing on
its own; the mapping lives in a vault. Stronger — and it brings an operational
obligation people underestimate: **the vault must be backed up and recoverable,
without exception**, because a lost mapping is a permanently lost value. Orphaned
or missing tokens are not a degraded state, they are data loss.

The property that ties this to the push architecture: **extraction, encryption
and tokenization are a single stream.** There is no intermediate file of
cleartext PANs between the reader and the protector. Not "a temp file we delete"
— no file. Nothing to find, nothing to forget, nothing to protect.

For this run: `values_tokenized: 200000000, values_empty: 0`, recorded in the
manifest alongside the SHA-256 of the copybook, the SHA-256 of the 45 GiB input,
the SHA-256 of every output shard, and a hash chain linking the manifest to the
run before it.

---

## 6. OpenLineage, and the cadence question

Every run emits OpenLineage. The cadence is worth stating precisely, because it
is where lineage systems usually get expensive:

**Two events per run.** A `START` when the run begins, and exactly one terminal
event — `COMPLETE` or `FAIL` — when it ends. Not per batch. Not per shard. Not
per row.

```
START     ──▶ collector
COMPLETE  ──▶ collector      (or FAIL, carrying the reason)
```

So the 100M-row run emits the same two events as a 2,000-row run. **Lineage
volume is a function of how many runs you have, not how much data moved through
them.** That is the difference between lineage you can afford to leave on and
lineage you sample.

They go in order, over HTTP, and a `COMPLETE` arriving before its `START` would
leave a run that never began — so they are sent sequentially rather than
concurrently. Only the terminal event can carry a failure reason; a `START` that
claimed one would be describing something that has not happened yet.

And a run that was *supposed* to transmit lineage and could not now says so.
That was a real bug: a run with an unreachable collector reported success.

### What the events carry

![Marquez, with the run that just landed](images/20-marquez-home.png)

The graph, entered from the dataset:

![The lineage graph](images/21-marquez-lineage.png)

`sample.dat` → `card-txn-100m` → `bench.card_txn_100m`, with all 100 columns on
each side. **200 column-lineage nodes** for this pipeline.

For most ingestion tools column lineage is an analyst convenience. Here it is
**the evidence**. The claim is that specific columns were protected before any
byte left the premises, and a per-run artifact naming exactly which output
column came from which input column — and what was done to it — is that claim in
a form a machine can check and an assessor can read.

The run facet:

```json
{
  "maskedColumns": ["card_number", "phone", "ssn"],
  "contractFingerprint": "sha256:1b73decc02e0e61623f2ebd1a683cf4c5884f7f7e4693983e4dc8e64e3d785a5",
  "columnLineageDigest": "4ff9154f9551569c9d9f453fc3c3d3cfc87150510a23d29b858813d2413ef029",
  "derivedFrom": "contract"
}
```

And on the `card_number` column edge itself, from the column-lineage API
(`/api/v1/column-lineage`, which returned **200 field nodes** for this
pipeline — 100 in, 100 out):

> `transformationDescription`: "format-preserving encryption (FF1, NIST SP
> 800-38G): format and length retained, reversible only with the key, which is
> not downstream. **Pseudonymised, not anonymised.**"

That sentence is in the lineage graph, attached to the column, on every run. It
is a much harder thing to be vague about later than a slide that says
"card_number is protected".

### An interop wrinkle, since this is a dev article

The job namespace is a URN — `urn:xogta:job:acme:cards`. Marquez's `nodeId`
grammar is colon-delimited (`job:<namespace>:<name>`), so a namespace containing
colons cannot be parsed back out. Querying the graph from the **job** side
returns zero nodes; from the **dataset** side it returns the full graph. Both
screenshots above are entered from the dataset for that reason.

The events are well-formed and Marquez stores them correctly — it is the graph
query that cannot round-trip the identifier. If you are choosing lineage
namespaces, this is an argument for a scheme without colons in it.

---

## 7. Four refusals, in the order I hit them

Writing this article meant running the thing cold, and I hit four refusals on
the way. I am including them because a tool's error messages are a better guide
to how it will treat you at 3am than its feature list, and because every one of
them named its own remedy:

```
run failed: destination catalog http://localhost:8181 is not answering,
  so this run would extract into a table it cannot reach

run failed: destination table bench.card_txn_100m does not exist and
  destination.create_if_absent is not set: add it to the contract, or
  create the table first

-evidence-out requires -raaga-context

Raaga context requires correlation_id
```

The first is the one I care about. It checks that the destination is reachable
*before* reading the source, because the failure mode it prevents is spending
nine minutes decoding 45 GiB into a table that was never going to accept it.
Fail early, at the cheap end.

---

## 8. The manifest, and why it is hash-chained

Every extract writes a manifest. For this run:

```json
{
  "table": "bench.card_txn_100m",
  "source": {
    "loadcard_path": "cust100.cpy",
    "loadcard_sha256": "sha256:26e6889cd02c5356...",
    "data_path": "big100.dat",
    "data_sha256": "sha256:c9c2f6a9eee3b127..."
  },
  "output": {
    "bytes": 59261641334,
    "rows": 100000000,
    "sha256": "sha256:bba93b53c3ea8212...",
    "parts": [ /* 8 shards, each with its own rows + sha256 */ ]
  },
  "tokenization": {
    "mode": "fpe",
    "columns": ["phone", "ssn"],
    "values_tokenized": 200000000,
    "values_empty": 0
  },
  "chain": { "self_sha256": "sha256:81c587261e66496c..." }
}
```

The copybook is hashed, the 45 GiB input is hashed, every output shard is
hashed, and the manifest hashes itself into a chain with the run before it.
`values_tokenized: 200000000` is not a log line that can drift from what
happened — it is counted at the point the values are enciphered.

If somebody asks in eighteen months whether a particular file was processed with
a particular copybook and whether those two columns were really protected, that
question has an answer that does not depend on anybody's memory.

---

## 9. What I am not going to claim

The measurements above are on a 12-core laptop. Some of what they show is a
property of the machine and some is a property of the system, and mixing those
up is how benchmarks become marketing.

**Re-measure these on your hardware. They are numbers.**

| setting | scales with |
|---|---|
| `decode_workers: 8` | core count — 8 saturated 12 cores; more cores should take more workers |
| `batch_rows: 32768` | memory per worker — a batch is held once per worker |
| `shard_bytes: 128 MiB` | memory, and how many objects your store wants |
| `vault_concurrency: 4` | **the vault's** capacity, not this host's |

**These hold anywhere. They are shapes.**

- The decode is the run, and fixed-length records divide arithmetically. That is
  the file format, not the CPU.
- Larger batches stop helping well before 100k, because what they buy is fewer
  round trips and that curve has a knee.
- Memory residency is linear in rows and predictable from a smaller run.
- Concurrent vault assigns contend on one synchronously replicated primary. More
  client cores make that worse, not better.

**And the things that are simply not there:**

- **Continuous streaming does not exist.** There is a bounded Kafka window — a
  run reads a defined slice of a topic — which is not the same as a always-on
  stream. If you need CDC, this is not that.
- **Upsert is copy-on-write on a single machine**, and the current
  implementation holds a whole file rather than streaming row groups. Append is
  a metadata commit and is not close; upsert is where a cluster still wins on a
  large table.
- **The single-worker 100M arm was still running when this was published.** The
  4.1× figure is from the 50M run.

---

## Aside: the tool explains itself

Two pages that are not the pipeline but are part of shipping one — a Help page
with the walkthrough and the questions people actually arrive with, and an About
page that states plainly what the tool does with what you give it.

![Help](images/09-help.png)

![About](images/10-about.png)

The handling claims on that About page are the ones this article has been
demonstrating: no credential stored, no cleartext card number landed,
classification local, invalid contracts written nowhere. They are asserted by
the test suite, not just by the page.

---

## 10. Reproducing it

Everything above is in the repository:

- the generator, which writes the EBCDIC file *and* the copybook from one table,
  because a copybook that disagrees with its data by one byte decodes every
  record after the first field into plausible-looking rubbish and reports nothing
- the harness script for both arms
- the full 50M measurement writeup, with the parameter sweeps this article only
  summarises
- the contract, the manifests, and the governance bundle

```bash
# 100M records of wide EBCDIC, and the copybook that describes them
./gen -rows 100000000 -cards 2000000 -data big100.dat -copybook cust100.cpy

# decode, encipher, write Parquet
snook-extract unload -copybook cust100.cpy -data big100.dat \
  -out out/part.parquet -decode-workers 8 -tokenize "$FPE"

# run the contract end to end, emitting lineage
OPENLINEAGE_URL=http://localhost:5051 \
  snook-run run card-txn-100m.yaml -raaga-context ctx.json
```

---

## The summary I would give an architect

100 million mainframe records. 45.54 GiB of EBCDIC with packed decimal. 200
million values format-preserving-encrypted. Landed as 55 GiB of Parquet,
committed to an Iceberg catalog with column-level lineage and a hash-chained
manifest.

**8 minutes 45 seconds. 3.44 GB of RAM. Twelve cores. Zero inbound firewall
rules.**

The compute argument and the security argument turn out to be the same argument.
The reason the industry pulls from the cloud is that the cloud has the compute.
If the work fits on a machine you already have inside the perimeter, the reason
evaporates — and with it the integration runtime, the inbound route, and the
conversation with the network team about what your vendor's IP ranges are
allowed to reach.

---

*Numbers measured on Apple M4 Pro, 12 cores, 24 GiB, macOS 26.5, August 2026.
Your hardware will differ; the shapes should not.*
