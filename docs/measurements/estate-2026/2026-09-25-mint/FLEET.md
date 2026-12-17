# Mint session fleet — 25 Sep

The five boxes are not uniform, and two of them do not match the order
(96 cores, 256 GB, minimum 1 TB non-OS NVMe):

| alias | host             | CPU             | cores | RAM   | storage                          |
|-------|------------------|-----------------|-------|-------|----------------------------------|
| b1    | b1  | Xeon Gold 6330  | 112   | 251 G | 2x477 G RAID1 root, no spare     |
| b2    | b2   | Xeon Gold 6330  | 112   | 251 G | 2x477 G RAID1 root, no spare     |
| b3    | b3    | Xeon Gold 6330  | 112   | 251 G | 477 G root + 2x3.5 T free        |
| b4    | b4   | EPYC 7443       |  96   | 251 G | 2x447 G RAID1 root, no spare     |
| b5    | b5    | Xeon Gold 6330  | 112   | 251 G | 477 G root + 2x3.5 T free        |

Three boxes have no non-OS disk at all: both NVMe are mirrored into root, so
/srv has to be a directory on the root filesystem there. b3 and b5 instead have
7 T of free NVMe each. Cores and RAM are at or above spec everywhere; b4 is the
only AMD part.

## Roles

    b3  custody primary    PG on a dedicated 3.5 T NVMe
    b5  custody standby    PG on a dedicated 3.5 T NVMe
    b1  source             corpus + Parquet output, on the root filesystem
    b2  keyring primary    root filesystem
    b4  keyring standby    root filesystem

**Why custody gets both good disks.** Question 2 of the session is separating
commit contention from replication cost, and under `synchronous_commit=on` the
primary's COMMIT blocks until the *standby* has flushed. The standby's disk is
therefore on the critical path of every custody commit, and custody commits
about twice per card. Putting the pair on matched dedicated NVMe keeps the
measurement from being a story about one slow disk.

**Why the source can live on the root filesystem.** Yesterday established that
tokenization costs about 4x everything else (381,679 rows/s without it against
98,135 with), and that local disk and S3 were within half a percent. The source's
disk is not the limiter. With 251 GB of RAM the 137 GiB corpus is page-cache
resident after first touch anyway.

Caveat: b1 has 433 G free, which fits the 137 GiB corpus plus Parquet output but
not a 500M-row corpus (229 GiB) with room to write. If the session grows to 500M,
the source moves to b3 or b5 and custody gives up a disk.

**Why keyring takes the mirrored boxes.** Keyring commits 66 keys at a time
against custody's ~0.5 cards, so it is far less commit-bound.

**Why b4 is a standby.** It is the only EPYC and has 16 fewer cores. WAL replay
is the least CPU-sensitive role here, so the odd part out does least harm there.

## Known compromises

- RAID1 on b1/b2/b4 mirrors every write. Commit *latency* is roughly unaffected
  (both legs are written in parallel), write *throughput* halves. It is constant
  across every arm of every comparison, so differences stay valid.
- b1 and b2 shipped with their mirrors resyncing at ~200 MB/s. Nothing is
  measured until `/proc/mdstat` is clean.
- b3 and b5 each have a second idle 3.5 T drive, available if separating WAL
  from data turns out to matter.
