# Proposals for apache/iceberg-go (not yet opened)

One proposal per change this fork still carries on v0.8.0, written so it can
be opened as an issue at https://github.com/apache/iceberg-go and followed by
a pull request. **Nothing here has been posted.** Whether and when to open
each is the maintainer's call; when one is merged and released, the matching
row of [PATCHES.md](PATCHES.md) goes.

Checked against v0.8.0 and `main` at 7d009a7 (2026-12-11). Searches of the
upstream issues and pull requests for "name-mapping unity", "hdfs" and
"endpoints config" found nothing that covers these.

Suggested order: 1 and 2 are small and self-contained; 3 is a new package
and wants Kerberos first.

---

## 1. Honour `WithoutAutoNameMapping` on the by-path and delete paths

**Suggested title:** `feat(table): accept WithoutAutoNameMapping in AddDataFilesByPath, ReplaceDataFilesByPath and Delete`

### Problem

v0.8.0 added `WithoutAutoNameMapping()` so that a caller writing to a
catalog that rejects `schema.name-mapping.default` (its own documentation
names Databricks Unity Catalog) can stop the transaction setting it. It
reaches only the methods that take a `WriteOption`: `AddDataFiles`,
`ReplaceDataFiles`, `ReplaceFiles` and dynamic partition overwrite.

Three write paths still set the property unconditionally when the table has
none:

- `Transaction.AddDataFilesByPath` calls `ensureNameMapping()`; its options
  are `AddDataFilesByPathOption`s and none of them skips it.
- `Transaction.ReplaceDataFilesByPath` calls `ensureNameMapping()` and takes
  no options at all.
- `Transaction.Delete`, on its copy-on-write paths
  (`table/transaction_delete.go`), writes the property inline rather than
  through `ensureNameMapping()`, so not even a future option on it would
  reach those two sites without a change.

So an add-files append or a copy-on-write delete against Unity Catalog fails
at commit, and the option meant for exactly that case cannot be passed.

### Proposed API

Additive only:

```go
// WithoutAutoNameMappingByPath is the AddDataFilesByPath form of
// WithoutAutoNameMapping.
func WithoutAutoNameMappingByPath() AddDataFilesByPathOption

// ReplaceDataFilesByPath gains variadic WriteOptions (source compatible).
func (t *Transaction) ReplaceDataFilesByPath(ctx context.Context,
    filesToDelete, filesToAdd []string, snapshotProps iceberg.Properties,
    opts ...WriteOption) error

// DeleteOption form, honoured by both copy-on-write paths.
func WithDeleteWithoutAutoNameMapping() DeleteOption
```

Naming is open: an alternative is one option type that all four accept, but
the existing per-method option types make three small functions the least
surprising fit. The two inline writes in `transaction_delete.go` should go
through `ensureNameMapping()` either way, so the behaviour lives in one place.

### Patch summary

- `table/transaction.go`: add `skipAutoNameMapping` to `addFilesOperation`
  and the `WithoutAutoNameMappingByPath` option; guard the
  `ensureNameMapping()` call in `AddDataFilesByPath` and
  `ReplaceDataFilesByPath` with it; give `ReplaceDataFilesByPath` variadic
  `WriteOption`s.
- `table/transaction_delete.go`: replace the two inline property writes with
  `ensureNameMapping()`, guarded by the new `DeleteOption`.
- Tests: for each path, a table without the property stays without it when
  the option is passed, and gains it when it is not (the existing
  `WithoutAutoNameMapping` tests are the model).

### What the fork does instead

A package variable, `table.SuppressDefaultNameMapping`, checked in
`ensureNameMapping()` and at the two inline sites. That is right for a
process whose writes all go to one kind of catalog, and wrong as upstream
API (global state, and it overrides callers that did not ask). The fork can
drop it once the options above exist in a release, by passing them where it
now sets the variable.

---

## 2. Expose the REST catalog's advertised endpoints

**Suggested title:** `feat(catalog/rest): expose the endpoints advertised by /v1/config`

### Problem

The REST spec's `/v1/config` response carries an optional `endpoints` list
(`"METHOD /path"` strings) by which a server states which operations it
supports. `rest.Catalog` parses it into a private `endpointSet` and uses it
for its own negotiation, substituting a default set when the server sends
none, and exposes nothing.

A caller therefore cannot ask whether a catalog can commit before it tries.
The case that prompted this is Microsoft Fabric's OneLake Iceberg endpoint,
which is read-only: it advertises six endpoints, all `GET` or `HEAD`. A
pipeline that writes to it learns that only at its first commit, after doing
all its reads and transformations. With the list, it can refuse the catalog
as a target when it is opened.

The private set cannot serve this as it is: once the default set is
substituted, "the server advertised nothing" and "the server advertised the
defaults" look the same, and the two mean different things (an absent list
says nothing about capability).

### Proposed API

```go
// Endpoints returns the endpoints the catalog advertised in its
// /v1/config response, in the spec's "METHOD /path" form, or nil if the
// response carried none. Nil means the server did not say, not that it
// supports nothing.
func (r *Catalog) Endpoints() []string
```

Alternatives worth offering in the issue: a `Supports(method, path string)
(supported, advertised bool)` that answers from the parsed set without
exposing strings; or returning a copy to keep the slice immutable.

### Patch summary

- `catalog/rest/rest.go`: a `rawEndpoints []string` field on `Catalog`, set
  from `rsp.Endpoints` beside the existing `resolveEndpoints` call, and the
  accessor (about 20 lines with documentation).
- Tests: a config response with a list, with an empty list, and without the
  field (nil), checked through `Endpoints()`.

---

## 3. An `hdfs://` FileIO

**Suggested title:** `feat(io): add an HDFS FileIO for hdfs:// locations`

### Problem

The FileIO registry knows `file`, `mem` and, through `io/gocloud`, the
object stores (`s3`, `s3a`, `s3n`, `oss`, `gs`, `abfs`, `abfss`, `wasb`,
`wasbs`). A table whose location is `hdfs://...`, the usual case for a Hive
Metastore on premises, cannot be read or written: scheme lookup fails before
any catalog call. The Hive catalog is supported, but not the storage most
Hive warehouses use.

### Proposed API

A new package that registers the scheme from `init`, imported for its side
effect like the gocloud backends:

```go
import _ "github.com/apache/iceberg-go/io/hdfs"
```

It implements `IO`, `ReadFileIO`, `WriteFileIO` and `ListableIO` over
`github.com/colinmarc/hdfs/v2` (MIT). Properties: `hdfs.user` (else
`HADOOP_USER_NAME`, else `USER`) and `hdfs.namenode` (comma-separated, for
`hdfs:///path` URIs that name no authority).

### Patch summary

- `io/hdfs/hdfs.go` and `register.go` (about 300 lines): a process-wide
  client cache keyed by user and namenode (the `IO` interface has no Close);
  `Create` removes an existing file and creates parents, since HDFS refuses
  to overwrite; paths accepted as full URIs or bare paths; a retry on
  `ErrReplicating` at Close, as the Java client does; context checked
  between `WalkDir` entries (the client takes none).
- `go.mod`: `github.com/colinmarc/hdfs/v2` and its Kerberos indirects.
- Tests: path round-trips and namenode resolution here; a read/write test
  against a single-node HDFS container would be needed for upstream's
  integration suite.

### Before proposing

Kerberos is not wired in (`ClientOptions.KerberosClient` is nil), so this
reaches only clusters with simple authentication, and most production HDFS
uses Kerberos. Upstream would reasonably ask for it, configured from
`hadoop.security.authentication`, a keytab or ticket cache, and the service
principal. Writing into an HDFS encryption zone is a further gap. Propose
this one after Kerberos is added, or open the issue first to ask whether an
HDFS FileIO is wanted at all.
