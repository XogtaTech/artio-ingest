# The estate on leased servers, September and November 2026

Three sessions on rented bare-metal servers, each recorded while it ran. The
first installed the estate with `release/estate` (this repository's multi-host
installer); the other two brought the same services up in containers with the
sessions' own scripts, to measure them. Every figure below is in the files
named next to it.

| Session | Servers | How the estate was installed | Folder |
|---|---|---|---|
| 23 September | 8 | `release/estate`, native services, TLS on every hop | [`2026-09-23-installer/`](2026-09-23-installer/) |
| 24 September | 6 | containers | [`2026-09-24-night2/`](2026-09-24-night2/) |
| 25 September | 5 | containers | [`2026-09-25-mint/`](2026-09-25-mint/) |
| 9 November | 10 | containers | [`2026-11-09-fleet/`](2026-11-09-fleet/) |

## 23 September: the installer on eight servers

Seven servers with 2× Xeon Gold 6330 (112 threads) and one with 2× AMD EPYC
7443 (96 threads), 251 GB of RAM each, Ubuntu 24.04 (`hosts/m*/facts.txt`).
`estate.sh` gave each its roles (`hosts/m*/config/estate.conf`): custody (m1),
keyring (m3), the two standby hosts (m4, m5 with Orchestra), three sources
(m2, m6, m7) and the target object store (m8).

- Custody, Keyring, the EBCDIC source and the target came up as systemd
  services from the installer, each on its own host with certificates from the
  estate's CA (`hosts/m*/evidence/host-state.txt`, `hosts/m*/config/`).
- The extract streamed through the installed Custody: 124,357 tokenize batches,
  96,578,844 rows, between 17:58 and 20:57 UTC
  (`hosts/m1/evidence/batch-stats-summary.txt`), and 39.8 GB landed in the
  target's bucket (`hosts/m8/evidence/bucket-list.txt`). Tokenize answered pure
  lookups at up to 2,439,168 rows per second; the end-to-end limit that day was
  the source side ([`RETRIEVAL-FINDINGS.md`](2026-09-23-installer/RETRIEVAL-FINDINGS.md)).

## 24 September: one pipeline from 98,000 to 427,000 rows a second

Six servers, a 100-million-row EBCDIC file with five protections, every result
line in [`SUMMARY.txt`](2026-09-24-night2/SUMMARY.txt) and each run's output,
timing and manifest in `source-results/<run>/`:

| Run | Rows per second |
|---|---|
| `warm-100m`, the first warm run | 98,135 |
| `notok-100m`, the same file without tokenization | 381,679 |
| `peak-100m`, one pipeline after tuning | 427,350 |
| `scale6-*`, six pipelines at once | 764,331 to 790,158 cards |

## 25 September: minting

Five servers, the cold path where every card and every person is new
([`SUMMARY.md`](2026-09-25-mint/SUMMARY.md),
[`MINT-FINDINGS.md`](2026-09-25-mint/MINT-FINDINGS.md),
[`FLEET.md`](2026-09-25-mint/FLEET.md)): a single pipeline's mint went from
6,134 to 36,764 rows per second, Custody's premint from 38,197 to 75,465 mints
per second, its WAL per ten million cards from about 100 GB to 6.2 GB, and six
retrieval pipelines reached 480,000 rows per second. Three Postgres settings,
one Go environment variable and one flag; no application code.

## 9 November: the fleet

Ten servers (EPYC 9254, 48 threads, or EPYC 9124, 32 threads, for the
standbys): a Custody pair, a Keyring pair and six source boxes ([`SESSION.md`](2026-11-09-fleet/SESSION.md), every run's output
in `fleet/`, the fleet table in `fleet/FLEET.txt`):

| Run | Boxes × pipelines | Rows | Rows per second |
|---|---|---|---|
| `res-6c`, every card and person already known | 6 × 1 | 60M | 3,750,000 |
| `real-3c`, the realistic corpus (three cards a customer) | 3 × 1 | 90M | 3,750,000 |
| `res4-6c` | 6 × 4 | 240M | 3,116,883 |
| `mix1b`, 1% new cards and people | 5 × 1 | 50.5M | 2,295,454 |
| Db2 through `sql -driver db2`, resolve | 1 | 10M | 1,666,666 |
| Kafka, partition-parallel reader, resolve | 1 | 10M | 526,315 |

At 3.1 million rows per second the Keyring box was 55% idle and the Custody
box 60%: the ceiling was each source box's own decode and Parquet write, not
the vaults.

## Standby replication across the sessions

Each vault's PostgreSQL has a synchronous standby on its own server, so a
committed token or key is on two machines before the caller hears back.

| Session | Custody's standby | Keyring's standby | Evidence |
|---|---|---|---|
| 23 September, installer, native services | host provisioned; replication did not attach on this first installer run | the same | `2026-09-23-installer/install-logs/m4-*`, `m5-*` |
| 25 September, containers | `streaming sync` from the first attempt, `synchronous_commit=on`, 0 bytes behind throughout | `streaming sync`; 128 MB behind on its slower disk until the WAL settings, then 0 | [`MINT-FINDINGS.md`](2026-09-25-mint/MINT-FINDINGS.md) |
| 9 November, containers | `streaming sync`, `synchronous_commit=on`, on its own server for the whole session | the same | `2026-11-09-fleet/boxes/cu/pg-custody-primary.txt`, `boxes/kr/pg-keyring-primary.txt` |

Every figure in the 25 September and 9 November sessions was measured with
both vaults committing to a synchronous standby. The installer's certificate
and replication-authentication fixes from the first run are rehearsed since on
eight containers with `release/estate/rehearse-lxd.sh` before any server is
rented.

## Publishing

IP addresses are replaced by documentation addresses, host names by the
session's labels, and passwords by `<redacted>`; archives, keys, certificates
and system logs are not included.
