# artio-extract

Raw extraction to Parquet with chain-of-custody manifests. Part of the
xogtatech data tooling family: mainframeconv (github.com/xogtatech/mainframeconv,
Apache-2.0) supplies the Parquet sink,
artio-dq the column rules and artio-tokstage the in-stream protection.

Mainframe parsing and decoding use
[`github.com/xogtatech/gomainframe`](https://github.com/XogtaTech/gomainframe),
published under Apache-2.0. `go.mod` has the version of each.

No transformations. Any processing happens on the source side; artio-extract
moves data and proves what it moved. The only things it does to a value on
the way through are the ones a contract declares: column aliases (`-rename`),
dropped columns (`-drop`), constant columns such as a business date (`-add`),
column-scoped DQ rules (`-dq`, evaluated in the stream) and tokenization
(`-tokenize`: fpe, vault-token, encrypt, pseudonymize, mask; see below).

## Modes

- **`artio-extract unload`**: the mainframe file path. Exactly one schema
  source: a DB2 UNLOAD LOAD control card (`-loadcard`, SYSPUNCH), a COBOL
  copybook (`-copybook`), or a positional `-layout` JSON for a flat file
  someone has positions for but no copybook. `-encoding ebcdic|ascii`
  (`-ascii-charset ascii|latin1|windows-1252`) and `-record-format
  fixed|rdw|bdw` are independent; the file's own descriptors are checked
  against the declared framing and a contradiction is refused unless
  `-skip-framing-check`. No database connection, no drivers, no
  entitlements: a static binary reading files. `-decode-workers N` decodes
  record ranges in parallel for fixed-length files; `-schema-only` prints
  the manifest schema without reading data.

- **`artio-extract sql`**: live-query path. `-driver` selects the engine:
  Postgres, MySQL/MariaDB, SQL Server, Oracle, Sybase ASE and SQLite are
  pure-Go drivers, always available. DB2 needs `go build -tags db2sql`
  (CGO + IBM clidriver) and any ODBC engine, Teradata foremost, needs
  `-driver odbc` with `go build -tags odbcsql` (CGO + system ODBC + the
  engine's ODBC driver); a default build refuses those two with a message
  saying which tag to rebuild with. See docs/native-drivers.md.

  Teradata, honestly: the vendor's Go driver is an abandoned Go plugin, so
  online access goes through ODBC. For bulk or decommissioning extraction
  the shop's FastExport/TPT export files decoded off-host through the
  artio-decode path are the right shape, and that decoder is not built yet.

  `-dsn` carries the connection string, and defaults to `${PARQ_DSN}` when
  `PARQ_DSN_FILE` is set. Each `${NAME}` in it is a secret reference, read as
  every Artio secret is: from the owner-only file `NAME_FILE` names (mode
  0400 or 0600; on Windows an access control list naming no other account),
  and from the plain variable `NAME` only under `-allow-env-secrets` or
  `ARTIO_ALLOW_ENV_SECRETS=1`, with a warning. Otherwise a plain `PARQ_DSN`
  is refused with an error naming `PARQ_DSN_FILE`. A password typed into
  `-dsn` itself is refused the same way, since a command line is readable by
  every user on the host; a DSN with no password (a SQLite path, a Postgres
  DSN with `passfile=`) is configuration and is taken as it is. `connect`
  hands a connector the same `PARQ_DSN`, read the same way. Credentials are
  masked before the DSN enters the manifest. Which DSN format a string is in is settled by the
  driver it will be handed to and confirmed by that driver's own parser —
  never inferred from the characters in the string, because those include the
  password. A DSN the parser will not take is one whose password cannot be
  located, so the manifest records that it was withheld rather than a
  partially masked version of it. Exactly one of `-query` or `-from-table`.
  `-schema-only`, `-sample N`, `-list-tables` and `-describe-keys` serve the
  authoring UI and read no data.

  `-describe-keys [-schema S] [-from-table T]` prints, for every table
  `-list-tables` would return (views excluded), what the catalog declares
  about its identity, so the authoring API can propose a primary key and a
  delta column without opening a connection of its own:

  ```
  {"dialect":"oracle","tables":[{"schema":"KYC","name":"CUSTOMER_PROFILE",
    "qualified":"KYC.CUSTOMER_PROFILE","primary_key":["CUSTOMER_ID"],
    "unique":[["EMAIL"]],"identity":[],"rowversion":[],"not_null":["CUSTOMER_ID"]}]}
  ```

  Key columns are in key position order; each unique constraint or unique
  index other than the primary key is listed separately, deduplicated by
  column set; partial and expression indexes are left out because they do
  not make the columns unique. `identity` is identity / auto-increment /
  `nextval` serial columns (and SQLite's INTEGER PRIMARY KEY rowid alias);
  `rowversion` is SQL Server only. Every list is `[]`, never null. `-schema`
  and the table match case-insensitively on Oracle and DB2. Supported on
  postgres, mysql/mariadb, sqlserver, oracle, db2 and sqlite; anything else
  exits 1 with `describe-keys is not supported for <dialect>`.

  **Credential rotation**: when artio-run resolves the contract's `dsn_ref`
  it hands the value over as `PARQ_DSN_FILE` and, if the secrets backend
  still holds the version before the last rotation, `PARQ_DSN_PREVIOUS_FILE`
  (each a file only the run's user can read, removed when the step ends). An
  authentication failure on the current credential (and only that; a
  refused connection is not a rotation) is retried once with the previous
  one.

- **`artio-extract sql -bulk`**: the same read through Postgres'
  `COPY (query) TO STDOUT (FORMAT binary)`, streamed through the protocol
  connection and decoded by the ordinary read's own type mapping, so the
  Parquet is byte-identical to a read without `-bulk`, for every column type
  (types the driver reads as text — numeric, interval, arrays, json and the
  rest — are rendered by the server's output function inside the COPY).
  Same query, same rows, same stages, same manifest, fewer conversions on
  the wire. Postgres only; other
  drivers refuse the flag rather than silently ignoring it. Exclusive with
  `-parallel`: one COPY is a single consistent view, and a parallel read is
  one query per range.

  This was a `snapshot` subcommand, which made an extraction technique look
  like a concept. It is not one: the contract has no snapshot, a full load
  is `load.mode: append` with no watermark column, and nothing in the API
  or the UI could author it. The SQL Server CETAS path went with it: the
  engine exported Parquet to object storage itself, so the platform never
  saw a row and could not tokenize it, check it, or digest it.

- **`artio-extract files`**: a CSV, JSONL, Avro or Parquet file
  (`-data`, format detected from the extension or forced with `-format`).
  CSV takes `-delimiter` and `-no-header`; an already-Parquet source is
  copied through unchanged and digested.

  `-table` names the dataset, and the dataset scopes the protection: an
  `fpe` or `pseudonymize` column below `tweak_scope: shared` takes its tweak
  from it, and an `encrypt` column's dataset is what Artio Keyring records
  for erasure. With such a column in `-tokenize`, `-table` is required. It
  used to default to `-data` as typed, so `./a.csv`, `a.csv`, `/abs/a.csv`
  and `C:\x\a.csv` gave four sets of tokens for one file and key. With
  `-table` given the tokens do not depend on the path, its spelling or the
  operating system. To keep producing the tokens of a run made without
  `-table`, pass `-table` with `-data` exactly as that run spelled it. Mask,
  `vault-token` and shared-scope columns do not use the dataset and do not
  need `-table`; without one the manifest's label is still the path.
  artio-run always passes the contract's name.

- **`artio-extract kafka`**: a bounded window of a topic (`-brokers`,
  `-topic`). The end offset of every partition is taken at start and the
  run stops there, so a run is repeatable and the next one, given
  `-since-manifest`, continues from the recorded offsets. Columns come from
  the contract (`-columns`): a topic cannot be re-read to discover them.
  `-emit json` prints up to `-max-messages` decoded messages for whoever is
  authoring the contract. A secured cluster is reached with the Java
  `client.properties` its clients already have (`-kafka-properties`): TLS,
  and SASL GSSAPI (Kerberos, from a keytab), PLAIN or SCRAM; see the root
  README's *Supported platforms*.

- **`artio-extract verify`**: re-checks a manifest: every output/part
  digest and size, the manifest's own self hash (over the file's bytes, so a
  manifest of any version verifies and an added field does not), and with
  `-prev-manifest` the chain link to the previous manifest. `verify -chain`
  checks a whole sequence: `verify -chain <state>/<contract>` for every run
  artio-run keeps for a contract, or `verify -chain <oldest> <next> ...` for
  manifests named one by one. It checks the manifests and their links, not
  the data files, which may have been loaded and removed since. Exit 0 when
  every link holds, 1 when one does not or the chain records a break. The
  audit half of chain-of-custody.

- **`artio-extract resync`**: pushes the shards a run had to hold locally
  (unload's `-spill-dir`) because the destination was unreachable; works from the
  manifest's `pending_sync` list, with `-dry-run` and `-keep-local`.
  Delivery is repeatable and needs no source system, so retrying it never
  means re-reading a mainframe.

  **Type fidelity** is raw-extract conservative: integers/floats map to
  their Arrow types; DECIMAL/DECFLOAT and DATE/TIME/TIMESTAMP land as exact
  strings (no rounding, no timezone reinterpretation); BLOB as binary.
  Passwords never come from the command line and never enter the manifest.

  **Incremental extraction** (`-watermark-column COL`, then
  `-since-manifest prev.manifest.json` on the next run): the tool pins
  MAX(COL) *before* extracting, bounds the run at `COL <= max`, and
  records the watermark in the manifest; the next run reads it back as an
  exclusive lower bound. Rows arriving mid-run land in the next window:
  clean at-most-once window semantics per run, no tool-side state beyond
  the manifest. COL must be monotonic and non-NULL.

  A column that holds instants is bounded by the instant, whatever zone the
  host, the session or the value is in. MySQL's `TIMESTAMP` is the exception:
  the server shows and compares it in the session's zone. Where that zone
  repeats an hour in autumn, a window never ends inside the hour: rows written
  in it wait for the first run after it is over.

  **Parallel reads** (`-parallel N -partition-column COL`): N workers, each
  on its own connection, each writing `<name>-part-NNNNN.parquet` under
  `-out`, a directory in this mode whose name is `<name>`: a mirror or a
  transfer puts the parts of several extracts side by side. The split is chosen from what the column looks
  like, or forced with `-split-strategy`: `range` (equal-width bounds, for
  a dense numeric key), `ntile` (percentile bounds, for a skewed one) or
  `pagination` (row-number windows, for a key that is not numeric at all,
  such as a time, and that no two rows share).
  Bounds are computed once, up front; no per-partition query carries a
  window function. Rows with a NULL partition key are captured by part 0;
  the last range is inclusive. The manifest records every part's sha256,
  row count, and the exact partition query, plus a combined digest pinning
  the set.

  Windows over a key with repeated or NULL values would lose rows, because
  each window is a query of its own and orders equal keys as it likes. The
  read is then done in one part, with a warning, or by `range` when the key
  is numeric.

  Caveat (inherent to parallel JDBC everywhere): N workers are N
  independent transactions, no single consistent snapshot. Extract from
  quiesced sources or partition on an immutable key when exactness
  matters.

  COL is placed in the query as an identifier, and it is quoted when the
  dialect would otherwise fold it to another case: a Postgres column
  created as `"CUSTOMER_ID"` is addressed as `"CUSTOMER_ID"`, while
  `customer_id` there, and `CUSTOMER_ID` on Oracle, go in bare as they
  always have. Without that, every table generated from an upper-case
  source schema refused a parallel read with `column "customer_id" does
  not exist`. The same applies to `-watermark-column` and
  `-since-watermark-column`. The name is still checked before it is used:
  letters, digits, underscores and the qualifying dot, so quoting is about
  case rather than about safety.

  What it is worth, measured on 5,000,000 rows of a 50-column customer
  profile out of Postgres, on twelve cores:

  | readers | wall |
  |---:|---:|
  | 1 | 27.4 s |
  | 4 | 15.4 s |
  | 8 | 11.4 s |

  The source is what paces this: that Postgres takes 24.5 s to produce the
  same rows to `/dev/null`, so what the readers divide is the server's work
  rather than this tool's.

  **Shards and destinations**, on every extractor: `-shard-bytes` rolls to
  a new output at about that size (the memory budget on the source system;
  default 128 MB for sql/files/kafka, one file for unload). `-out` may be a
  local path or an `s3://`, `gs://`, `azblob://` or `abfss://` (`wasbs://`)
  URL, in which case each
  completed shard leaves the machine as soon as it is written; `-mirror`
  (repeatable; unload, sql and kafka) writes every shard to further
  locations in the same pass.
  S3 endpoint, region and credentials come from `ARTIO_S3_PROPS`, the same
  properties the loader uses, so a MinIO mirror needs no invented region.
  ADLS credentials come from `ARTIO_ADLS_PROPS` in the same form (k=v pairs
  or a JSON object) with the loader's `adls.*` names: a shared key, a SAS
  token or a connection string; absent, the `AZURE_*` service principal or
  workload identity the SDK finds on its own applies.

  ```
  # the DSN, password included, in a file only the service user can read
  export PARQ_DSN_FILE=/run/secrets/locdb-dsn
  artio-extract sql -driver postgres \
    -from-table public.customer -out customer.parquet \
    -watermark-column updated_at -prev-manifest previous.manifest.json
  ```

## Connectors and what they are trusted with

`connect` reads a source through a connector written against
[artio-connect](https://github.com/xogtatech/artio-connect): compiled in
(`connectors.go`), or installed as an executable named
`artio-connector-<name>` in the connectors directory (`ARTIO_CONNECTORS_DIR`,
by default `~/.artio/connectors`). `connect -kinds` lists both.

An installed connector is run as a child process and is handed the source's
credential on its standard input, with a minimal environment of its own (not
artio-extract's). What artio-connect enforces beyond that
([design](https://github.com/xogtatech/artio-connect/blob/main/docs/design/connector-trust.md)):

| | Linux | macOS, Windows |
|---|---|---|
| Signatures, when `ARTIO_CONNECTORS_TRUSTED_KEYS` is set | enforced | enforced |
| Digest re-checked before every run | yes; the checked file is the one executed | yes; checked, then run by path |
| Filesystem limited (Landlock) | yes, kernel 5.13+ | **no** |
| TCP connect limited to a signed manifest's ports | yes, kernel 6.7+ | **no** |
| seccomp deny-list, `no_new_privs`, no core dumps | yes (amd64, arm64) | **no** |

**Signatures.** Set `ARTIO_CONNECTORS_TRUSTED_KEYS` to a file of trusted
public keys (or a directory of `*.pub` files). Then every `artio-connector-*`
in the directory needs a valid `artio-connector-<name>.sig` from one of those
keys, covering its name and SHA-256. Otherwise no connector is loaded and
every `connect` command fails naming the refused one, which is never run.
Sign your own builds with artio-connect's `artio-connect-sign`
(`keygen`, `sign`, `verify`). Without the variable nothing is checked, as
before, and artio-extract warns once per run.

**Sandbox (Linux).** On by default. A connector can read only its own
directory, system libraries and the name-resolution, certificate and
time-zone files, and can write only to a private temporary directory
(its `HOME` and `TMPDIR`). It cannot read other processes' `/proc` entries
(artio-extract's environment among them). It cannot `ptrace`, mount,
create namespaces or load kernel code. If its signed manifest lists TCP
ports, it can connect only to those. Each run logs one line per connector
saying what was applied.
- `ARTIO_CONNECTORS_SANDBOX_READ=/path/ca.pem:/other` grants more
  read-only paths, such as a TLS CA file a connector's options name.
- `ARTIO_CONNECTORS_SANDBOX=strict` refuses to run a connector the kernel
  cannot fully sandbox. It needs Linux 6.12 or later (Landlock ABI 6) with
  seccomp (RHEL 10, Debian 13, Ubuntu 24.04.3 HWE and later), and on an
  older kernel names each missing right. Before Linux 7.1 it takes away Unix
  sockets with seccomp, because Landlock cannot limit them by path there.
- `ARTIO_CONNECTORS_SANDBOX=strict-degraded` (artio-connect v1.6.0+) is an
  operator's explicit choice for an older kernel, never chosen for you. It
  applies every Landlock right the kernel has, and seccomp stands in where it
  can: `truncate(2)`, signals to other processes, and Unix sockets. Device
  ioctls before 6.10 stay open. The first connector load logs one warning
  that names the kernel's Landlock ABI and only the rights it leaves
  unenforced or to seccomp (none from Linux 7.1, and no warning), and the
  manifest records
  it (`source.sandbox`). Set it explicitly on Ubuntu 22.04 (where a
  `tcp-ports` manifest is refused), on Ubuntu 24.04 before the 24.04.3 HWE
  kernel, on Debian 12, and on RHEL 9.6 or later when its Landlock backport
  is below ABI 6. RHEL 8 and RHEL 9.0 to 9.5 have no Landlock: there both
  `strict` and `strict-degraded` refuse, and only `on` runs a connector
  (seccomp and `no_new_privs`, no filesystem limits). artio-connect's README
  lists which level each distribution can run.
- `=off` turns the sandbox off.

What is **not** enforced:
- Network limits are by TCP port, never by host. UDP is not limited.
  An unsigned connector's network is not limited at all, by design, and
  the log line says so.
- Outside strict mode, older kernels leave more open, and the log line names
  each gap. Before Linux 6.2, files can be truncated. Before 6.12, any
  process of the account can be signalled and abstract Unix sockets can be
  reached. Before 7.1, any Unix socket the account can reach by path (such
  as Docker's) can be reached.
- The seccomp filter is a deny-list, not a full sandbox.
- There are no memory or CPU limits.
- On macOS and Windows there is no sandbox at all.

So keep the connectors directory owned by, and writable only by, the
account that runs the platform. Don't run artio-extract as an account in
the `docker` group.

**Production settings.** Every binary archive ships
`etc/artio-production.env` (from `release/etc/artio-production.env`), an
environment file that sets `ARTIO_CONNECTORS_TRUSTED_KEYS` (signatures
required) and `ARTIO_CONNECTORS_SANDBOX=strict`, with the connectors
directory under `/opt/artio`. Load it as the environment of every host that
runs artio-extract or artio-run, e.g. `EnvironmentFile=` in a systemd unit,
and put your connector signing keys at the path it names. Both settings are
what production runs with: without trusted keys an installed connector is
trusted as the platform binary is, and without `strict` a kernel that cannot
apply part of the sandbox runs the connector with what it can. The defaults
stay as they are for development and for the demo; a test
(`production_env_test.go`) loads the shipped file and checks that it
requires signatures, refuses an unsigned connector without running it, and
selects the strict sandbox. On macOS and Windows `strict` refuses every
installed connector, as there is no sandbox there; run production on Linux.
`strict` needs Linux 6.12 or later. On an older kernel, replace it with
`ARTIO_CONNECTORS_SANDBOX=strict-degraded`, which the file carries as a
commented example. It is never the default.

`ARTIO_CONNECTORS_ALLOW` still works, independently of signatures. It names
a file in `sha256sum`'s format, one `<sha256>  <absolute path>` line per
executable:

    sha256sum ~/.artio/connectors/artio-connector-* > /etc/artio/connectors.sha256
    export ARTIO_CONNECTORS_ALLOW=/etc/artio/connectors.sha256

With it set, every `artio-connector-*` candidate in the directory must be
listed under its own path with the SHA-256 of its current contents. If any
is not, no connector is loaded and every `connect` command fails naming the
refused ones. The check runs before anything in the directory is executed,
so an unlisted file is never run, not even to ask what it provides. It is
a check at load only.

### Connector contract v2

`connect -contract=v2` reads through artio-connect's contract v2
(`connectv2`, artio-connect v1.6.2), which is stable under artio-connect's
`STABILITY.md` from v1.5.0, process protocol 2 included. The default is
`-contract=v1`, and a contract asks for v2 with `source.contract: v2`.

v2 changes how rows are fetched, not what lands. Each typed value is turned
back into its v1 text form (`connectv2.FormatText`, the same function
artio-connect's v1 adapter uses), and the rows reach the data quality,
tokenization and write stages in the same order as under v1. The tests check
that v1 and v2 write byte-identical Parquet (same shard digest, row count,
fields and fingerprint) for artio-connect's reference connector, in process
and as an installed executable over protocol 2, read as one split or four,
with format-preserving encryption, masking, renames and an added column.

What the host uses, when the connector declares it:

- **Projection.** The columns `-drop` names are not requested. They stay in
  the file as all-NULL columns, so the manifest's fields and the contract
  fingerprint are the same as under v1 (artio-load skips them either way).
  With `-drop` the file therefore differs from v1's in those columns only.
- **Filters.** The watermark's lower bound is sent as a filter. The
  connector reports which parts it applied; the host evaluates the rest
  (`connectv2.Prepare`), so the rows are the same whatever it pushed down.
- **Partitions.** The plan's splits are opened ahead and read into bounded
  buffers, up to `-transform-workers` at a time, and landed in plan order:
  one split's start-up and the source's latency overlap the split being
  written. Splits share the run's tokenization budget; they do not add to it.
  This has not yet been measured against the v1 path.
- **Watermark.** `-watermark-column COL` records the largest value read in
  the manifest. `-since-manifest`, or `-since-watermark-column` with
  `-since-watermark-value`, sends `COL > value` next time, as the sql path
  does (`extract.watermark_column` in a contract with `source.contract: v2`).
  The column must never be NULL; a NULL fails the run. Unlike the sql path
  there is no upper bound taken before the read, so the source must not add
  rows at or below a value already read.
- **Resume tokens are not used.** A restarted run reads again from the
  start.
- **Read consistency.** The manifest's `source.consistency` says which state
  of the source the landed rows represent across every split: `snapshot`,
  with the snapshot's ID in `source.snapshot` (one point-in-time view, e.g. a
  MongoDB cluster time), or `best_effort` (each split as the source was when
  it was read; every v1 read). `-consistency snapshot` requires a snapshot:
  a connector that does not declare snapshot reads, or a v1 read, is refused
  before anything is read, and no file or manifest is written.
- **Transport.** The manifest's `source.transport` is how the connector
  reached the source, as it reports it on its plan: `tls-verified`,
  `tls-unverified`, `plaintext`, or a weaker TLS variant
  (`tls-verified-revocation-unchecked`,
  `tls-verified-ocsp-endpoints-not-contacted`), with
  `source.transport_settings` naming the connector settings that chose it
  (`options.tls_skip_verify`) and `source.transport_note` the connector's
  sentence about it. The source is the customer's system, so a weaker
  transport is allowed, and recorded here as well as warned in the run's
  log. A connector that reports none, and every v1 read, records
  `unreported`, never a verified transport. artio-hana (compiled in) and
  artio-connector-mongodb (installed, over protocol 2) report it from
  artio-hana v0.3.0 and artio-connector-mongodb v0.5.0.
- **Sandbox.** For an installed connector, `source.sandbox` records what
  confined its process on the run, as artio-connect decided at load
  (`process.SandboxReport`). It holds `mode` (`on`, `strict`,
  `strict-degraded` or `off`), `os`, the kernel's `landlock_abi`, `seccomp`,
  `not_enforced` (each restriction this kernel did not enforce, and what it
  leaves open), `substituted` (each Landlock right seccomp stood in for) and
  the logged `note`. A compiled-in connector runs inside artio-extract and
  records none.

A connector with no v2 side of its own, compiled in or installed, is read
through v1 under `-contract=v2`, and the command says so on stderr. An
incremental read of one is refused. `-sample`, `-schema-only`, `-list-tables`
and `-describe-keys` read through v1 either way. `connect -kinds` shows a v2
connector's declared capabilities under `"v2"`.

An installed connector read through v2 uses process protocol 2, which
artio-connect negotiates per executable. The allow-list check and the
credential, which reaches the connector on its standard input, work exactly
as under v1.

## Tokenization in the stream

`-tokenize` takes the contract's tokenization columns as JSON and applies
them to each batch before it is written (each secret below as its `_FILE`
form, `ARTIO_FPE_KEY_FILE` and so on; the plain variable only under
`-allow-env-secrets`). `fpe` needs `ARTIO_FPE_KEY` or a
keyring (`ARTIO_KEYRING_URI`, `ARTIO_KEYRING_AUTH`); `vault-token` calls
artio-custody at `ARTIO_VAULT_URI` (`ARTIO_VAULT_AUTH`, `ARTIO_VAULT_PATH`)
and fails closed when the vault is unreachable. Budgets are flags, because
this job runs on somebody's database host: `-tokenize-workers` (CPU),
`-custody-concurrency` and `-keyring-concurrency` (requests in flight to
each service, budgeted separately because they are different services),
`-vault-window` (values per request, which is one vault transaction), and
`-batch-rows` on unload for how much work one round trip carries.

## Every run emits a manifest

`<output>.manifest.json` (or `-manifest`) records: mode and tool version,
source identity (masked DSN, driver, query, or data file and schema-source
digests), a `-description` for lineage, output checksum (sha256), byte size
and row count, per-part entries for sharded or parallel output with a
combined digest, mirror locations and any `pending_sync` shards, the schema
with a canonical fingerprint, the watermark, DQ verdicts, tokenization
counts (values tokenized, empty, minted, looked up), run timestamps, and
`chain`: the manifest's own hash (`self_sha256`) and, when it was given one,
the SHA-256 of the previous manifest's file (`prev_manifest_sha256`), so an
edit to a manifest that a later one links to shows. Used on its own,
artio-extract links only to what `-prev-manifest` names, and links nothing
without it. artio-run passes it on every run, with `-run-chain`, which also
records `status` (`first`, `linked` or `break`), `prev_run` and a break's
`break_reason`; what that chain covers and does not is in
[artio-run's README](../artio-run/README.md#the-manifest-chain).
`artio-extract resync` rewrites a manifest's `pending_sync` list and not its
hash, so a manifest it has updated no longer verifies; artio-run does not use
`-spill-dir` and never leaves one to resync.

## Example

```
artio-extract unload \
  -loadcard CUSTOMER.ctl \
  -data CUSTOMER.dat \
  -out customer.parquet \
  -code-page cp037 \
  -table CUSTOMER \
  -prev-manifest orders.parquet.manifest.json
```
