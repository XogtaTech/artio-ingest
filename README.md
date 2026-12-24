# Artio Ingest

Extract, protect, transfer and load: the ingestion part of the
[Artio](https://github.com/xogtatech/artio) data platform. It reads
mainframe files, databases, files and Kafka, protects sensitive columns in the
extract itself (tokenised through Artio Custody, encrypted under a per-person
Artio Keyring key, or format-preserving encrypted, pseudonymised or masked)
before any file is written, moves the files to any cloud, and commits them to
Apache Iceberg. Every run is one `artio-run` contract and leaves manifests, a
governance bundle and OpenLineage events; each run's extract manifest records
the digest of the run's before it, and `artio-extract verify -chain` checks
the sequence ([what the chain covers](artio-run/README.md#the-manifest-chain)).
All Go, no JVM in the data path.

This README is the current record. How it got here, with the measurements
taken on the way, is under [docs/history/](docs/history/),
[docs/measurements/](docs/measurements/) and [docs/articles/](docs/articles/).

**Pilots, commercial licences and questions:** contact@xogtatech.com. Part of
the [Artio data platform](https://github.com/xogtatech/artio).

## Status

The current release is v1.10.6 ([CHANGELOG.md](CHANGELOG.md)), and every push
to `main` is gated by CI. Two words below mean two different things:

- **Live-tested**: run end to end against real servers or files in a recorded
  run whose evidence is committed (the scale matrix, the platform demo, the
  measurements, the benchmarks).
- **Early access**: the code is complete and unit- or contract-tested, but no
  recorded live run covers it.

| Part | What it does | Status |
|---|---|---|
| `artio-decode` | Mainframe files to Parquet by COBOL copybook, over [mainframeconv](https://github.com/xogtatech/mainframeconv) and [gomainframe](https://github.com/xogtatech/gomainframe) | Live-tested: 50M and 100M EBCDIC records (`docs/measurements/`). The AIX build is compiled in CI, never run on AIX: early access |
| `artio-extract` | `unload` (mainframe files), `sql` (Postgres, MySQL/MariaDB, SQL Server, Oracle, Sybase, SQLite in pure Go; DB2 with `-tags db2sql`; any ODBC source with `-tags odbcsql`), `files` (CSV, JSONL, Avro, Parquet), `kafka`, `connect` (any [artio-connect](https://github.com/xogtatech/artio-connect) connector); column data quality and protection in the stream; watermark deltas; manifests | Live-tested over 13 source kinds in the scale matrix (`deploy/scale/artifacts/SCALE-REPORT.md`) and 16 in the platform demo, including SAP HANA and MongoDB through connectors. ODBC: tested with unixODBC and psqlodbc against Postgres, every push (types, incremental windows, a parallel read: `docs/measurements/2026-12-24-odbc/`); with any other ODBC driver, early access |
| `artio-tokstage` | The protection modes: `vault-token` (Artio Custody's batch client, `tokclient`), `encrypt` (per-subject keys from Artio Keyring), FF1 `fpe` (NIST-vector tested), `pseudonymize`, `mask` | Live-tested: ten million rows, cold and warm, against a real Custody and Keyring (`deploy/blogstack/RESULTS.md`) |
| `artio-ship` | Transfer to S3, GCS and Azure: azcopy, rclone or a native SDK backend | Live-tested over the S3 protocol: the `native` and `rclone` backends against Versity S3 Gateway over TLS, every push (`tests/ship-s3`, `docs/measurements/2026-12-24-ship-s3/`). Early access against AWS, GCS and Azure, in `azcopy`, and on AIX, where CI only compiles it. The platform demo's cloud runs wrote to S3, GCS and ADLS with the extract's own object-store output (`-out s3://…`, `-mirror`) instead |
| `artio-load` | Iceberg `append` (no re-encoding: field ids stamped as files stream out), `snapshot`, copy-on-write `upsert`; catalogs `rest`, `polaris`, `unity`, `glue`, `biglake`, `sql`, `hive`; gated schema evolution; replay guard | Live-tested against local REST catalogs, Glue and BigLake (platform demo, `evidence/cloud/`), and Polaris on Azure and Unity Catalog (findings 67-75 in `deploy/platform-demo/README.md`). Snowflake read the tables it committed, and the Delta adapter appended into Unity Catalog, in the August 2026 cloud tests (`docs/history/2026-08-cloud-test-plan.md`, `docs/articles/push-not-pull.md`). The `hive` catalog commits in CI against Apache Hive 3.1.3's metastore and Cloudera's Hive 3.1.3000 build, read back by Spark 3.5.4 and 3.5.8, Hive 3.1.3 and Impala 4.4.1 and 4.5.0 (see Supported platforms). The `sql` catalog, over SQLite with SeaweedFS over TLS as the store, took one append to each of seven tables of 200,000 rows on 24 December 2026, each read back through the catalog as its snapshot and record count (`docs/measurements/2026-12-24-sql-catalog/`) |
| `artio-run` | Single-run contracts: `scaffold`, `validate`, `run`, `status`, `archive`; capability-gated validation, drift and DQ checks before commit, governance bundles, OpenLineage, metrics and a trace per run | Live-tested: every run in the scale matrix and the platform demo |
| `artio-dq`, `artio-secrets`, `artio-obs`, `artio-catalog` | Libraries: data quality, credential references (`env:`, `file:`, `vault:`, `awssm:`, `azkv:`) with rotation, observability, catalog properties | Exercised through the commands above; `vault:` end to end in `deploy/vault/` |
| `artio-ingest-api`, `artio-ingest-ui` | Contract authoring: read a schema, propose classes, draft and publish contracts; LDAP or OIDC sign-in | Early access (dev-phase, meant to bind to loopback). Used for every contract in the platform demo |
| `release/` | Release archive and a multi-host estate installer | Live-tested: the installer put the estate on eight leased servers on 23 September 2026, native services with TLS, and 96.6 million rows went through its Custody (`docs/measurements/estate-2026/`) |

Artio Custody (the token vault) and Artio Keyring (per-person keys) are
separate repositories. This one carries only their clients, so everything here
builds and tests without them.

## What it does not do

- **No production deployment yet.** Prebuilt binaries are published at
  downloads.xogtatech.com ([docs/INSTALL.md](docs/INSTALL.md)).
- **Connectors are sandboxed only on Linux, and signed only if you ask.**
  Installed connectors are refused unless signed by a trusted key when
  `ARTIO_CONNECTORS_TRUSTED_KEYS` is set. Without it nothing is checked
  (with a warning). On Linux each connector runs under Landlock, a seccomp
  deny-list and `no_new_privs`, as far as the kernel allows. Network limits
  are by TCP port only, and only for a signed manifest that declares them.
  On macOS and Windows there is no sandbox. Production sets both: the
  binary archives ship `etc/artio-production.env`, which requires
  signatures and sets `ARTIO_CONNECTORS_SANDBOX=strict`. Keep the
  connectors directory writable only by the platform account
  ([artio-extract/README.md](artio-extract/README.md#connectors-and-what-they-are-trusted-with)).
- **Connector contract v2 is opt-in.** `artio-extract connect
  -contract=v2` (`source.contract: v2`) reads through artio-connect's v2
  contract, stable from artio-connect v1.5.0: projection, filter pushdown,
  splits read ahead, watermark reads, and the read's consistency and the
  connector's reported transport in the manifest, landing the same rows as
  v1. The default stays v1, and the v2 path has not been benchmarked against
  a live HANA or MongoDB
  ([artio-extract/README.md](artio-extract/README.md#connector-contract-v2)).
- **PII classification reduces the review; it does not replace it.** The
  classifier (Presidio on sampled values, plus a column-name dictionary) found
  **78.3% (90 of 115)** of the personal columns in schemas it was not tuned on,
  and 88.2% (15 of 17) in the schema it was built against, on synthetic data
  ([CLASSIFIER-RECALL-2026-12.md](deploy/scale/artifacts/CLASSIFIER-RECALL-2026-12.md);
  the August 2026 scale matrix measured 45.7% before the name check and the
  free-text rule were fixed). It misses roughly one personal column in five on
  unfamiliar schemas, and non-English column names largely go unrecognised. The
  authoring UI proposes classes; a person must confirm every column, and
  protection follows only what the contract says.
- **SQL extracts write decimals, dates and timestamps as text.** They are
  Parquet strings holding the exact value the driver returned, so nothing is
  rounded or reinterpreted; consumers cast. Postgres `bytea` also lands in a
  string column (its raw bytes), not a binary one. Integers land typed at
  their declared width (TINYINT as INT32 annotated INT(8)); an unsigned
  integer takes the next signed width, since CDP engines have no unsigned
  types, and UNSIGNED BIGINT lands as DECIMAL(20,0), which artio-load does
  not take as an upsert key.
- **A failed extract leaves its partial Parquet file in place.** This is
  deliberate: the manifest is written only on success, and nothing downstream
  loads a file no manifest describes. Load from the manifest, not from the
  directory.
- **Tokenisation fails closed.** An unreachable vault, a batch timeout or a
  partial batch aborts the run; nothing is written in the clear instead.
  Artio Custody must be at least as new as the `tokclient` talking to it.
- **Minting new tokens is the slow path.** A first load of cards the vault has
  never seen is bound by the vault's commits; repeat loads resolve from memory
  and are many times faster. Measure with your own cardinality.
- **Delta is append-only** and behind a build tag; merge-on-read Iceberg
  writes are refused (`docs/repro-iceberg-mor`).
- **Iceberg goes through a fork** of apache/iceberg-go v0.8.0 with patches
  Unity, HDFS and read-only catalogs need:
  [third_party/iceberg-go/PATCHES.md](third_party/iceberg-go/PATCHES.md).
- **`artio-extract` does not build for AIX**: its pure-Go SQLite driver has
  no AIX port. `artio-decode` and `artio-ship` do, though neither has run on
  AIX.
- **Designed and not yet built:** `artio-load append -local`, an
  `-input-manifest` link in `artio-ship`, `-json` output modes,
  `artio-run run -step` and `provision`, sample-based `validate -source`, a
  standalone backfill tool, and the artio-decode roadmap (IXF, FastExport/TPT;
  `artio-decode/ROADMAP.md`).

## Forked dependencies

One dependency is a modified copy rather than the upstream release. It is
built into `artio-load`, and artio-etl requires the same copy.

| Dependency | Upstream base | Why it is forked | Exit condition |
|---|---|---|---|
| [`third_party/iceberg-go`](third_party/iceberg-go/PATCHES.md) | apache/iceberg-go v0.8.0 (Apache-2.0) | Unity Catalog refuses the `schema.name-mapping.default` property, and v0.8.0's opt-out (`WithoutAutoNameMapping`) does not reach the by-path appends, replaces and deletes artio-load uses, so no append to Unity could commit; upstream has no `hdfs://` FileIO, so a Hive warehouse on HDFS cannot be read or written; and upstream hides a REST catalog's endpoint list, which is how a read-only catalog (Fabric OneLake) is refused as a target when opened. The v0.7.0 fork's cherry-picked copy-on-write delete fix was dropped: v0.8.0 has it | A release that lets the name mapping be turned off on the by-path and delete paths, exposes the endpoint list and reads/writes `hdfs://`. None proposed upstream yet; drafts are in [UPSTREAM-PROPOSALS.md](third_party/iceberg-go/UPSTREAM-PROPOSALS.md) |

[PATCHES.md](third_party/iceberg-go/PATCHES.md) lists each change, the
upstream status checked against each release, how to re-sync, and how the pin
is checked; [ARTIO-PATCHES.md](third_party/iceberg-go/ARTIO-PATCHES.md) has
the full account.

## Supported platforms

The on-premises floor is **Cloudera Base on premises 7.3.1 SP3** (build
7.3.1.500 or later), and the platform is tested up to **7.3.5.0**, the newest
release. What Artio Ingest lands and commits is read by the engines those
releases ship, at their versions. Cloudera's binaries are not public, so CI
proves it against the Apache releases of the same versions, in containers
([tests/cdp-compat](tests/cdp-compat/run.sh),
[tests/kafka-cdp](tests/kafka-cdp/run.sh), and
[tests/kerberos-cdp](tests/kerberos-cdp/run.sh) for a kerberised cluster).

| Component | 7.3.1 SP3 (7.3.1.500+) | 7.3.5.0 |
|---|---|---|
| Hadoop | 3.1.1 | 3.4.2 |
| Hive | 3.1.3000 | 3.1.3000 |
| Spark 3 | 3.5.4 | 3.5.8 |
| Impala | 4.4.0 | 4.5.0 |
| Iceberg | 1.5.2 | 1.10.1 |
| Parquet | 1.12.3 | 1.16.0 |
| ORC | 1.8.3 | 2.0.3 |
| Kafka | 3.4.1 | 3.9.2 |
| ZooKeeper | 3.8.1 | 3.8.5 |

| Component | What Artio Ingest does with it | Proven against |
|---|---|---|
| Hive Metastore (Hive 3.1.3000) | `artio-load -catalog-provider hive` creates and commits Iceberg tables through it at `file:`, `hdfs:` or object-store locations; over Kerberos SASL at the `authentication`, `integrity` or `privacy` protection | Apache Hive 3.1.3's metastore, and Cloudera's own Hive 3.1.3000 metastore build (the one Apache Impala's quickstart ships); kerberised Hive 3.1.3 at `privacy` |
| HDFS (Hadoop 3.1.1) | artio-load writes data and metadata files to HDFS: Kerberos, `privacy` RPC and data transfer protection, an HA nameservice (`hdfs://nameservice1`, failing over to the active NameNode), and transparent encryption zones (data keys decrypted by the KMS over SPNEGO) | Apache Hadoop 3.1.4 (the 3.1 line) and 3.4.2 (Cloudera 7.3.5's): two NameNodes in HA with the standby listed first, a KMS, `/warehouse` an encryption zone; every file written is checked to be encrypted on disk, and Spark 3.5.4 with Iceberg 1.5.2, logged in from a keytab, reads every value back |
| Iceberg | Tables are created at format version 2 with iceberg-go's defaults (zstd, v2 data pages for the files Iceberg itself writes on an upsert) | Spark 3.5.4 with `iceberg-spark-runtime-3.5_2.12` 1.5.2, and Spark 3.5.8 with 1.10.1, read appends, snapshot partition replaces, copy-on-write upserts and packed decimals with the expected values; Hive 3.1.3 with `iceberg-hive-runtime` and `iceberg-hive3` 1.5.2 reads every row back, the upsert's zstd rewrites included |
| Parquet | The `sql`, `files`, `kafka` and `connect` extracts land Snappy files on arrow-go's defaults (format 2.6 footer, v1 data pages) | Hive 3.1.3's own Parquet reader and Impala's, over the landed files as plain Parquet tables |
| Impala 4.4 / 4.5 | Reads the Iceberg tables and the landed files | Apache Impala 4.4.1 answers the same checks as Spark through the Iceberg tables, upserted one included, and reads the landed files as plain Parquet. Apache Impala 4.5.0 likewise, partitioned tables included |
| Kafka 3.4.1 on ZooKeeper 3.8.1 | `artio-extract kafka` over PLAINTEXT, SSL, and SASL (GSSAPI, PLAIN, SCRAM-SHA-256, SCRAM-SHA-512) on PLAINTEXT or SSL, configured by the Java `client.properties` a Cloudera client already has (`-kafka-properties`, or `ARTIO_KAFKA_PROPERTIES_FILE`), with PEM trust and key stores | Apache Kafka 3.4.1 with TLS, SASL_SSL SCRAM-SHA-512 and SASL_SSL GSSAPI: the broker tests and an `artio-extract kafka` run on each TLS and SCRAM listener, an `artio-extract kafka` run over GSSAPI, and a wrong password, a wrong keytab and an unknown principal refused |

The commands are static Go binaries and need no JVM or Python on the hosts
that run them. Where the platform does need them, it runs on **JDK 17** and
**Python 3.11** only, as 7.3.1 SP3 does.

**Not supported: CDP 7.1.9 (every service pack) and 7.3.1 before SP3.** CDP
7.1.9 ships Impala 4.0, which refuses a Parquet file whose footer records
format version 2, and both ship Spark 3.4
or older. Artio does not write down to them: upgrade the cluster to **7.3.1
SP3 (7.3.1.500)** or later. Nothing Cloudera has deprecated is supported
either: not Spark 2, not RHEL 7.9, not PostgreSQL below 14.

What a Cloudera deployment needs to know:

- **Kerberos** is configured with what a CDP administrator hands a client
  (see [Kerberos](#kerberos) below). The login is pure Go, from a keytab:
  no libkrb5, no `kinit`, no ticket cache.
- **The Hive Metastore is the catalog.** artio-load does not offer Iceberg's
  HadoopCatalog as a destination: its commit needs an atomic rename the
  pure-Go HDFS client does not expose.
- **Read timestamps in Hive through the Iceberg table.** A plain
  (non-Iceberg) Hive 3.1 table over the landed files cannot read their
  timestamp columns: Hive 3.1's Parquet reader takes only INT96 timestamps
  (HIVE-21215, fixed in Hive 4, which no Cloudera release ships). Through the
  Iceberg table Hive reads them, as Spark and Impala do either way.

### Kerberos

The Hive Metastore and HDFS take the client configuration directory of a CDP
gateway host and a keytab, as catalog properties (`-catalog-props`, or a
catalogs-file entry's `properties`, which artio-run and artio-etl pass through
as they are):

| Property | Value |
|---|---|
| `hadoop.conf-dir` | The directory holding `core-site.xml`, `hdfs-site.xml` and `hive-site.xml` (`/etc/hive/conf` on a gateway) |
| `kerberos.principal` | The principal to log in as, `artio@EXAMPLE.COM` (the realm may be left to `krb5.conf`) |
| `kerberos.keytab` | The keytab holding its keys |
| `kerberos.krb5-conf` | The realm's `krb5.conf`; default `$KRB5_CONFIG`, then `/etc/krb5.conf` |

```
artio-load append -catalog-provider hive -catalog-uri thrift://hms1.example.com:9083 \
  -catalog-props hadoop.conf-dir=/etc/hive/conf,kerberos.principal=artio@EXAMPLE.COM,kerberos.keytab=/etc/security/keytabs/artio.keytab \
  -table cdp.accounts -object-prefix @table ...
```

From the files, only these are read, and a catalog property of the same name
overrides a file:

- `core-site.xml`: `fs.defaultFS`, `hadoop.security.authentication`
  (`kerberos` turns Kerberos on for HDFS), `hadoop.rpc.protection`.
- `hdfs-site.xml`: `dfs.nameservices`, `dfs.ha.namenodes.*`,
  `dfs.namenode.rpc-address.*` (an `hdfs://nameservice1/...` location reaches
  whichever NameNode of the pair is active), `dfs.namenode.kerberos.principal`
  (`hdfs/_HOST@REALM`), `dfs.data.transfer.protection`,
  `dfs.encrypt.data.transfer`, `dfs.client.use.datanode.hostname`,
  `dfs.client.socket-timeout`.
- `hive-site.xml`: `hive.metastore.uris` (several are tried in order),
  `hive.metastore.sasl.enabled`, `hive.metastore.kerberos.principal`
  (`hive/_HOST@REALM`), `hive.metastore.warehouse.dir`.

In an encryption zone, a file's data key is decrypted by the KMS the NameNode
names (`hadoop.security.key.provider.path` on the cluster), over SPNEGO as
`HTTP/<kms host>` with the same login; an HTTPS KMS is trusted through the
system's CA store (`SSL_CERT_FILE` names another). Refused by name, rather
than ignored: `hive.metastore.use.SSL=true`, a `hive.metastore.transport.mode`
other than `binary`, a `hadoop.security.authentication` other than `simple`
or `kerberos`, and a protection level other than `authentication`,
`integrity` or `privacy`. A login the KDC refuses says why: a keytab whose key
is not the principal's current one, or a principal the KDC does not know.

`artio-extract kafka` reads the `client.properties` a CDP Kafka client has:

```
security.protocol=SASL_SSL
sasl.mechanism=GSSAPI
sasl.kerberos.service.name=kafka
sasl.jaas.config=com.sun.security.auth.module.Krb5LoginModule required \
    useKeyTab=true storeKey=true keyTab="/etc/security/keytabs/artio.keytab" \
    principal="artio@EXAMPLE.COM";
ssl.truststore.type=PEM
ssl.truststore.location=/etc/security/certs/ca.pem
```

with the realm's `krb5.conf` from `$KRB5_CONFIG`, or `/etc/krb5.conf`.
TLS to a broker always verifies the certificate chain (against
`ssl.truststore.location`, or the system roots) and the broker's name.
`ssl.endpoint.identification.algorithm` set empty, Kafka's way of skipping
the name check, is refused. Brokers reached by IP address carry that address
in their certificates' subjectAltName; or `artio.ssl.server.name` names the
host the certificates carry, and that name is verified instead of the one
dialled.
`useTicketCache=true`, and a login module other than
`com.sun.security.auth.module.Krb5LoginModule`, are refused by name.

## Install

Go 1.26, and 1.26.3 or later for artio-load (`go` fetches the toolchain a
module names if the one installed is older).
artio-run, artio-load and artio-ship install on their own from their module
paths, with no checkout to make:

    go install github.com/xogtatech/artio-ingest/artio-run/cmd/artio-run@v1.8.3
    go install github.com/xogtatech/artio-ingest/artio-load/cmd/artio-load@v1.6.2
    go install github.com/xogtatech/artio-ingest/artio-ship/cmd/artio-ship@v1.6.0

From artio-extract v1.8.1 and artio-decode v1.3.3, those two install the same
way. They read Avro with the XogtaTech fork of hamba/avro
(`github.com/xogtatech/avro/v2`, artio-decode through mainframeconv and
avroguard), which has its own module path and is required like any module:

    go install github.com/xogtatech/artio-ingest/artio-extract/cmd/artio-extract@v1.8.4
    go install github.com/xogtatech/artio-ingest/artio-decode/cmd/artio-decode@v1.3.3

Each command is a Go module with a version of its own, tagged
`<module>/v<version>`, and moves only when that module changes: Artio Ingest
v1.10.6 ships artio-decode v1.3.3, artio-extract v1.8.4, artio-load v1.6.2,
artio-run v1.8.3, artio-ship v1.6.0, artio-secrets v1.6.0, artio-tokstage
v1.4.0, artio-dq v1.1.3, artio-obs v1.3.1, artio-catalog v1.1.1 and the
iceberg-go fork `third_party/iceberg-go/v0.8.0-artio.3`. Each release in
[CHANGELOG.md](CHANGELOG.md) lists the module versions it ships, and those
above are the current ones.

From a checkout, `sh docs/install.sh [prefix]` builds all of them and
`artio-etl` into `<prefix>/bin` (see [docs/INSTALL.md](docs/INSTALL.md)). To
see the authoring UI with a sample Postgres source and an Iceberg catalog,
from the directory holding this checkout:

    docker compose -f artio-ingest/deploy/quickstart/compose.yaml up --build

That stack authenticates nobody and keeps its credentials in the compose file:
it is for a look, not for data. The whole platform on one machine (every Artio
part together) is the [Artio](https://github.com/xogtatech/artio) repository's
demo.

The DB2 and ODBC source types need a native driver on the host that runs the
extract, which is deliberately not bundled: see
[docs/native-drivers.md](docs/native-drivers.md).

## Building and testing

Every module's path is where it lives
(`github.com/xogtatech/artio-ingest/<dir>`), and no `go.mod` has a `replace`. The commands require the libraries (and the iceberg-go fork in
`third_party/`) at tagged module versions (`artio-dq/v1.1.2` is
`github.com/xogtatech/artio-ingest/artio-dq@v1.1.2`; the fork is
`third_party/iceberg-go/v0.8.0-artio.3`), so a command builds against the
library as of its pin, not the working tree. To change a library and a
command together, work in a local `go.work` (`go work init ./artio-dq
./artio-extract`, ignored by git); to ship it, push and tag the library, then
`go get github.com/xogtatech/artio-ingest/artio-dq@<version>` in the
command's module. `ci/check.sh` says which pins are behind the tree.

```bash
ci/check.sh          # every Go module here: gofmt, vet, build, race-detected tests
ci/check-estate.sh   # every Artio repository beside this one, each with its own gate
```

`ci/check.sh` needs network access to the Go module proxy (the pinned
modules, and the toolchain `go.mod` names if the local Go is older); for an
air-gapped run, fill the module cache first and run it with `GOPROXY=off`.

There are 16 Go modules: ten under `artio-*`, the iceberg-go fork in
`third_party/`, and 5 test tools under `deploy/` (the platform demo and four
blogstack benchmarks). GitHub CI
(`.github/workflows/ci.yml`) runs the ten on every push (`go mod verify`,
gofmt, vet, govulncheck, race-detected tests, AIX and other cross-compiles for
`artio-ship`), plus the contract secret scan, `artio-ingest-api`'s pytest
suite and `artio-ingest-ui`'s build. `ci/check.sh` covers all 16. The nightly
adds the cross-language parity suite (`tests/xogtatech_flow_tests.py`), the
whole toolchain uncached, fuzz bursts, and the scale test at CI size
([`deploy/scale/ci/`](deploy/scale/ci/README.md)): an EBCDIC unload and a
Postgres table, a million rows and more, extracted, tokenised by Artio Custody
and Artio Keyring built from their release tags, loaded into an Iceberg lake
and read back, with row counts, reconciliation, token round trips and
protection asserted and a gate on a large rows/s regression. Its rates are a
shared CI runner's, not an estate's. `scale.yml` runs it by hand at a larger
size. The 234-pipeline engine matrix (`deploy/scale/run_matrix.py`) needs
thirteen source engines and stays a recorded run, not CI.
`tests/liverun_driver.py` is the live end-to-end driver against a real
database.

## Evidence (`deploy/`)

Not deployment manifests: the rigs that produced the evidence the docs cite.

| Path | What it is |
|---|---|
| `deploy/platform-demo/` | A retail-banking estate end to end on one machine and in three clouds: four sources, five protections, Artio Orchestra running every job, artio-etl aggregating. `README.md` holds the measured numbers and the findings, `GUIDE.md` the walk-through, `evidence/` the screenshots, manifests and bundles |
| `deploy/scale/` | The scale matrix: 18 tables in 13 source kinds, 234 pipelines authored through the platform; `artifacts/SCALE-REPORT.md`. `ci/` is the nightly CI-sized scale test |
| `deploy/blogstack/` | Protected ingestion of ten million rows against a real Artio Custody and Artio Keyring, cold and warm; `RESULTS.md`, and `CRYPTOBENCH.md` for the vault both ways |
| `deploy/testbed/` | The classification corpus and EBCDIC generators; `CLASSIFICATION-FINDINGS.md` |
| `deploy/uie2e/` | Browser to Iceberg end to end: sign-in through a run that creates the table |
| `deploy/vault/` | A HashiCorp Vault with a rotated secret; `verify.sh` runs a `vault:` contract through the rotation |
| `deploy/observability/` | Prometheus, Pushgateway, OpenTelemetry, Tempo and Grafana with the provisioned dashboard; `smoke.sh` |
| `deploy/marquez/` | An OpenLineage collector for reading emitted bundles back |

## More

- [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md): what runs with what, and
  the dependency floors.
- [docs/RUNBOOK.md](docs/RUNBOOK.md), [docs/AUTHORIZATION.md](docs/AUTHORIZATION.md):
  operating it, and who may change what.
- [docs/design-decisions.md](docs/design-decisions.md) and [docs/adr/](docs/adr/).
- [docs/adr/0004-the-reverse-path.md](docs/adr/0004-the-reverse-path.md): reading
  protected data back in the clear. Engines prove a workload identity, the
  vault checks a per-purpose grant, and every reveal is audited without values.
- `artio-secrets/README.md` for credential references and rotation;
  `deploy/observability/README.md` for logs, metrics and traces.
- [SECURITY.md](SECURITY.md): report a vulnerability to
  security@xogtatech.com.

## Licence

**Business Source License 1.1**, converting to Apache-2.0 four years after
each version's first public release. Anyone may read, modify and run it for
development, testing and evaluation. Production use is free for an
organization that, with its affiliates, has fewer than 50 employees and less
than US$50 million in annual gross revenue; any other production use needs a
commercial licence from Xogta Technologies Limited, and no use under the grant
may offer it to third parties as a hosted or managed service whose primary
value is its functionality. See [LICENSE](LICENSE).

One module is the exception and ships under the **Apache License 2.0**, with
its own `LICENSE` and `NOTICE`: `artio-decode`.
