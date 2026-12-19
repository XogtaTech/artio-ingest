# Installing the estate across machines

Everything else in this repository installs a toolchain. This installs the
services that toolchain talks to, on the machines they belong on, with one
command per host.

    curl -fsSL https://downloads.xogtatech.com/estate/install.sh | sudo sh -s -- --role keyring

Five roles, as many hosts as the estate has:

| role | what runs there | reachable from |
|---|---|---|
| `keyring` | artio-keyringd and its Postgres primary | the source systems |
| `custody` | gateway, tokenize, vaultsvc, hmacsvc, HashiCorp Vault, its Postgres primary | the source systems, through the gateway only |
| `standby` | one vault's synchronous Postgres standby, and nothing else | its primary |
| `source` | the Artio Ingest tools; no listener at all — may appear many times (six in `estate.inventory.11box`) | nothing |
| `orchestra` | k3s, the Artio Orchestra master chart, Prometheus and Grafana — usually rides on a standby host (`standby,orchestra`) | an operator |
| `target` | SeaweedFS (S3), an Iceberg catalog and the loader | the source systems |

A source host declares `SOURCE_KIND=ebcdic`, `postgres`, `kafka` or `db2`,
and the role installs the upstream to match: the generator, a Postgres source
database, a single-node broker, or an IBM Db2 database. The contract, the five
protections and both vaults are the same whichever it reads — which is the
point of running all four against one estate.

`standby` and `source` may appear more than once — one standby per vault, and
as many source systems as there are machines to spare. Several sources at once
is worth measuring: a vault that is fast for one caller and slow for five is a
vault nobody has measured. The 11-box estate
(`release/estate/estate.inventory.11box`) runs `source` six times — three
`ebcdic`, one `db2` that runs EBCDIC jobs as well, one `postgres`, one
`kafka` — beside custody, keyring, their two standbys and a target. `keyring`, `custody`, `target` and `orchestra` are found by
role and may each appear once; `estate.sh` refuses an inventory that repeats
one, or repeats a host name or private address.

`orchestra` rides on a standby, as `standby,orchestra` on keyring's standby host: WAL
replay is single-threaded and leaves the cores idle, and the control plane
needs about one of them. It gets its own host only when there is a spare.

Six sources are also what the connection pools are sized for. artio-keyringd's
pool must exceed the number of concurrent callers — sources ×
`XOGTA_KEYRING_CONC`, 6 × 16 = 96 — so the keyring role installs
`pool_max_conns=256` (`KEYRING_POOL_MAX_CONNS`), custody's vaultsvc and
tokenize get 256 each (`CUSTODY_POOL_MAX_CONNS`), and every cluster gets
`max_connections=1000` so a standby is never configured below its primary.

`release/estate/package-estate.sh` builds the archives, `release/estate/estate.sh`
brings up a whole estate from one machine, and `release/estate/install.sh` is
what a single host runs.

## The shape of it

    source ──────── mutual TLS ────────▶ custody gateway ──┬─▶ tokenize ──▶ hmacsvc (unix socket)
       │                                                   └─▶ vaultsvc ──▶ Vault
       └─────────── mutual TLS ────────▶ artio-keyringd

    every hop above is TLS, verified against one estate CA
    each vault streams to a synchronous standby, over TLS, on its own host
    nothing listens on a public interface

**hmacsvc cannot be moved.** It has no TCP listener in any deployment — it is a
unix socket by design, so it lives wherever tokenize lives. That is why custody
is one host rather than four.

**Each vault needs a synchronous standby**, on its own host or beside its
primary. Both vaults refuse to mint without one: a key or a token that would
not survive a failover protects data that would. Give a vault a `standby` host
in the inventory and the pair splits across two machines, which is what a
failover plan actually looks like — and it puts the network into the wait that
every Artio Custody commit already pays, because Artio Custody waits for the standby to
*replay* each commit rather than merely receive it.

## Transport: a VLAN or a tunnel

`TRANSPORT=vlan` uses the provider's private network; `TRANSPORT=wireguard`
builds a tunnel for hosts that share nothing but the public internet. **The
choice does not change what is encrypted.** Every hop is TLS, verified against
the estate CA, in both cases — including Postgres replication. What the tunnel
adds is a second layer, and what it costs is CPU in the middle of the numbers
being measured, which is why a 10 Gbit private network is better left alone.

Until recently artio-keyringd, vaultsvc and tokenizesvc had no TLS at all: they
served plain HTTP and were kept honest by docker network membership, which
works exactly as long as the whole estate is one machine. They now have TLS
listeners and verify their callers' certificates. Either transport then adds:

- a service binds its private address, or loopback, and never a public one;
- `nftables` drops everything that is not from the private network, except ssh
  and (under wireguard) the tunnel port;
- the gateway is the only service any other host talks to, and it demands a
  client certificate.

## Certificates

One CA per estate, issued by `estate.sh init` on the operator's machine and
never on a host. A host that issues its own certificate proves nothing to the
others; a CA that lives off the estate is what makes "this is the source
system" a statement the vaults can check.

Each host gets one certificate with `serverAuth` and `clientAuth`, valid for a
year, naming its private address and `<name>.<estate>`. It serves with it and
presents it when calling. Postgres uses the same pair, including for
replication, so the hop from a vault to its database is encrypted and verified
like every other.

There is no option anywhere to skip verification. An `https` endpoint with no
CA configured is refused at startup, naming the setting, rather than falling
back to the system roots and failing later with a message about certificates.

## Bringing one up

On the machine with the SSH keys:

    cd artio-ingest
    XOGTA_VERSION=0.1.0 sh release/estate/package-estate.sh ./dist-estate

    cat > estate.inventory <<'EOF'
    ESTATE_NAME=lab
    VERSION=0.1.0
    SSH_USER=root
    TRANSPORT=vlan
    PRIVATE_CIDR=10.0.0.0/24
    HOSTS="
    kr      keyring  203.0.113.11  10.0.0.11
    kr-sb   standby  203.0.113.12  10.0.0.12  STANDBY_OF=keyring
    cu      custody  203.0.113.13  10.0.0.13
    cu-sb   standby  203.0.113.14  10.0.0.14  STANDBY_OF=custody
    ra      orchestra          203.0.113.15  10.0.0.15
    src1    source   203.0.113.16  10.0.0.16  SOURCE_KIND=ebcdic
    src2    source   203.0.113.17  10.0.0.17  SOURCE_KIND=postgres
    src3    source   203.0.113.18  10.0.0.18  SOURCE_KIND=kafka
    "
    EOF

    sh release/estate/estate.sh up

`up` is `init`, `push`, `install`, `status`. It issues the CA, a certificate
per host and (under wireguard) the mesh keys; copies each host its own archive
and configuration; installs the vaults and their standbys together — a primary
waits for its standby to attach, and the standby waits for its primary to
listen — then the control plane, then the source systems, which check both
vaults before they call themselves done.

`./estate-state` holds the CA key, every host key, every mesh key and the
shared credentials — the keyring API token, the gateway credential and both
replication passwords — and, per custody host, `<host>/vault-operator.env`
(below). It is the most sensitive directory on the operator's machine.

## Which host holds which credential

Each host gets a `secrets.env` (`/etc/xogta/secrets.env`, 0600 root) holding
only what its roles' setup reads; `estate.sh init` writes one per host into
`estate-state/<host>/secrets.env` and `push` replaces the host's file with it,
which also takes away anything an earlier release's push (every credential to
every host) left there.

| role | names in its `secrets.env` |
|---|---|
| keyring | `ARTIO_KEYRING_API_TOKEN`, `KEYRING_REPL_PASS` |
| custody | `CUSTODY_SOURCE_CREDENTIAL`, `CUSTODY_REPL_PASS` |
| standby | the replication password of the vault in its `STANDBY_OF`, and no other |
| source | `ARTIO_KEYRING_API_TOKEN`, `CUSTODY_SOURCE_CREDENTIAL`; `S3_ACCESS_KEY`, `S3_SECRET_KEY` when the estate has a target |
| target | `S3_ACCESS_KEY`, `S3_SECRET_KEY` |
| orchestra | `GHCR_USERNAME`, `GHCR_TOKEN`, when the inventory gives them |

A host with several roles gets the union. `sh estate.sh verify` (run by `up`
and by the rehearsal) checks every host: its `secrets.env` names exactly its
roles' set, nothing under `/etc/xogta` holds a Vault token, the unseal key, the
installer's credential or the custody service credentials, the installer state
of earlier releases (`vault-init.env`, `custody-creds.env`,
`custody-approle.env`) is gone, and only a custody host with
`VAULT_UNSEAL=local` keeps an unseal credential. It prints names, never values.

## Vault on the custody host

The custody role initialises Vault with one key share. The **root token** is
used once — to mount the KV engine and AppRole, and to issue the installer a
scoped AppRole (`xogta-installer`: create, never read or replace, the keys
under `secret/tokenization/`; read their metadata; write the `tok-*` policies
and roles; issue their secret_ids) — and is then revoked, and checked revoked.
Every later install logs in with that AppRole and revokes its token when it
ends.

The **unseal key** and the **installer's secret_id** are handed to the
operator: the role writes them to `/run/xogta/vault-handoff.env` (memory),
and `estate.sh install` moves them to `estate-state/<host>/vault-operator.env`
(0600) and deletes them from the host. Move a copy of that file to your secure
store: it is the only way to unseal the vault if the host loses its own copy,
and `estate.sh` needs it for every later custody install, which gets it over
ssh's stdin into `/run/xogta/vault-operator.env` for the length of the
install only. Nothing under `/etc/xogta` holds either.

What happens after a restart is `VAULT_UNSEAL` in the inventory:

- `local` (the default): the custody host also keeps the unseal key, encrypted
  with `systemd-creds` to the host's credential key (and its TPM, when it has
  one) in `/etc/xogta/vault-unseal.cred`, and `xogta-vault-unseal.service`
  unseals at boot. The estate comes back from a power cut with nobody
  involved, which is what a rehearsal or a leased benchmark session needs. A
  copy of the file without the host's key opens nothing; root on the running
  host can still decrypt it. Where `systemd-creds` cannot encrypt, the key is
  a plain 0400 file, `/etc/xogta/vault-unseal.key`, and the install and
  `verify` say so.
- `manual`: no key on the host. After a restart Vault is sealed and
  `xogta-vault-unseal.service` waits, and with it every custody service. Run
  `sh estate.sh unseal`: it sends the key from `vault-operator.env` over ssh's
  stdin to Vault's unseal endpoint, so it touches neither the disk nor a
  command line, and the services start. This is the choice for anything
  holding real card numbers: a stolen or imaged host cannot open its vault.

Changing it is an inventory edit, `estate.sh init`, `push`, and
`ONLY=<custody host> estate.sh install`. `sh rehearse-lxd.sh reboot cu`
restarts the custody container and proves the choice: back by itself with
`local`, waiting until `estate.sh unseal` with `manual`.

A host installed by an earlier release has `/etc/xogta/vault-init.env`, the
unseal key and root token in plain text. Its next install hands both on as
above, issues the installer AppRole, revokes the root token and deletes the
file, and also deletes `custody-creds.env` (the gateway's and tokenize
service's credentials, which no service read: each service reads its own copy
from its 0400 file under `/etc/xogta/custody`) and `custody-approle.env`
(the services' secret_ids, which live in their own files, and the rotation
tool's, which is now issued when a rotation runs rather than kept).

## What each host generates for itself

Some secrets must not come from the operator's machine, and these do not:

| secret | where it is made | what happens if it is lost |
|---|---|---|
| the two KEKs | the keyring host, once | every wrapped key in that database is scrap |
| `k_index` and the DEK | the custody host's Vault, once | every token and sealed PAN is unreadable |
| Vault's unseal key | the custody host, handed to the operator (above) | the vault cannot be unsealed |
| Postgres replication and application passwords | each vault host | recoverable; reinstall regenerates them |
| the FF1 key | the source host, once (`/etc/xogta/source-secrets/fpe-key`, 0400) | FPE columns cannot be reproduced |

The `/etc/xogta/keyring/` directory (the KEKs, DSN and API token, one 0400 file
each) and `estate-state/<custody host>/vault-operator.env` are the two things
worth backing up the way an HSM partition would be.

## Disks

Each host claims its spare NVMe devices: one filesystem at `/srv/pg` for a
vault or a standby, and every spare device striped into `/srv/xogta` on a
source system, because the extract is read back once at full speed and a lost
stripe loses a file that is regenerated rather than data that matters. A device
that already holds a filesystem, a partition or an array is never touched.

Without this everything lands on the boot disk, and a 228 GiB extract on a
500 GB boot disk fails hours into a run rather than at install time.

## NUMA and DDR4

Two sockets of DDR4 is two NUMA nodes, and three defaults are wrong for that:

- **Transparent huge pages off.** Postgres asks for explicit huge pages above
  32 GB of buffers; THP on top of that stalls under a write-heavy load while
  the kernel defragments.
- **Postgres started under `numactl --interleave=all`.** A 64 GB buffer pool
  allocated on one node means every backend on the other socket reads across
  the interconnect. Interleaving makes every backend equally far from memory,
  which is the best answer short of pinning backends to nodes.
- **`vm.zone_reclaim_mode=0` and `vm.swappiness=1`.** A machine with 256 GB
  should never swap a vault's buffers, and local reclaim on a NUMA box evicts
  cache rather than using the other socket's free memory.

The source role also records `XOGTA_DECODE_WORKERS` as the count of *physical*
cores rather than threads. The decode touches every byte once, so it is
bandwidth-bound: the second thread of a core mostly waits for memory the first
thread is already waiting for.

## Why the Postgres settings are what they are

The installer does not use the distribution's defaults, because on this
workload they cost about 4× throughput. Measured on 2026-09-21, minting into a
vault holding 12–17M rows:

| standby | mints/second | trend |
|---|---|---|
| 1 GB buffers, default background writer | 16,200 | falling |
| 4 GB buffers, tuned writer and read-ahead | 58,000–69,000 | flat over 3M |

Artio Custody commits with `synchronous_commit=remote_apply`, so every commit waits
for the standby to *replay* it, and replay is single-threaded. With too little
memory the replay reads a page from disk and evicts a dirty one for nearly
every record — about a million of each per million mints — and the whole estate
waits behind it. The settings in `release/estate/lib.sh` give each cluster a
quarter of the host's RAM — a third when it is the only cluster on that host,
which is what a `standby` host is — raise `bgwriter_lru_maxpages` from 100 to
1000, drop `bgwriter_delay` to 10 ms, and deepen replay read-ahead
(`maintenance_io_concurrency` 128, `wal_decode_buffer_size` 16 MB). Above
32 GB of shared buffers they also request huge pages, because 4 KiB pages at
that size cost gigabytes of page tables.

Checkpoints are timer-driven: `max_wal_size` 64 GB, `checkpoint_timeout`
30 min, `wal_compression` on. With 1 GB, custody forced a checkpoint about
every 20 seconds and, with `full_page_writes`, wrote ~100 GB of WAL for a
2.9 GB database; at 64 GB it wrote 6.2 GB per 10M mints and premint doubled
(2026-09-25). The cost is crash recovery that may replay up to 64 GB of WAL.
The Go services on the mint path (artio-keyringd, vaultsvc, tokenize) run with
`GOGC=800` (`XOGTA_GOGC`): vaultsvc at the default spent two thirds of its CPU
in the collector.

The installer also pre-loads each vault's tables and indexes into memory when
it finishes (`pg_prewarm`, heaps first so indexes survive), because a cold
vault reads every random page from disk.

**Give the vault hosts real memory.** These are the numbers that decide the
run: 64 GB per vault host is comfortable for tens of millions of keys, 16 GB is
not.

## Metrics and logs

Every service already exposed Prometheus metrics; nothing collected them. Now
the admin listeners bind the private address, every host runs a node exporter,
every database host a Postgres exporter, and the control host runs Prometheus
and Grafana. The scrape configuration is generated from the inventory by
`estate.sh init`, so a host that moves cannot leave a stale target behind.

Because a leased box is returned with everything on it, `estate.sh harvest`
copies home, incrementally and repeatably:

- the journal since the last harvest, by cursor, so nothing is copied twice or
  missed in between;
- the Postgres logs, settings, table sizes and `pg_stat_statements`;
- the configuration as installed, with **every secret's value replaced** — the
  shape survives, the credentials stay on the host that made them;
- what the runs wrote: manifests, stage timings, resource usage, summaries;
- the machine's own facts: CPU, memory, NUMA, disks, firewall, packages,
  versions;
- and from the control host, a Prometheus snapshot of the series themselves.

`estate.sh watch` runs that on a loop. Harvesting only at the end is a plan
that fails the first time a box dies at hour seven. The journal is configured
persistent and unthrottled for the same reason: a rate-limited log is a
question nobody can answer afterwards.

`RUNBOOK.md` is the session itself — one agent per box, ten hours, the phases
in order, and what each agent records.

## Kafka on a source host

A source host with `SOURCE_KIND=kafka` runs a broker from Apache's tarball
(Kafka 4.3.2 by default; `KAFKA_VERSION` changes it). Apache's mirrors carry
only current releases: a release that has dropped off them, as the 3.x line
did in December 2026, is only on archive.apache.org, which throttles to tens
of KB/s, most of an hour for the tarball. A current release comes from dlcdn
in seconds (the 135 MB 4.3.2 tarball took about 5 s through the mirror
chooser, measured December 2026). The role takes it from the first of these
that has it:

1. `KAFKA_TGZ`: a tarball already on the host. Nothing is downloaded.
2. A tarball in the source archive (`BUNDLE_KAFKA=1 sh
   release/estate/package-estate.sh` puts it there with its `.sha512`), or in
   `/opt/xogta/release`.
3. `APACHE_MIRROR`: your own or the nearest Apache mirror (Artifactory, Nexus,
   a university mirror), laid out as Apache's dist, so
   `$APACHE_MIRROR/kafka/<version>/<tarball>`.
4. Apache's mirror chooser (`closer.lua?action=download`). It only picks a
   nearby mirror for current releases; for an older one (3.9.1, say) it sends
   you to the archive.
5. dlcdn.apache.org, then downloads.apache.org (current releases only).
6. archive.apache.org, last, retried and resumed until it finishes.

Each download connects within 20 seconds, resumes where an earlier try
stopped, and moves on from a source slower than 100 KB/s for a minute (the
archive excepted). Whatever the source, the tarball must match Apache's
published SHA-512 or the install stops: the digest comes from a `.sha512`
beside the tarball, from `KAFKA_SHA512`, or from downloads.apache.org or
archive.apache.org. An air-gapped host therefore needs the `.sha512` next to
its `KAFKA_TGZ` (or `KAFKA_SHA512` set); a bundled tarball carries it.

`APACHE_MIRROR`, `KAFKA_TGZ`, `KAFKA_VERSION` and `KAFKA_SHA512` go at the top
of the inventory (estate.sh writes them into each source host's
`estate.conf`), or after one host's private address to set them for that host
alone. `estate.inventory.11box` shows the first two.

The broker is a single KRaft node, broker and controller both, and needs
Java 17 or later (the role installs it). A fresh install formats its storage
as a dynamic quorum (`controller.quorum.bootstrap.servers`, `kafka-storage
format --standalone`), the 4.x way. A host that already runs another release
(3.9.1, from an estate before 0.1.5) is upgraded in place: the role replaces
`/opt/kafka`, keeps the log directory and its static
`controller.quorum.voters`, which 4.x still reads, so topics survive. Its
metadata stays at the old `metadata.version` until you finalise it with
`/opt/kafka/bin/kafka-features.sh --bootstrap-server <broker> upgrade
--release-version 4.3`; nothing in the estate needs the newer level.

The extractor's client (segmentio/kafka-go) is tested against 4.1, 4.3 and
4.4 brokers in CI (the `kafka-broker` job), because Kafka 4.0 removed the
oldest protocol versions (KIP-896) and a client that still sends one fails
only on the wire.

## Db2 on a source host

A source host with `SOURCE_KIND=db2` runs IBM Db2 Community Edition and the
extract reads it through IBM's CLI driver. Both are IBM's, under IBM's
licence, so the inventory accepts it in so many words, `DB2_LICENSE=accept`
at the top (or on the host's own line); `estate.sh` refuses a db2 source
without it before anything is pushed.

The extractor reaches Db2 through cgo, so the release carries a second build
of it, `artio-extract-db2` (`-tags db2sql`), made when the release is:

    ARTIO_WITH_DB2=1 XOGTA_VERSION=0.1.15 sh release/estate/package-estate.sh ./dist-estate

It is linux/amd64 only and is linked against IBM's driver, whose
`linuxx64_odbc_cli.tar.gz` comes from `ARTIO_DB2_CLIDRIVER_TGZ` or
`~/.artio/db2/` (fetched from IBM once if absent). On a Linux amd64 machine
with a C compiler it builds natively; anywhere else, a Mac included, it builds
in a `linux/amd64` Go container, so Docker must be running. The driver is not
put in the archive; the host installs its own, below. A db2 host refuses a
release built without `ARTIO_WITH_DB2=1`, and says which flag it needs.

On the host the role:

1. installs Docker (`docker.io`) if the host has none, kept out of the firewall
   (`iptables` off, no bridge), and passes a proxy in the install's
   environment on to the daemon;
2. runs `icr.io/db2_community/db2:12.1.6.0` (`DB2_IMAGE`) as
   `xogta-db2.service`, with host networking on port 50000 and its data in
   `/srv/xogta/db2`, so a restarted container finds its instance and
   database. A host with no route to icr.io loads the image from
   `DB2_IMAGE_TAR`, a `docker save` of it. The pull is about 1.6 GB, and the
   first boot creates the instance and the `CARDS` database in a few minutes;
   the role waits for the database to answer;
3. installs IBM's CLI driver in `/opt/xogta/db2/clidriver`, where
   `artio-extract-db2` looks for it, from `DB2_CLIDRIVER_TGZ` (a copy on the
   host), `/opt/xogta/release/linuxx64_odbc_cli.tar.gz`, or IBM's download
   (`DB2_CLIDRIVER_URL`), resumed across tries;
4. writes the DSN, password included, to
   `/etc/xogta/source-secrets/source-dsn` (0400), which the job hands the
   extract as `PARQ_DSN_FILE`, and connects with the extract itself
   (`-list-tables`) before it calls the install done. The DSN says
   `AUTHENTICATION=SERVER`, which on this loopback connection avoids the
   driver's crypto start-up that spins on some AMD processors
   ([native-drivers.md](native-drivers.md)).

`run.sh seed` writes a delimited file of the same rows the other sources
hold and `LOAD`s it into the table `CARDS` (minimally logged and
`NONRECOVERABLE`, so a 100M-row seed does not fill the transaction log). Its
columns are quoted lower case, so the extract's columns, the contract and the
Iceberg table are the same as for every other source. `run.sh job` reads it
with `artio-extract-db2 sql -driver db2 -from-table cards`.

Every source archive carries the EBCDIC generator, so a db2 host is an EBCDIC
source too: `XOGTA_RUN_KIND=ebcdic sh run.sh seed|premint|job ...` runs the
file source there without reinstalling. That is how `estate.inventory.11box`
uses src4.

`DB2_LICENSE`, `DB2_IMAGE`, `DB2_IMAGE_TAR`, `DB2_CLIDRIVER_TGZ` and
`DB2_CLIDRIVER_URL` go at the top of the inventory, or after one host's private
address, as Kafka's do.

## Rehearsing in containers

`release/estate/rehearse-lxd.sh` runs the same scripts against LXD containers
on one Linux machine. Run it from a directory holding the scripts and the
release as `dist-estate/` (or point `ESTATE_DIST` at it):

    REHEARSE_BOXES="one:keyring,custody,target,source:CUSTODY_PG_PORT=5442,CUSTODY_PG_STANDBY_PORT=5443" \
      sh rehearse-lxd.sh up && sh rehearse-lxd.sh install    # one box first
    sh rehearse-lxd.sh down
    sh rehearse-lxd.sh up && sh rehearse-lxd.sh install      # then the eight
    sh rehearse-lxd.sh smoke 100000                         # every source, into Iceberg, read back
    sh rehearse-lxd.sh purge                                 # containers, network, profile, proxy

`REHEARSE_BOXES` replaces the eight-box set (`name:roles:extras`, extras
comma-separated). The profile raises the containers' memlock limit, which
artio-keyringd and Vault need. On a machine that also runs Docker, Docker's
`FORWARD` policy drops the bridge's traffic to the internet; the rehearsal
detects that and points the containers at `rehearse-proxy.py`, a forward proxy
on the bridge address that needs no root. `purge` stops it.

## Failing a vault over

When a vault's Postgres primary is lost, one command moves the vault onto its
standby:

    sh estate.sh promote custody      # or keyring
    sh estate.sh replication custody  # pg_stat_replication on the new primary

It stops the vault's services, fences the old primary, promotes the standby
(which then serves the estate certificate and admits the vault host's
application role over TLS), rebuilds the old primary as the new synchronous
standby from a fresh base backup, points the services' DSN files at the new
primary and waits for them to be ready. Both vaults refuse to mint without a
synchronous standby, so minting resumes once the rebuild is synchronous.
Running the same command again fails back.

**Fencing fails closed.** After stopping the services and the old primary's
cluster, `promote` checks on that host that the services are inactive and the
cluster is down: no live postmaster, no postgres process left in its data
directory, nothing answering on its port. Nothing is promoted until that check
passes. If it fails and the old primary is still serving, the services are
started again against it and the vault is as it was; the standby stays a
standby.

**An unreachable old primary is refused.** A host that does not answer SSH may
still be accepting writes, and promoting beside it would leave two primaries.
`promote` changes nothing and says so. Fence the host by other means — power it
off, or cut it from the network — and then state which:

    sh estate.sh promote custody --old-primary-is-down=powered-off   # or =isolated

The statement, the time and the operator's user name are appended to
`estate-state/fence-audit.log` before anything changes. The standby is then
promoted without a standby of its own, so the vault does not mint (custody's
tokenizer does not start) until one attaches. When the old host is back — it
may come up as a primary, and it is the stale one — rebuild it as the standby
of the side the vault's DSN files name:

    sh estate.sh rejoin custody

`rejoin` fences that side with the same check, rebuilds it, waits for it to be
synchronous, restarts the services and records itself in the same log. The
override is only accepted for an old primary that cannot be reached; one that
answers is fenced by stopping it.

The vault services and custody's HashiCorp Vault live on the vault host, so
this covers the loss of the vault's database, not of the vault host itself:
a lost vault host is a reinstall of that host against the promoted database
(the override promotes the standby and stops there).
The rebuild copies the whole database, and the old primary's data directory
is kept beside it as `<cluster>.stale-<time>`; budget the disk for both.

## Verifying an installation

`estate.sh status` reports each host's mesh handshakes, its `xogta-*` units and
its Postgres clusters. On the source host, the installer already checked that
it can reach both vaults over TLS with its own certificate, and said so.

To check a refusal rather than an acceptance — the more useful direction — call
a vault with a certificate the estate CA did not sign:

    curl --cacert /etc/xogta/tls/ca.pem --cert rogue.crt --key rogue.key \
      https://10.77.0.10:18090/v1/encrypt

The vault logs `TLS handshake error ... failed to verify certificate` and the
client gets no answer. A vault that accepts that call is not configured the way
this document describes.

## What is not here yet

- **Nothing is signed.** `SHA256SUMS` vouches for the archives; nothing vouches
  for `SHA256SUMS` (`release/README.md` names minisign and cosign as the fix).
- **Certificates are not renewed.** They last a year and are reissued by
  deleting `estate-state/<role>/host.crt` and running `init` and `push` again.
- **Debian and Ubuntu only.** Other distributions are refused by name rather
  than half-installed.
- **One estate per operator directory.** `estate-state` is the estate; two of
  them need two directories.
- **A standby is not promoted automatically.** An operator decides, then runs
  `estate.sh promote` (see "Failing a vault over").
