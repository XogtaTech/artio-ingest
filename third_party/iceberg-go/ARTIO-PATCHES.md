# iceberg-go v0.8.0, with four patches and two additions

`github.com/apache/iceberg-go` at v0.8.0 (2026-11-27), source only (its tests
and test data are not copied; `io/hdfs/hdfs_test.go` is the fork's own).
Rebased from the v0.7.0 fork on 2026-12-13, which dropped the one cherry-pick
that fork carried (v0.8.0 has it). The modules that write Iceberg (artio-load
here, and artio-etl) require this copy by its own module path,
`github.com/xogtatech/artio-ingest/third_party/iceberg-go`, at a pseudo-version;
no `replace` directive is involved. go.mod needs Go 1.26.3.
[PATCHES.md](PATCHES.md) is the one-table summary, with upstream's status for
each change.

## Moving the users from v0.7.0 to v0.8.0

v0.8.0 renamed or re-shaped several calls the users make, without changing
what they do:

- `Transaction.AddFiles` is `AddDataFilesByPath`, and the `[]string` form of
  `ReplaceDataFiles` is `ReplaceDataFilesByPath` (`ReplaceDataFiles` now takes
  `iceberg.DataFile`s).
- Every FileIO method (`Open`, `Create`, `Remove`, `ReadFile`, `WriteFile`,
  `WalkDir`, ...) and `Snapshot.Manifests` / `ManifestFile.Entries` take a
  `context.Context` first. v0.7.0's gocloud FileIO used the context it was
  loaded with; the users pass that same context, so writes and best-effort
  cleanup are bound as they were.
- `Metadata.Version()` is `FormatVersion()`, `SnapshotRef.SnapshotRefType` is
  `Type`, `ManifestEntry.SequenceNum()` is `DataSequenceNumber()`,
  `iceberg.DecimalTypeOf` returns an error (`MustDecimalTypeOf` panics), and
  `LocationProvider.NewDataLocation` takes a partition path (empty for the
  unpartitioned tables artio-etl writes directly).

## Dropped: the cherry-pick of upstream 1df76d8

Upstream commit 1df76d8 (2026-10-15, "fix(table): apply existing deletes when
cow rewrites a data file (#2046)") was cherry-picked onto v0.7.0 by hand: a
copy-on-write delete/overwrite read the file it rewrote without its
positional/equality deletes, so rows an earlier merge-on-read commit had
removed came back. v0.8.0 carries the fix (in `table/transaction_delete.go`,
where upstream's refactor 7ed6b98 moved the code), so nothing of it is the
fork's any more.

## 1. A name mapping a catalog will not accept (`table/transaction.go`, `table/transaction_delete.go`)

A transaction writes the table property `schema.name-mapping.default`
whenever the table has none. Unity Catalog forbids that key outright: it
refuses any request carrying it, on table creation and on commit alike, so an
append is impossible while the write is unconditional. The property exists
for files that carry no Iceberg field ids; on Unity the files must carry them
anyway, which is what the loader stamps before it pushes, so the mapping is
redundant there.

v0.8.0 went part of the way: `WithoutAutoNameMapping()` is a `WriteOption`
that skips the write, and its documentation names Unity Catalog as the reason.
But only the methods that take a `WriteOption` honour it: `AddDataFiles`,
`ReplaceDataFiles`, `ReplaceFiles` and dynamic partition overwrite. The ones
both users call are left out: `AddDataFilesByPath` (whose options are
`AddDataFilesByPathOption`s, with no such option), `ReplaceDataFilesByPath`
(no options at all), and `Delete`, whose two copy-on-write paths write the
key inline rather than through `ensureNameMapping`.

`table.SuppressDefaultNameMapping`, a package variable, stops it on every
path: `ensureNameMapping` returns at once when it is set, and the two inline
writes in `transaction_delete.go` check it. The loader sets it when the
catalog provider is `unity`, and artio-etl when a catalog's kind is `unity`;
nothing else changes for any other catalog.

The v0.7.0 fork put the check at five inline call sites; v0.8.0 routes the
write through `ensureNameMapping` everywhere but `Delete`, so the patch is
three checks now and covers dynamic partition overwrite and `ReplaceFiles`
as well.

## 2. An HDFS FileIO (`io/hdfs/`, new)

Upstream registers `file` and, through `io/gocloud`, the object stores:
`s3`, `s3a`, `s3n`, `oss`, `gs`, `abfs`, `abfss`, `wasb`, `wasbs`. There is no
`hdfs`, so a table whose location begins `hdfs://` cannot be read or written
at all — `inferFileIOFromScheme` fails before any catalog call is made.

That is only a gap once the Hive catalog is in play. Every other catalog this
engine speaks is a cloud service whose warehouse is an object store, but a
Hive Metastore is usually a Hive Metastore *on HDFS*, and a bank running one
is the case the kind exists for. Supporting the catalog and not its storage
would be support in name only.

`io/hdfs` implements `IO`, `ReadFileIO`, `WriteFileIO` and `ListableIO` over
artio-dr's fork of colinmarc/hdfs v2.12.0
(`github.com/xogtatech/artio-dr/third_party/hdfs`, MIT, required at its
tagged version `v0.12.0-artio.1`; see that directory's `PATCHES.md`), and registers the `hdfs` scheme from an
`init`. Import it for the side effect, as `io/gocloud` is imported:

    import _ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/io/hdfs"

Five things in it are worth knowing.

**Clients are cached for the life of the process**, keyed by user and
namenode. A connection per file would be untenable — a scan opens every data
file in the table — and the `IO` interface has no Close to hang a lifetime on.
Hadoop's own `FileSystem.get` caches for the same reason.

**Create truncates.** HDFS refuses an existing path where every other FileIO
here overwrites, so an existing file is removed first and the parent
directories are created, matching `LocalFS`.

**The context is not used for I/O.** v0.8.0 gives every FileIO method a
context; the HDFS client takes none, so it bounds nothing but `WalkDir`,
which stops between entries once the context is canceled. The local FileIO
ignores it the same way.

**Paths are accepted in both forms.** A full `hdfs://nn:8020/a/b` from table
metadata and a bare `/a/b` from a caller that already trimmed one both reach
the same file. Getting this wrong is silent rather than loud: a namenode asked
for a path beginning `hdfs:` treats it as a relative name under the user's
home directory.

**Reads are serialised per file.** The client's `ReadAt` is a seek and a
read on one shared block reader, and a Parquet reader calls `ReadAt` from a
goroutine per column. Unguarded, two columns closed each other's block
reader mid-read: a copy-on-write upsert reading the file it rewrites crashed.
Each open file's calls take a mutex.

Kerberos, HA nameservices and encryption zones are section 4.

## 3. The config response's capability list (`catalog/rest/rest.go`)

`/v1/config` returns an `endpoints` array in the spec's `METHOD /path` form,
and the client keeps nothing of it a caller can read. The list is how a
REST catalog states what it can do: Microsoft Fabric's OneLake returns six
entries, all `GET` or `HEAD`, because its Iceberg view is generated from
Delta tables and it accepts no metadata write at all.

v0.8.0 (like v0.7.0) parses the list into a private `endpointSet` for its
own capability negotiation (substituting a default set when the list is
absent), but exposes nothing, and the set cannot tell "said nothing" from
"said the defaults". The patch keeps the raw list (`rawEndpoints`, set where
the config response is read) and `Catalog.Endpoints()` returns it.
artio-etl uses it to refuse a catalog declared writable that publishes only
read endpoints, at the point the catalog is opened rather than at the first
commit — after a run has done its reads, its joins and its whole transform.

The field is optional, so `nil` means the catalog said nothing, not that it
supports nothing. Anything reading this has to keep the two apart; the
accessor's documentation says so, and the tests on the artio-etl side cover
absence, an empty list and an unparseable one.

## 4. Kerberos for the Hive catalog and the HDFS FileIO (`internal/hadoopsec/`, new; `catalog/hive/client.go`, `catalog/hive/hive.go`, `catalog/hive/options.go`; `io/hdfs/`)

Upstream's Hive catalog connects with gohive's `NOSASL` transport, and its
only Kerberos path is gohive's, which binds MIT libgssapi through cgo. A
Cloudera cluster is kerberised as a rule, so neither the catalog nor the HDFS
FileIO could reach one.

`internal/hadoopsec` reads what a cluster administrator hands a client, from
catalog properties: `hadoop.conf-dir` (the directory with `core-site.xml`,
`hdfs-site.xml` and `hive-site.xml`), `kerberos.principal`,
`kerberos.keytab` and `kerberos.krb5-conf` (default `$KRB5_CONFIG`, then
`/etc/krb5.conf`). Of the XML files it keeps only the settings the two
clients use (listed in its package documentation), and a property of the
same name overrides a file. It refuses by name what neither client can
honour: TLS or HTTP transport to the metastore, an authentication method
other than simple or kerberos, an unknown protection level, a SASL metastore
without its principal. One gokrb5 login per principal and keytab is cached
for the process and shared by the metastore, the NameNodes and the KMS; a
login the KDC refuses is reported as what to fix (a wrong or stale keytab, an
unknown principal, a keytab without the principal's key).

- **The Hive catalog.** With `hive.metastore.sasl.enabled`, the connection
  (and the lock-renewal connection) is Kerberos SASL through
  `github.com/xogtatech/thriftsasl` (pure Go) to
  `hive.metastore.kerberos.principal`, at the levels `hadoop.rpc.protection`
  allows. `uri` may list several metastores, comma-separated, as
  `hive.metastore.uris` does; each is tried in order. Without a `uri`
  property, `hive.metastore.uris` is used, and without `warehouse`,
  `hive.metastore.warehouse.dir`, as Java's HiveCatalog does.
- **The HDFS FileIO.** `hadoop.security.authentication=kerberos` logs in;
  `dfs.namenode.kerberos.principal`, `dfs.data.transfer.protection` and the
  rest of `hdfs-site.xml` go to the client through its
  `ClientOptionsFromConf`. An authority that is a nameservice in
  `dfs.nameservices` reaches its NameNodes (an HA pair fails over to the
  active one); an empty authority, `fs.defaultFS`. In an encryption zone the
  client's own KMS path decrypts each file's data key, at the KMS the
  NameNode names, over SPNEGO with the same login.

Verified by `tests/kerberos-cdp` in CI (Hadoop 3.1.4 and 3.4.2, Hive 3.1.3, Java
17, `privacy` protection, an HA nameservice with the standby listed first,
the warehouse an encryption zone) and by `internal/hadoopsec`'s unit tests.

## 5. A settable proxy for the REST catalog's own transports (`catalog/rest/proxy.go`, new; `catalog/rest/rest.go`)

The REST catalog builds its transport (and, with `WithOAuthTLSConfig`, its
token transport) with `Proxy: http.ProxyFromEnvironment`. A catalog loaded
by properties (`catalog.Load`, which is how artio-load opens one) cannot be
given a transport, so it could not follow Artio's proxy rule
(artio-ingest `docs/PROXY.md`): loopback, link-local and metadata addresses
and the in-cluster Kubernetes API always direct, a malformed variable
refused, a proxy in use announced and recorded. `rest.SetProxy` sets the
proxy function those two transports use (nil restores the default); a
program calls it once at startup. A transport given with
`WithCustomTransport` or `WithTransportFactory` is the caller's and is not
touched. Redirects were already same-origin only (`sameOriginRedirectsOnly`).

## 6. What the server's `/v1/config` may change (`catalog/rest/server_config.go`, new; `catalog/rest/rest.go`)

`fetchConfig` merges the config response's `defaults` and `overrides` into
the client's properties (defaults < client < overrides), and upstream lets
them set anything. A server, or anyone answering for it, could move
`oauth2-server-uri` (or its `rest.authorization-url` alias) to a plain-http
host of its choosing, and the next token request carried the client's
`credential` there; or set `rest.tls.skip-verify` true, so the catalog's
certificate stopped being verified without the operator having written it.
The credential and the trust decision are the client's. After the alias is
collapsed in each layer, `checkServerConfig` refuses, with
`ErrServerConfigRefused` naming the layer, the key and both values:

- `rest.tls.skip-verify` true in either layer (any other value is dropped,
  so the operator's setting is the only one);
- `oauth2-server-uri` on a different scheme, host or port than the token
  endpoint the operator configured, or than the catalog's uri when none
  was (a different path on the same origin is accepted);
- `uri` on a different scheme, host or port than the operator's.

The test (`server_config_test.go`) stands up a second server as the token
endpoint an override names and checks that the credential never reaches it.

## Patches dropped at earlier rebases

- **At v0.8.0:** the cherry-pick of 1df76d8, above.
- **At v0.7.0:** truncation of strings by code point (`transforms.go`;
  v0.7.0's `truncateString` does it), and a Hive namespace's default location
  (`catalog/hive/hive.go`; v0.7.0's `CreateNamespace` defaults `LocationUri`
  to `<warehouse>/<db>.db`; with no warehouse and no location the metastore's
  own "Can not create a Path from an empty string" now comes back, where the
  fork said which of the two properties to set).
