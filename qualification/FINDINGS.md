# What the qualification exercise has found

The first six are all from the first step — installing into a machine that had never
had the project on it. That is the step's value: on a development machine every
one of these is invisible, because the thing that is missing is already there.

Numbered by when they were found, not by severity.

## 1. There was no installation procedure

`README.md` had a "Build order (dev machine)" section: six `cd && go build`
lines with the sibling layout assumed. That is a development instruction, and
following it on a bare machine does not produce an installation.

**Closed.** `docs/install.sh` is the procedure and `docs/INSTALL.md` explains
it. The script is what `qualification/Dockerfile` runs, so the document cannot
drift from what works.

## 2. No binary could report its version

`artio-run -version` answered `unknown command "-version"`. An installed binary
that cannot say which build it is cannot be checked against a release note, and
a partial upgrade cannot be told from a complete one.

**Closed.** All four answer `-version` with the version and revision.

## 3. Every chain-of-custody record said `tool_version: "dev"`

The field existed, the `-ldflags` hook existed, and nothing set it. Every
manifest this platform had ever written recorded its producer as `dev`.

For a platform whose central claim is chain of custody this is the more serious
of the two version findings. A record that names the tool but not the build
answers the easy half of the question; the half that matters is usually "does
this run predate the fix", and `dev` cannot answer it.

**Closed.** `docs/install.sh` stamps the version at the point a build becomes
an installation, and it reaches the manifest — verified by extracting a file
with a stamped build and reading the field back.

## 4. The install needed an undocumented fourth repository

The clean build failed on `mainframego`, which nothing mentioned. `keyring` and
`artio-etl` were known; the fourth was not.

**Closed.** The list is in `docs/INSTALL.md` with the command that derives it
from the `replace` directives, so the next one added is findable rather than
discovered by a failed build.

## 5. `artio-etl` had no version flag either

Same as finding 2, in the other module. Found because the container ran all
four binaries rather than the three that had just been fixed.

**Closed.**

## 6. The `sql` catalog provider is advertised and cannot be used

`-catalog-provider` offers `rest | polaris | unity | glue | biglake | sql |
hive`. The `sql` provider is registered and reachable, and its properties are
`sql.driver` and `sql.dialect` rather than anything the flag help mentions —
but no SQL driver is linked into `artio-load`, so every attempt ends at:

    sql: unknown driver "sqlite" (forgotten import?)

There is no combination of flags that makes it work. It is offered to an
operator who will find that out at the point they try to use it.

**Closed**, by the first resolution. `modernc.org/sqlite` was already in the
module graph as an indirect dependency, so linking it cost a blank import, no
CGO and a binary that is still static. `-catalog-provider sql` with
`sql.driver=sqlite,sql.dialect=sqlite` now gives an Iceberg catalog in a local
file: a table created, written, listed and read back with no server, no
container and no object store.

The property names are in the flag help now. They are `sql.driver` and
`sql.dialect` — upstream's names, not the ones the help suggested — and the
failure without them named neither, which is most of why this took an afternoon
to find rather than a minute.

TestTheSQLCatalogCanBeOpened is what stops it regressing, and it distinguishes
the two errors that mattered: a catalog that cannot be reached, and a table
that is not there.

## 7. The schema requires a vault for protection that uses none

`tokenization.vault` is required whenever a tokenization block is present, even
when every column in it is `mask` — which is applied locally by the extractor
and contacts nothing. The contract carries `vault: qual-local`, which names
nothing that exists.

**Open, and minor.** Either the requirement should depend on the modes in use,
or the field should be documented as a label rather than a reference.

## 8. `artio-load catalog` cannot reach a catalog that needs properties

**Wrong, and corrected here rather than quietly dropped.** The subcommand does
not take `-catalog-props`, which is what I saw; it reads them from
`PUSHPARQ_CATALOG_PROPS`, which I did not try. The comment above the code says
why, and the reasoning is sound:

> Catalog credentials arrive the way they do everywhere else: by reference,
> through the environment, never on a command line where they would sit in a
> process listing and a shell history.

With the environment variable set it reaches an S3-backed REST catalog and a
file-backed SQL one without complaint.

What survives is smaller and points the other way: `append`, `upsert` and
`watermark` *do* accept `-catalog-props` on the command line, which is the
thing this comment argues against. The inconsistency is real; the subcommand
that refuses is the one that is right.

## 9. An unreachable catalog reported "no watermark" and exited 0

`artio-load watermark` returned success and printed nothing whether the catalog
was unreachable, the table was absent, or the table simply had no watermark.
The runner reads an empty answer as "this destination has not been loaded yet",
so a catalog that was switched off looked exactly like a fresh one.

Stopping the mirror in step 3 made the run refuse with *"the destinations are
not at the same watermark and replaying the last batch did not put that right"*
— a data problem, reported for a container that had been stopped a second
earlier. An operator would go looking for the wrong thing.

**Closed.** A missing table still answers "no watermark"; anything else is now
an error with the reason on stderr, and the runner distinguishes "could not be
asked" from "they disagree" and says which.

## 10. The replay guard made the retry it exists to protect fail

`artio-load` refuses to apply a batch the table already holds — that is the
guard the whole recovery design rests on. It exited 0 and wrote no ingest
manifest, and `artio-run` then failed the run with `ingest manifest missing`.

So the ordinary idempotent retry — re-running a load whose batch already
landed — did not succeed quietly. It failed. And the replay introduced for
fan-out recovery re-offers a batch to *every* destination, including the ones
that already have it, so it would have hit this on the common path.

`nothingToIngest` had said the right thing about an empty window since it was
written: *"The ingest manifest is still written, saying so, because a step that
ran and found nothing is a fact the run manifest records — a missing file would
read as a step that never ran."* The guard path did not apply that rule.

**Closed.** The already-applied path writes the manifest with a note saying
nothing was committed.

## 11. The exercise cannot install into a clean environment on this machine

Docker's internal disk is full: 98GiB, with under 1GiB free, while the host has
90GiB. Step 1's image build fails in `apt-get` with exit 100, and MinIO refused
every write with a 507 until the rig was moved to host-backed storage.

**Not a finding about the platform**, which is why the exercise records it as
NOT RUN rather than FAIL. Counting an environment that could not run a step as
a step that failed is the same error as counting one that did not run as a
pass, in the other direction.

## 12. An unknown contract field was ignored in silence

The contract is this platform's interface, and a key it did not recognise
parsed cleanly and did nothing. A misspelling, or a real key at the wrong
nesting level, validated fine and printed a fingerprint.

The exercise's own contract carried `props:` under each catalog. The field is
`props_ref`. Every S3 setting it declared — endpoint, path-style addressing —
was dropped on the floor, and the runs passed anyway because the environment
happened to carry the same endpoint. It took moving the pipeline onto a cluster
for the missing setting to matter, and it surfaced there as a failed write
several components away from the line that caused it.

**Closed.** `contract.Load` decodes with `KnownFields(true)`: an unrecognised
key is a line number.

## 13. The object store has to be named twice, and neither name is in the contract

`ARTIO_S3_PROPS` configures the extractor's mirror writes.
`PUSHPARQ_CATALOG_PROPS` configures the loader. They take the same string, and
nothing in the contract says where the object store is at all — so every
deployment sets both, keeps them agreeing, and finds out about a mismatch as a
write failure in a component that is not the one misconfigured.

This is also why finding 12 stayed hidden. With the endpoint declared in the
contract and ignored, the environment was doing the work; on the host the
endpoint was `127.0.0.1`, and the AWS SDK cannot use virtual-host addressing
with an IP, so it fell back to path-style and the missing setting cost nothing.
On a cluster the endpoint had a name, the SDK addressed the bucket as
`warehouse-mirror.qual-minio`, and it resolved nowhere.

**Open.** Recorded as a requirement in REQUIREMENTS.md rather than fixed:
either the contract should carry the store's location, or the two variables
should become one.

## 14. The exercise was provisioning its own cluster

Not a defect in the platform — a defect in this exercise, and it would have
made every Kubernetes result worthless.

Step 8 created a kind cluster, loaded the image into it and made the namespace,
then reported PASS. That qualifies a deployment shape nobody runs: the
application has never built its own cluster, and an exercise that quietly does
so is grading infrastructure it built to suit itself.

**Closed.** The cluster is assumed. `qualification/REQUIREMENTS.md` states what
must be there — on the cluster and in Vault — and step 8 reports the missing
precondition as NOT RUN. FAIL is reserved for a cluster that is present and on
which the platform still cannot do its job.

## 15. `row_count_min` fails an incremental pipeline on a quiet day

An incremental run whose window is empty — nothing changed at the source since
the last run — extracts zero rows, and `row_count_min: 1` then fails the run.

The rule's own comment explains the intent, and it is a good one:

> An extract that returned nothing is far more often a broken query, a dropped
> column or an outage than a genuinely quiet source, and the row count is
> already in hand — so this is the cheap assertion that separates the two.
> Empty is only acceptable when nobody asked.

That reasoning holds for a full load. On an incremental contract it inverts: an
empty window is the *normal* outcome of a quiet period, and the rule turns every
such day into a failed pipeline and a page.

**Open.** The honest options are that `row_count_min` should not apply when the
run is incremental and the window is empty, or that it should mean "the source
returned nothing when a window was asked for" and be separate from "the window
was empty". Either way it is a decision about what the rule means, not a bug in
its implementation.

Found because a qualification step was tightened. The old check read a missing
row count as zero and passed, so a run that failed here looked like one that had
succeeded — which is finding 16's shape as much as this one's.

## 16. Three ways the qualification exercise could report a pass it had not earned

From review, and all three in the harness rather than the platform. A
qualification that can pass without proving anything is worse than no
qualification, because it produces a document.

- **The run's exit status was ignored.** Step 2 read "500 rows extracted" out of
  a log and concluded the incremental window was right. A run that extracted
  those rows and then failed at ingestion produced the same line, and passed.
- **A missing measurement was read as zero.** Step 4 asked whether the next run
  re-read anything and treated an absent row count as "re-read nothing" — so a
  run that failed before reporting a count passed the step. That is what was
  hiding finding 15.
- **The clock had one-second resolution.** `date +%s000` is epoch seconds with a
  literal `000` on the end. Two runs inside the same second measured as zero
  apart, and the sustained step reported the sixth day costing **0%** of the
  first and passed on it — a scaling assertion with no measurement behind it.

**Closed.** Each step now requires the run to have succeeded where success is
the expected outcome, distinguishes an absent measurement from a zero one, and
times with a millisecond clock. The sustained step fails rather than computing
a ratio when the runs were too short to time.

## 17. A dump of Custody is not served before its card index is proved

Steps 10 to 14 were written with a restore of Custody from a `pg_dump`. The
tokenizer then refused to start: nothing said which key the restored index was
built with. That is as it should be. The record of it names PostgreSQL's own
number of the table, a dump makes the table anew with another, and with the
wrong key every known card would get a second token without an error.

**Not a defect, and documented** (artio-custody, `docs/implementation-guide.md`,
"After a dump and restore"): `rotate prove` compares the key with the cards and
records it. The exercise does that now, and first tries it with a wrong key,
which has to be refused. The backup of custody that `docs/ESTATE.md` describes
is a physical copy, and needs nothing of it.

## 18. The Kubernetes example could not read its own password

Step 8 had not been run since the example job was hardened. Two things were
wrong with it, and REQUIREMENTS.md tells operators to copy it:

- The source's DSN was a file of mode 0400 from a Secret. Such files belong to
  root, and the job does not run as root, so the run ended with "permission
  denied" before it began.
- It asks the source for TLS, and said that `compose.yaml` brings that up. It did
  not.

**Closed.** An init container gives the job's user a copy of the file, mode
0400 and in memory, and is the only one that has the Secret. The exercise's own
source has TLS. Nothing was loosened to get there: still no root, no added
group, and a secret file that anybody else can read is still refused.

## 19. Writing the transformation steps found six faults in Artio ETL

Steps 15 to 17 were the first time that a pipeline ran from the source database
through the lake to a history with every answer worked out a second time without
Artio. In five of the six the run **succeeded**, and its table was wrong. All are
in artio-etl up to v1.7.6, and fixed in the release after it:

- **A quality rule did not see every row.** A join or a filter after the block was
  applied in the source already, for speed. A row without a customer was not
  loaded, which is right, and was neither set aside nor counted by the rule that
  says the customer must be there. With the order to stop at a wrong row, the run
  did not stop.
- **A history did not see that a date or a timestamp had changed**, and saw a
  change in each amount that had not.
- **A history whose key is a decimal**, as a `NUMBER` is, was not written at all.
- **A row without a key was left out** of a history without a word, and two rows of
  one key both became the current one.
- **A day that came after a later one** was written into the history, which then had
  versions that end before they start.
- A parameter in a source's own SQL (`${day}`) was sent to the database as it is
  written. This one failed at once.

**Closed.** What can be right is right, and what cannot is refused before anything
is written; the PySpark engine refused a missing key, a double key and a late day
before. Steps 15 and 17 fail on v1.7.6. The engine's own tests had each part: a
rule, a join, a history of texts and numbers. None had a rule before a join, or a
history that follows a date.

## 20. A join can fail in more memory and succeed in less

Found while choosing the memory for step 15. Between the size of a join's table
and that of its rows and table together, the run neither goes to disk nor is
allowed to go on: one that needs 186 MiB runs in 192 and in 64, and is refused in
128 with `MEMORY_BUDGET_EXCEEDED`.

**Open.** It is loud, it changes no table, and a smaller `--memory` or a larger one
is the way around it. The fix moves the point at which every bounded join goes to
disk, so it needs measuring first.
