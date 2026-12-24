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
- **1,000,000 distinct card numbers** across the 100M rows — an issuer-shaped
  cardinality, so each card recurs about a hundred times. That matters for
  tokenization: a vault that has seen a card returns the surrogate it already
  minted, so the number of *distinct* values is what sizes the vault, not the
  row count

COMP-3 matters here. Packed decimal is not a string you can read; it is two
digits per byte with a sign nibble, and it is the format that makes people give
up on mainframe files and ask the mainframe team for a CSV — which is its own
security conversation, because now there is a cleartext CSV.

---

## 3. The 842 records that vanished

Before the walkthrough, the thing that makes this data different from a CSV.

Here is a 1000-record file, correctly declared and then incorrectly declared,
one flag apart:

| declared | rows out | exit code | what happened |
|---|---|---|---|
| `bdw` | 1000 | 0 | correct |
| `rdw` | **158** | **0** | one row per block — 842 records dropped |
| `fixed` | — | 2 | refused |

Exit zero. No warning. 842 records gone, and a downstream table that looks
perfectly healthy.

It gets worse than missing rows. A 1008-record V-format file read as fixed
happens to divide evenly, so nothing catches it at all: exit 0, 1092 rows, every
field shifted by the 4-byte record descriptor that was never skipped.
**252 of those rows carried six or more consecutive PAN digits in `merchant` and
`txn_date`** — columns the tokenization config does not protect, because the
card number is supposed to be in `card_number`. That run reports success and
writes cleartext card data to the destination.

The cause is a distinction most tools collapse. **Encoding** is how bytes become
characters: EBCDIC with a code page, or ASCII. **Record format** is how the file
says where one record ends: fixed-length, RDW for variable-length records, BDW
for blocked ones. They are independent — an EBCDIC file can be fixed *or*
variable — and treating "EBCDIC" as a synonym for "fixed" gets half of them
wrong.

So the file is asked rather than trusted. Before a read, the first 64 KB is
sniffed for frame boundaries, and a declaration that disagrees with the bytes is
reported instead of obeyed. It is a cheap check that exists because the failure
it prevents is silent, and because the silent version of it writes card numbers
into a column nobody is watching.

---

## 4. Authoring it

A pipeline here is **one YAML contract**: what it reads, the schema, which columns hold personal data and what
is done about them, where it lands, and what has to be true for the run to be
allowed.

### The source

![Choosing a copybook source](images/02-source-empty.png)

Point it at the copybook and the file. Everything else about how to read the
bytes — the code page, the record format — comes with the source type, and
nothing is explained before there is something to explain.

![The source, filled in](images/03-source-filled.png)

**6.0 seconds** to read 100 fields from the copybook. Not typed in, not
inferred from a sample — read from the COBOL that defines the record.

### Classification: proposals, not decisions

**45.0 seconds** to classify 100 columns against 200 sampled rows using 13
recognisers.

![The classifier's proposals](images/05-classify-result.png)

![All 100 columns proposed](images/05b-classify-full.png)

It flagged **3 of 100** columns and left 97 alone. That does not mean the other
97 are clean. Measured on schemas it was not tuned on, the classifier finds
about 78% of the personal columns
([CLASSIFIER-RECALL-2026-12.md](../../deploy/scale/artifacts/CLASSIFIER-RECALL-2026-12.md)),
so its proposals tell a reviewer where to start, and a person still confirms
every column before the contract is accepted. It shortens the review; it does
not replace it. Here is the case that shows why a person stays in the loop:

![The classifier disagreeing with itself](images/06-col-ssn.png)

> **disagree** — Values look like `ABA_ROUTING_NUMBER`, the name suggests
> `US_SSN`. A person has to decide.

A nine-digit number is a nine-digit number. The values recogniser sees a bank
routing number; the column is called `ssn`. Both are reasonable and they cannot
both be right, and the useful behaviour is to say so rather than to pick one and
present it with a confidence score.

And `card_number`:

![card_number classified PCI and vault-tokenized](images/06-col-card_number.png)

`CREDIT_CARD`, confidence 1.00, matched in 10% of sampled values, name agrees.
Class PCI, protection **`vault-token`**.

That is the only answer for a PCI column here, and it is worth being blunt about
why. The dropdown also offers `fpe`, and FF1 is a perfectly good algorithm — but
it is *reversible with the key*. A card number under FF1 is still cardholder
data to anyone who holds the key, so it is pseudonymisation, not descoping.
**PCI does not get downgraded to FF1 in this article and should not in yours.**

An installation without a licensed vault does not get to pretend otherwise. It
sees the option greyed with its own reason — `vault-token — needs a licensed
vault` — and if somebody chooses FPE anyway the contract records it as a
downgrade, with the reason, the descoping position, and the name of the person
who accepted it:

```yaml
downgraded_from: vault-token
downgrade_reason: no_licensed_vault
descoping: none
acknowledged_by: <a person, by name>
```

That block exists so the compromise is legible, not so it is convenient. The
run in this article does not use it.

And `phone`, an ordinary PII column where both halves agree and nothing needs
deciding:

![phone classified PII](images/06-col-phone.png)

`PHONE_NUMBER` at 0.75 confidence in **91%** of sampled values — the high hit
rate that a real phone column produces, against the 10% that a card column
produces because most sampled rows have to match the Luhn check to count.

So the contract for this pipeline protects three columns two different ways —
and the card number is the one that leaves no reversible copy behind:

```yaml
tokenization:
  vault: vault-prod
  fail_policy: closed
  columns:
  - name: card_number
    class: pci
    mode: vault-token      # a surrogate; the mapping lives in the vault
  - name: ssn
    class: pii
    mode: fpe              # reversible with the key, which is fine for PII
  - name: phone
    class: pii
    mode: fpe
  dlp:
    luhn_scan: fail
```

`fail_policy: closed` is doing real work there. If the vault cannot be reached,
the run fails rather than writing the column in the clear.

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

## 5. The numbers

The run: decode 100M EBCDIC records, apply FF1 format-preserving encryption to
`ssn` and `phone`, write Parquet.

```
artio-extract unload \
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

| rows | workers | distinct cards | wall | rows/s | peak RSS |
|---|---|---|---|---|---|
| 50,000,000 | 8 | 1,000,000 | 258 s | 194,079 | 2.11 GB |
| **100,000,000** | **8** | **1,000,000** | **532.4 s** | **187,844** | **3.49 GB** |
| 100,000,000 | 8 | 2,000,000 | 525.4 s | 190,341 | 3.44 GB |

The last two rows are the same configuration run twice over files that differ
only in card cardinality — **1.3% apart on wall clock, and their outputs differ
by 55 KB in 55 GiB.** Cardinality does not touch the decode path, which is what
you would expect and is worth having measured rather than assumed. Two
independent readings that close together also say the 525–532 s figure is real
rather than a lucky run.

**2.06× the wall clock for 2× the rows.** Throughput within 3%. Linear, and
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
you do *not* divide the work:

| decode workers | wall | cpu | parallelism | rows/s | peak rss |
|---|---|---|---|---|---|
| 1 | 4,609.6 s (76 min) | 4,329 s | 0.94× | 21,694 | 2.55 GB |
| 8 | **525.4 s** | 4,828 s | **9.19×** | **190,341** | 3.44 GB |

**8.77×.** Both arms wrote exactly 100,000,000 rows and their outputs agree to
within 1.6 MB on 55 GiB.

Two honest caveats on that ratio. First, the single-worker arm ran while other
work was on the machine — the lineage runs and screenshot captures for this
article — so it is a *worse* case than a quiet machine would give; the
eight-worker arm was measured with nothing else running. Second, the same
comparison at 50M gave 4.1×, not 8.8×, and the reason is visible in the
parallelism column: the 50M single-worker arm managed 1.96×, meaning its write
and tokenize stages overlapped the decode, while the 100M one sat at 0.94× — one
core's worth, no overlap. CPU time scaled almost perfectly (2,069 s at 50M →
4,329 s at 100M, +4.6% over linear); wall clock did not.

I have not established why the overlap disappeared at 100M, and I would rather
say that than invent a mechanism. **Take the 4.1× as the defensible figure and
8.77× as this run's measurement.**

---

## 6. The destination is whichever cloud you have

Nothing above is specific to a local Iceberg catalog. The run writes Parquet and
commits it to a catalog by reference, and the catalog is configuration.

For Iceberg the providers are REST, Polaris, Unity Catalog, Glue, SQL and Hive —
Polaris and Unity's Iceberg interfaces are normalised onto the Iceberg REST
protocol, with their provider identity kept in the manifest so the audit trail
still knows which one it was. Delta is supported for append against a direct
`file` or `s3` path, or Unity with a resolved table URI.

The same pipelines have been run against four clouds:

| Destination | How it lands | Tables still in the local lineage |
|---|---|---|
| **AWS Glue** | direct write | `artio.glue_protected` |
| **BigQuery** (via BigLake) | direct write | `guide.customers_ebcdic`, `artio.gcp_protected` |
| **Snowflake** | direct write | — |
| **Databricks** (Unity Catalog) | **via a hop** | `default.dbx_protected`, `ingest.dbx_protected` |

(The last column is corroboration, not a log — not every cloud run emitted to
the collector this machine happens to keep.)

Three of the four are **direct writes**: the on-prem process writes the data
files to the cloud's object storage and commits them to that cloud's catalog
itself. There is no cluster in the middle and nothing running in the tenancy.

Databricks is the exception, and the reason is specific rather than
architectural. The Unity Delta path needs the table's location and a temporary
storage credential resolved before the commit, so a trusted catalog adapter does
that first and hands the location over as `delta.table-uri`; the Unity endpoint
stays the catalog URI for identity and audit. That is the hop. Unity's *Iceberg*
interface does not need it — it normalises onto REST like the others.

Note what stays constant across all four. The direction of travel is still
outbound-only, the protection still happens before the bytes leave, and the
contract does not change — only the `destination.catalog` block does:

```yaml
destination:
  format: iceberg
  catalog:
    provider: rest
    uri: https://glue.us-east-2.amazonaws.com/iceberg   # or BigLake, or...
  table: artio.glue_protected
```

That is the part worth taking away: **the same on-prem process, protecting the
same columns, can land in whichever cloud the business has bought this year.**
The tokenization is not a property of the destination, so changing clouds does
not reopen the security review.

One of those BigLake tables is called `customers_ebcdic`, which is the same
shape of mainframe data this article benchmarks — decoded on-prem, protected
on-prem, and committed into BigQuery without BigQuery ever reaching in.

---

## 7. The classification lands in the catalog, not just the lineage

One line of the run output deserves more than it got:

```
artio-load: classification published for 3 column(s)
```

Lineage records what happened. It is evidence, and an assessor can read it. But
no access policy binds to a lineage event — and the whole point of knowing which
column is PCI is that something downstream should *act* on it.

So after the rows commit, the contract's classification is written into the
destination's own metadata, in whatever form that destination's governance
actually binds to:

**Table properties**, on every Iceberg catalog. One entry per column under
`artio.classification.`, plus the column list, the contract name, and the list
of columns deliberately left unprotected. Idempotent, so an unchanged
classification commits nothing and the table history keeps meaning something.
A column the contract stops classifying is tombstoned as `declassified` rather
than deleted — better history, and iceberg-go cannot remove a property through
a transaction anyway.

**Unity Catalog column tags**, when configured — because properties are portable
but they are not what Databricks governance binds to. A Unity column mask or row
filter attaches to a column *tag*; a policy written against a property matches
nothing. Three keys per column, not one packed string:

```
artio_class      = pci
artio_protection = vault_token
artio_contract   = card-txn-100m
```

Three rather than one because a policy binds to a key and a value, so
`artio_class = 'pci'` is a rule somebody can write, while `pci:vault-token` is a
rule they have to parse. Protection is tagged even when it is `none` — a mask
policy over PII wants to skip already-tokenized columns, and a reviewer hunting
exposure wants exactly the opposite.

Two details there are the kind you only find by shipping it. Unity forbids
`. , - = / :` in tag values, so `vault-token` is normalised to `vault_token`;
without that, the obvious value is rejected outright. And a column is identified
by its four-part name, so a two-part `destination.table` is **refused rather than
having a catalog guessed for it** — guessing would tag a same-named table in a
different catalog, and the policy binding to it would protect the wrong data
while appearing to work.

**Glue column Parameters**, on the `glue` provider — genuine column-level
metadata rather than a table property that leaves the reader to work out which
column it meant. Glue takes values verbatim, so `vault-token` survives unmangled
and what is in the catalog matches what is in the contract.

The care there is in the write. Glue has no "update this column" call; the only
way in is `UpdateTable`, which **replaces the whole table definition**. Every
write is therefore a read-modify-write, and anything dropped on the way through
is deleted from the catalog. Two consequences are handled explicitly: parameters
belonging to other tools are preserved rather than overwritten, and the table's
own `Parameters` are carried across intact — losing `metadata_location` would
detach the Glue entry from the Iceberg table it describes. Partition keys get
classified too, since a partition column can perfectly well be personal data.

A tagging failure does not fail the run. The rows are committed and correct, so
pretending otherwise would be worse; it is reported, and the next run retries,
because the tags are derived from the contract rather than accumulated.

> The open-source Unity Catalog (unitycatalog.io) has no tag support at all —
> its API defines no tag paths and its column model has no tag field. That is a
> fact about that product rather than a gap here, and it is the sort of thing
> worth knowing before you plan around it.

---

## 8. What actually protects the data

Two different mechanisms, and the difference matters more than the marketing
usually admits:

**FF1 format-preserving encryption** (NIST SP 800-38G) replaces a 16-digit card
number with a different 16-digit number. Nothing else needs to exist for it to
work, and it is **reversible with the key**. It is pseudonymisation. It does not
descope you for PCI, because the data is still card data to anyone with the key.

**Vault tokenization** replaces the value with a random 8-byte surrogate that
means nothing on its own; the mapping lives in a vault. Irreversible without it,
so the value downstream is **not cardholder data** — which is the whole point,
and the reason this is what a PCI column gets.

It brings an operational obligation people underestimate: **the vault must be
backed up and recoverable, without exception**, because a lost mapping is a
permanently lost value. Orphaned or missing tokens are not a degraded state,
they are data loss. If you are not prepared to run the vault properly, the
honest answer is that you are not descoped — not that FF1 will do.

The property that ties this to the push architecture: **extraction, encryption
and tokenization are a single stream.** There is no intermediate file of
cleartext PANs between the reader and the protector. Not "a temp file we delete"
— no file. Nothing to find, nothing to forget, nothing to protect.

The contract run records both mechanisms separately, because they are not the
same claim:

```json
"tokenization": {
  "mode": "fpe+vault-token",
  "columns": ["phone", "ssn"],
  "vault_columns": ["card_number"],
  "values_tokenized": 600000,
  "values_sent": 200000,
  "values_looked_up": 200000,
  "values_minted": 0,
  "values_empty": 0
}
```

`values_sent` and `values_looked_up` agreeing at 200,000 says every card number
went to the vault and every one came back with a surrogate that already existed
— this run re-tokenized cards the vault had seen before. `values_minted: 0` is
how you tell a re-run from a first load.

All of it sits alongside the SHA-256 of the copybook, of the 45 GiB input, of
every output shard, and a hash chain linking the manifest to the run before it.

---

## 9. OpenLineage, and the cadence question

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

The run facet names every column that was protected, whichever way:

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

> `transformationDescription`: "tokenized by artio-custody: replaced with a
> random 8-byte token, irreversible without the vault. **Not cardholder data
> downstream.**"

And on `ssn`, which is FF1, the sentence is deliberately different:

> "format-preserving encryption (FF1, NIST SP 800-38G): format and length
> retained, reversible only with the key, which is not downstream.
> **Pseudonymised, not anonymised.**"

Two columns, two mechanisms, two claims — and the lineage will not let you
confuse them. That is much harder to be vague about later than a slide saying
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

## 10. Four refusals, in the order I hit them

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

-evidence-out requires -artio-orchestra-context

Artio Orchestra context requires correlation_id
```

The first is the one I care about. It checks that the destination is reachable
*before* reading the source, because the failure mode it prevents is spending
nine minutes decoding 45 GiB into a table that was never going to accept it.
Fail early, at the cheap end.

---

## 11. The manifest, and why it is hash-chained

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
hashed, and the manifest hashes itself. This one is a first run; a later run's
manifest records the digest of the one before it as well.
`values_tokenized: 200000000` is not a log line that can drift from what
happened — it is counted at the point the values are enciphered.

If somebody asks in eighteen months whether a particular file was processed with
a particular copybook and whether those two columns were really protected, that
question has an answer that does not depend on anybody's memory.

---

## 12. What I am not going to claim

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
- **The 8.77× one-core-versus-eight figure is this run's, not a controlled one.**
  The single-worker arm shared the machine with other work, and the equivalent
  50M comparison under quiet conditions gave 4.1×. Why the stage overlap
  vanished at 100M is unexplained.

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

## 13. Reproducing it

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
artio-extract unload -copybook cust100.cpy -data big100.dat \
  -out out/part.parquet -decode-workers 8 -tokenize "$FPE"

# run the contract end to end, emitting lineage
OPENLINEAGE_URL=http://localhost:5051 \
  artio-run run card-txn-100m.yaml -artio-orchestra-context ctx.json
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
