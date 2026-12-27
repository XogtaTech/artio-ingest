# The session: eight boxes, eight agents, ten hours

One agent per box. Each owns its machine for the whole session: installs it,
runs its jobs, watches its own metrics, and harvests its own logs. The
orchestrator holds the clock, opens each phase, and collects what comes back.

**The boxes are returned at the end.** Anything not copied home before teardown
is gone, so harvesting runs continuously from the first phase, not at the end.

## Ownership

| agent | box | role | owns |
|---|---|---|---|
| A1 | kr | keyring | artio-keyringd, its Postgres primary |
| A2 | kr-sb | standby,orchestra | keyring's standby, Artio Orchestra on k3s, Prometheus and Grafana |
| A3 | cu | custody | gateway, tokenize, vaultsvc, hmacsvc, Vault, Postgres primary |
| A4 | cu-sb | standby | custody's standby |
| A5 | src1 | source (ebcdic) | the mainframe file and its jobs |
| A6 | src2 | source (postgres) | the source database and its jobs |
| A7 | src3 | source (kafka) | the broker, the topic and its jobs |
| A8 | tgt | target | SeaweedFS (S3), the Iceberg catalog, the loader |

An agent never touches another agent's box. Cross-box facts are read from the
box that owns them: "is the standby in sync" is asked of the primary, by A1 or
A3, not by A2 or A4.

## The protocol

State lives in one file per agent, so two agents never write the same file:

    estate-status/<agent>.tsv           phase <tab> state <tab> utc <tab> note

Deliberately **not** under `estate-state/`: that directory holds the CA private
key and every host credential, and is the one directory on this machine that is
never copied anywhere. Status files get read, tailed and pasted around all
session; they do not belong in it.

`state` is `started`, `done` or `failed`. The orchestrator opens a phase, each
agent appends its line, and the next phase opens when every agent that matters
for it is `done`. An agent that fails writes `failed` with the reason and
**stops** rather than improvising: a box that half-installed is worth more as
evidence than one that has been poked at.

Rules that keep eight parallel agents honest:

- **Report numbers, not impressions.** Every claim comes from a command whose
  output is saved under `/srv/.../results/` on the box.
- **Never delete evidence.** No `rm` of a log, a result or a database except
  through a phase that says to.
- **A refusal is a result.** A vault that stops minting because its standby is
  gone has behaved correctly; record it and say so.
- **If it did not run, say it did not run.** A skipped step reported as passing
  costs more than the step.

## Phases

Times are the clock from the start of the session. The orchestrator opens each.

### P0 — 0:00–0:20 · provision and verify access (all agents)

Confirm the box: distribution, kernel, CPU count, memory, disks, private
address. Confirm nothing is already installed. Write the facts to status.

    ssh <box> 'lsb_release -d; uname -r; nproc; free -g | head -2; lsblk -d; ip -brief addr'

### P1 — 0:20–1:00 · install (all agents, in parallel)

The orchestrator runs `estate.sh init` and `estate.sh push` once. Then each
agent installs **its own** box:

    ssh <box> 'sh /opt/xogta/release/install.sh --role <role> \
      --archive /opt/xogta/release/xogta-<role>-<version>-linux-amd64.tar.gz \
      --checksums /opt/xogta/release/SHA256SUMS'

A1 and A2 finish together, and so do A3 and A4: a primary waits for its standby
to attach, and the standby waits for its primary to listen. Neither is stuck —
both are waiting on the other by design, and the primary's install ends with
the pair synchronous or it fails.

A5–A7 install after the vaults are up; their install checks both vaults over
TLS and refuses to call itself done otherwise.

### P2 — 1:00–1:30 · prove the estate (A1, A3, A5, A8)

- **A1, A3:** the standby is `streaming sync`, replay lag under a second.
- **A5:** smoke run — 1M rows, five protections, all three verified.
- **A8:** the bucket accepts a write and the catalog answers.
- **A3:** the refusals: a client certificate from another CA is rejected, a
  wrong credential gets 401, plain HTTP to a TLS port returns no data.

Nothing proceeds until this phase is green. An estate that cannot do 1M rows
correctly will not tell the truth about 500M.

### The distinction that decides what these numbers mean

**Cold mint is a migration cost. Resolve is the operating cost.**

The first run against an empty vault mints a key for every distinct card and
every distinct customer. That happens once, when the estate is first loaded.
After that a nightly file is nearly all keys the vaults already hold: a bank
does not acquire thirty million new customers a night, and if it did, the
planet would run out of people before the vault ran out of capacity.

So every phase below runs the same volume **twice**:

    cold    an empty vault: every key is minted     — the migration number
    warm    the same file again: every key resolves — the operating number

and P5 adds the shape production actually has: the same volume with about 1%
new keys, the rest resolving.

Report all three. A headline that quotes the cold number as though it were the
steady state overstates the cost of running this by an order of magnitude —
and a headline that quotes only the warm number hides what the first load will
take.

One thing to watch in the warm runs: Artio Custody resolves from its shards without
touching Postgres, but Artio Keyring records a sighting per subject per dataset. On a
dataset it has seen before those are conflicts that write nothing; on a new
dataset they are inserts. Whether Artio Keyring's steady state is read-mostly or
write-heavy is a question this session can answer and nothing else has.

### P3 — 1:30–3:00 · the baseline, one source at a time (A5, then A6, then A7)

100M rows each, run alone so the number belongs to that source:

    ssh src1 'sh /opt/xogta/source/current/role/run.sh seed 100000000 40000000 30000000'
    ssh src1 'sh /opt/xogta/source/current/role/run.sh premint 100000000 40000000 30000000'
    ssh src1 'sh /opt/xogta/source/current/role/run.sh job baseline-100m 100000000'
    ssh src1 'sh /opt/xogta/source/current/role/run.sh verify baseline-100m'

Then immediately again, against the now-populated vaults — same file, same
flags, a different label. That second run is the number that matters:

    ssh src1 'sh /opt/xogta/source/current/role/run.sh job warm-100m 100000000'
    ssh src1 'sh /opt/xogta/source/current/role/run.sh verify warm-100m'

A6 and A7 run the same three with their own kinds (no premint: only the file
source has one, and the difference between two-pass and single-pass is itself a
result). A1 and A3 record vault rates per minute while each runs.

### P4 — 3:00–4:30 · all three at once (A5, A6, A7 together)

The nightly shape: three source systems, one estate. Same volumes as P3, started
within a minute of each other. A1 and A3 watch for the thing we expect — per
source throughput falls, total throughput rises — and for the thing we do not.

### P5 — 4:30–7:00 · the headline (A5 leads, A6 and A7 at half volume)

500M rows from the file source, 200M cards and 150M customers, while the other
two keep a steady load on the vaults. This is the number the session exists to
produce.

If P4 showed the vaults saturating, drop to 300M and say why in the status file.
A finished 300M run beats an abandoned 500M one.

### P6 — 7:00–7:45 · the limits (all agents)

Push until something refuses, then record exactly what refused and how:

- **A5–A7:** raise concurrency until the vaults stop keeping up; find the knee.
- **A3:** watch commit latency against concurrency; at what point does the
  standby fall behind?
- **A4:** stop the standby mid-run. The vault must **refuse to mint** — that is
  the guarantee. Start it again; record how long the backlog takes to clear.
- **A1:** the same for keyring.

A failure here is the deliverable, not a problem. Record the error text
verbatim.

### P7 — 7:45–8:45 · downstream (A8, with A2)

- **A8:** load the delivered Parquet into Iceberg tables, then run the ETL jobs
  over them. Record rows in, rows out, and time.
- **A2:** drive one of the above through Artio Orchestra rather than by hand, so the
  orchestrated path is exercised, not just the direct one.

### P8 — 8:45–9:45 · harvest (all agents, in parallel)

Each agent harvests its own box — the whole point of eight agents at the end of
a session with a clock on it:

    ONLY="<box>" sh estate.sh harvest     # one box, by the agent that owns it
    sh estate.sh harvest                  # every box, from the orchestrator

Harvesting is incremental: each box keeps a journald cursor, so a harvest taken
now does not have to be taken again, and taking one every phase costs minutes
rather than the whole session's logs.

Then each agent **verifies its own harvest locally**: the journal covers the
whole session, the Postgres logs are there, the results directory holds a
manifest and a summary for every labelled run, and the metrics snapshot opens.
An agent that cannot verify its harvest says so while there is still time to
take it again.

### P9 — 9:45–10:00 · teardown

The orchestrator confirms every agent's harvest is verified, writes the summary,
and only then releases the boxes.

## What every agent records, every phase

    what ran (the exact command), when it started and ended, its exit code,
    the numbers it printed, and anything that refused

The run script already does this for jobs: `/srv/xogta/results/<label>/` holds
the manifest, `stages.tsv`, the `/usr/bin/time -v` output and a `summary.tsv`.
For anything run by hand, the agent writes the same shape beside it.

## The numbers we came for

| question | who answers it | from what |
|---|---|---|
| **resolves per second at steady state** (the operating number) | A5–A7, A1, A3 | warm runs |
| mints per second, and how it decays with vault size (the migration number) | A1, A3 | cold runs, service logs, Prometheus |
| what a nightly load with ~1% new keys costs | A5 | P5 |
| whether Artio Keyring's steady state writes (sightings) or only reads | A1 | Postgres stats across a warm run |
| what a synchronous standby on another host costs | A3, A4 | commit latency against replay lag |
| rows per second per source kind | A5, A6, A7 | `summary.tsv` per run |
| what three sources at once do to one vault | A1, A3 | per-source rates in P3 against P4 |
| where the knee is | all | P6 |
| whether the vault refuses correctly when its standby dies | A1, A3, A4 | P6, verbatim errors |
| end to end, source to catalogue | A8 | P7 |

---

# The 11-box session: six sources against one estate

Same protocol as above — one agent per box, one status file per agent under
`estate-status/<agent>.tsv`, numbers not impressions, nothing deleted, a
refusal is a result — on the inventory `estate.inventory.11box`:

    INVENTORY=./estate.inventory.11box sh estate.sh init
    INVENTORY=./estate.inventory.11box sh estate.sh push
    INVENTORY=./estate.inventory.11box sh estate.sh install

The question is no longer "how fast is one pipeline" but **how the vaults scale
with callers**: P-A adds source boxes one step at a time against warm vaults,
P-B adds the ~3% of minting a real nightly load carries, P-C measures pure
minting on its own, and P-D checks that tokenize comes back from a restart
without reloading the vault.

## Ownership

| agent | box | role | owns |
|---|---|---|---|
| A1 | kr | keyring | artio-keyringd, its Postgres primary |
| A2 | kr-sb | standby,orchestra | keyring's standby, Artio Orchestra, Prometheus and Grafana |
| A3 | cu | custody | gateway, tokenize, vaultsvc, hmacsvc, Vault, Postgres primary |
| A4 | cu-sb | standby | custody's standby |
| A5–A7 | src1–src3 | source (ebcdic) | the mainframe file and its jobs, one box each |
| A8 | src4 | source (db2, and ebcdic) | the Db2 database and its jobs; the mainframe file and its jobs |
| A9 | src5 | source (postgres) | the source database and its jobs |
| A10 | src6 | source (kafka) | the broker, the topic and its jobs |
| A11 | tgt | target | SeaweedFS (S3), the catalog |

## What is different from the 8-box estate, and must be checked in P2

Before any phase below, A1 and A3 record these and the orchestrator does not
open P-A until they are as stated:

    # A1: the pool exceeds every caller at once (6 x XOGTA_KEYRING_CONC)
    ssh kr "grep -o 'pool_max_conns=[0-9]*' /etc/xogta/keyring/dsn"         # 256
    ssh kr "journalctl -u xogta-artio-keyringd --no-pager | grep -c pool_max_conns" # 0 warnings
    # A1, A3: the measured Postgres settings are live, on primary and standby
    ssh <box> "su postgres -c \"psql -d postgres -p 5432 -qAtc \\\"SELECT name, setting FROM pg_settings
      WHERE name IN ('max_wal_size','checkpoint_timeout','wal_compression','max_connections')\\\"\""
                                   # 65536 (MB), 1800 (s), lz4, 1000 — on all four clusters
    # A1, A3: GOGC=800 is in the environment of artio-keyringd, vaultsvc and tokenize
    ssh <box> 'for p in $(pgrep -f "artio-keyringd|tok-vaultsvc|tok-tokenize"); do
      tr "\0" "\n" </proc/$p/environ | grep ^GOGC; done'                    # GOGC=800 each

Every source box runs the same slice shape: the same seed arguments, so every
box holds an identical file and the per-box numbers are comparable. The ebcdic
boxes (src1–src4) seed and premint as in P3; src5 and src6 seed their own kind.
src4 is installed as the Db2 source, so its EBCDIC commands carry
`XOGTA_RUN_KIND=ebcdic` in front of `run.sh`, and its Db2 runs leave it off.

Evidence lives where the run script puts it, `/srv/xogta/results/<label>/` on
each source box, and vault-side evidence under `/srv/xogta/results/<label>/` on
kr and cu, written by A1 and A3 with the same label. Labels below are exact.

## Recording on the vault boxes (A1, A3, every run)

For the length of every labelled run, A1 on kr and A3 on cu run:

    L=<label>; R=/srv/xogta/results/$L; mkdir -p $R
    pidstat -u -r -h -C 'artio-keyringd|tok-|postgres' 5 >$R/pidstat.txt &      # CPU per process
    mpstat 5 >$R/mpstat.txt &                                              # CPU per box
    while :; do date -u +%FT%TZ; for p in 18091 9464 9465 9466; do
        curl -s http://$(hostname -I | awk '{print $1}'):$p/metrics 2>/dev/null |
        grep -E '^(http_requests_in_flight|artio_keyring_subject_keys_total)'; done; sleep 5
    done >$R/inflight.txt &
    # ... run ... then kill %1 %2 %3

and, at start and end, `pg_stat_statements`, `pg_stat_bgwriter`/
`pg_stat_checkpointer`, `pg_stat_activity` wait events grouped, and
`pg_stat_replication` into the same directory. "CPU" in a table below means
cores busy, read from `pidstat.txt` as a mean over the run's steady middle,
not a peak.

## P-A — retrieval scaling: 1, 2, 4, 6 source boxes (warm vaults)

Every key already minted (P3's premint and one warm run have happened), so
this is the operating number and nothing commits but sightings. Four steps;
each is the same command on N boxes started within ten seconds of each other
by the orchestrator, 100M rows per box:

    step  boxes                         label
    A1    src1                          pa-n1
    A2    src1 src2                     pa-n2
    A4    src1 src2 src3 src4           pa-n4
    A6    src1 .. src6                  pa-n6

    ssh <src> 'XOGTA_VAULT_WINDOW=20000 sh /opt/xogta/source/current/role/run.sh job pa-n<N> 100000000'
    ssh <src> 'sh /opt/xogta/source/current/role/run.sh verify pa-n<N>'

Each source agent writes rows/s for its box (rows ÷ `stage_job_seconds` from
`summary.tsv`); the orchestrator writes the aggregate as the sum of rows over
the span from the first start to the last finish — not the sum of per-box
rates, which overstates when boxes finish at different times. Fill in:

    N   rows/s per box (each)   aggregate rows/s   custody cores   keyring cores   in-flight custody / keyring (mean, max)
    1
    2
    4
    6

What decides the reading: if aggregate rises ~linearly with N and per-box
holds, the sources are the limit and the vaults have room; if per-box falls as
N rises, the column where it starts to fall is the vault saturating, and the
CPU and in-flight columns say which vault. `values_minted` must be 0 in every
`summary.tsv`; a non-zero value means the vaults were not warm and the step is
re-run, not reported.

## P-B — mixed 97% resolve / 3% mint at 6 boxes

The nightly shape: six boxes at once, 100M rows each, of which ~3% of distinct
cards and customers are new. Seed each box with a slice whose first 97% of
records are the P-A file and the last 3% use a `-seq-base` beyond anything
minted (ebcdic: `XOGTA_GEN_JOBS` slices as in `seed`; postgres and kafka: an
offset `generate_series` / `seq`), so the new keys are disjoint between boxes
and the total minted is known in advance. `run.sh seed` has no offset option,
so this seed is done by hand and its exact command saved as
`/srv/xogta/results/pb-mixed-n6/seed.cmd`. P-C's fresh slices likewise.

    ssh <src> 'XOGTA_VAULT_WINDOW=8192 sh /opt/xogta/source/current/role/run.sh job pb-mixed-n6 100000000'

Record the same table row as P-A (N=6), plus per box `values_minted` and
`values_looked_up` from `summary.tsv`, and from A1/A3 the minted counter's
delta (`artio_keyring_subject_keys_total{outcome="minted"}` on kr; custody's assigned
counter on cu). Expected minted counts are written in the status file **before**
the run; a mismatch is the finding. The comparison that matters is P-B's
aggregate against P-A's N=6: the price of 3% minting at full fan-in.

## P-C — pure mint at 1 and 2 boxes, premint first

Fresh keys only: each box seeds a slice with a `-seq-base` none of the earlier
phases used. Premint first, then the job, so the two-pass shape is the one
measured:

    ssh <src> 'XOGTA_VAULT_WINDOW=8192 sh /opt/xogta/source/current/role/run.sh premint 20000000'
    ssh <src> 'XOGTA_VAULT_WINDOW=8192 sh /opt/xogta/source/current/role/run.sh job pc-mint-n<N> 20000000'

    step  boxes         labels
    C1    src1          premint (under results/premint), pc-mint-n1
    C2    src1 src2     premint, pc-mint-n2

`XOGTA_VAULT_WINDOW` stays ≥ 8192 throughout: custody commits per partition
per request, and at 128 values a request every row paid a synchronous round
trip (25 Sep: 35k → 93k rows/s on that one variable). Record premint mints/s
per vault (distinct values ÷ seconds — a mint rate, not a row rate; never
quote the two as one number), the job's rows/s, and from A1/A3 the commit
count per 1k rows, `IPC:SyncRep` backends at the run's middle, and
checkpoints `requested` vs `timed` (requested must stay ~0 with
max_wal_size 64GB; if it does not, that is the finding). 25 Sep had minting
flat from 1 to 2 pipelines at ~37k/s, commit-bound; C2 against C1 says whether
the estate still is.

## P-D — restart check: tokenize after compaction

Another agent is finishing shard compaction behind a `-compact-after` flag on
tokenize. Once that build is installed on cu, after P-B (so the shards hold
real deltas):

1. A3 records shard state and the custody counters, then compacts:
   `ls -la /var/lib/tokenization/shards | tee $R/shards-before.txt`, run the
   compaction as that build documents, `ls -la` again into `shards-after.txt`.
2. A3: `systemctl stop xogta-tok-tokenize; systemctl start xogta-tok-tokenize`,
   timing until `/ready` on :9466 returns 200 (`date` before and after into
   `restart.txt`; the journal lines for the start into `restart-journal.txt`).
   25 Sep: a restart cost a full reload of the vault — this is the number to
   beat.
3. src1 re-runs a warm slice it has already run:
   `run.sh job pd-after-restart 10000000` and `verify`.

Pass is all three, written as numbers: `values_minted` 0 in the summary; the
custody assigned counter unchanged across the run; and no growth in reads of
the vault tables in `pg_stat_statements` between before and after beyond the
sightings — the lookups resolved from shards, not from Postgres. Ready time
goes in the status file either way.

## Harvest

As P8 above, per box, after every phase rather than at the end:

    INVENTORY=./estate.inventory.11box ONLY="<box>" sh estate.sh harvest
