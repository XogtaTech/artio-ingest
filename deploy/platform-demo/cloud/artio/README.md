# Artio DR: the replicas, and how they keep up

Silver and gold are built once a day, in whichever cloud owns the workload.
The other two clouds hold replicas. This directory is how the replicas keep
up: one daemon, on the primary, replicating outward to every other cloud.

Raw never crosses — the ingestion lands it in all three clouds directly, so
only the derived namespaces are replicated.

## Four files

| | |
|---|---|
| `estate.yaml` | every cloud's catalog and store, in one file, deployed unchanged everywhere |
| `daemon.yaml` | the Deployment: one replica, a state volume, `ARTIO_SELF` |
| `job.yaml` | the same thing with `--once`, for a catch-up |
| `daemon.sh` | build, push, start, stop |

## The one thing that differs

Nothing in the image or the config is per-cloud. `estate.yaml` lists `aws`,
`gcp` and `azure`; the pod's `ARTIO_SELF` says which one it is running in;
the replicator finds itself under `clouds`, makes every other entry a target,
and runs one replicator per target in the one process, each with its own
state file. Adding a fourth cloud is an entry in the file.

Credentials are explicit for every cloud rather than implied by a pod
identity, because the same block is read from both ends: as the source when
it is this cloud, as a target when it is not, and a target is always reached
from outside.

## Running it

    . vault/env.sh cloud/azure && PUSH=1 cloud/artio/daemon.sh azure
    cloud/artio/daemon.sh stop azure       # when the workload leaves

`PUSH=1` builds the binary and the image and pushes it to that cloud's
registry first; without it the image already there is used. `ONCE=1` runs a
single pass as a Job instead of leaving the daemon up.

A workload swap is two commands — stop on the old primary, start on the new —
and the direction of replication follows the workload, which is what a swap
means.

## Why a daemon, and why only on the primary

A replicator that runs only when a scheduler dispatches it inherits the
scheduler's outages and sees only the writers the scheduler knows about. This
one polls its own catalog every thirty seconds and converges on its own, for
any writer, whether or not anything else in the estate is up.

It runs on the primary because the cloud that owns the workload is the cloud
that knows what it wrote. The standbys hold replicas and run nothing, which
is what a standby should cost.

## Two properties worth knowing

**Replication cannot loop.** What crosses is decided by reading the target's
own metadata and applying only the snapshots whose ids it does not already
have, and snapshot ids are preserved on every hop — including into Unity
Catalog, where the catalog places the table but the commit still carries the
source's id. A replica is therefore recognised as already present no matter
which way it arrives, so pointing daemons in both directions is safe. The
estate does not do that only because one active writer is simpler to reason
about.

**One merge-on-read snapshot can strand a table.** A catalog that will not
accept delete files below format version 3 — Unity Catalog is one — refuses
the whole table and not merely the offending snapshot, because a replica
replays the lineage from its beginning. That is why the ETL writes
copy-on-write by default.

## Scale, and what sets the latency

The sync looked near real-time on the three-day run: day 3's dimension was
built on AKS at 22:59:13 and was in Glue by 22:59:16 and in BigLake by
22:59:24. That is a property of this volume, not of the design, and it is
worth being precise about what it depends on.

A table's latency is three terms:

    detect (≤ pollIntervalMs, mean half of it)
  + copy   (bytes ÷ egress throughput)
  + commit (a few catalog round trips)

At demo volume the first and third dominate and the whole thing looks
instant. At any real volume the middle term is the only one that matters,
and it is bounded by **egress bandwidth out of the source cloud** — the one
resource the replicator cannot optimise, only spend.

### Measured, on the three-day run

Eight file copies, `copyWorkers: 8`, no tuning:

| Pair | Bytes | Wall | Throughput |
|---|---|---|---|
| azure → aws | 1.16 GB | 13 s | ~89 MB/s |
| azure → gcp | 1.16 GB | 21 s | ~55 MB/s |
| gcp → aws | 2.32 GB | 1 m 53 s | ~21 MB/s |
| gcp → azure | 2.32 GB | 1 m 43 s | ~23 MB/s |
| azure → aws (gold) | 88.2 MB | 3 s | ~29 MB/s |

The gold figures are lower because a three-second transfer is mostly catalog
round trips. The four-fold spread between the Azure and GCP sources is real
but not cleanly attributable: the GKE pod was Autopilot-resized and the two
runs were an hour apart, so read it as "tens of MB/s per pair", not as a
ranking of the clouds.

Parallelism is per data file, so `copyWorkers` above the number of files in
the snapshot buys nothing. The dimension moves in four files; eight workers
were never all busy.

### The number that actually governs this

Copy-on-write rewrites every data file that holds a matched row, so the bytes
that cross are set by the size of the files touched, not by the size of the
change. `silver.customer_dim` is unpartitioned and unsorted — 10.19 million
records in four files — and an SCD2 day touches customers at random, so every
day rewrites the whole table:

| Day | Customers changed | Row versions written | Records rewritten | Bytes shipped, per target |
|---|---|---|---|---|
| 1 | — (first load) | 10,000,000 | 10,000,000 | 1.157 GB |
| 2 | 93,260 | 186,520 | 10,093,260 | 1.159 GB |
| 3 | 93,288 | 186,576 | 10,186,548 | 1.162 GB |

A day that changes 0.93% of the customers ships 100% of the table, to each
target. That is roughly **55× write amplification** against the row versions
the ETL actually produced, and it is the single biggest term in any capacity
estimate. Two targets double it again.

Extrapolating at the measured rates, and holding the shape constant:

| Dimension | Per target per day | Two targets | Copy time at 20–90 MB/s |
|---|---|---|---|
| 10 M rows (this run) | 1.16 GB | 2.3 GB | 26 s – 2 m |
| 100 M rows | 11.6 GB | 23 GB | 4 m – 19 m |
| 1 B rows | 116 GB | 232 GB | 43 m – 3 h 13 m |

Near real-time survives the first row and most of the second. It does not
survive the third: at a billion rows the copy no longer finishes inside the
window it started in, and the replica is permanently a day behind rather than
seconds behind. Cross-cloud egress is also charged per gigabyte, so the third
row is a running cost as well as a latency problem.

### The three levers, in the order they are worth pulling

1. **Partition or sort the table so a day's updates are local.** This is the
   real fix and it costs nothing at read time. If the dimension were laid out
   so that a day's changed customers fell in a few files rather than all
   four, copy-on-write would rewrite those files only and the bytes crossing
   would fall by whatever the locality is worth. The demo's dimension is
   deliberately naive; a production one would not be.
2. **Merge-on-read**, which ships the delta instead of the table — here about
   20 MB instead of 1.16 GB. It is refused for this estate because Unity
   Catalog will not accept delete files below format version 3 and refuses
   the whole table rather than the snapshot, so one such write strands the
   table in one cloud. That trade is the reason copy-on-write is the engine
   default, and it is a trade, not a free choice.
3. **Fewer targets, or a chain instead of a star.** Every target pays the
   full egress again. Replicating A→B and B→C halves the source's egress at
   the cost of doubling C's latency.

None of these changes the daemon. They change how much it has to carry.
