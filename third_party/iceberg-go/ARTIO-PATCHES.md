# iceberg-go v0.7.0, with one cherry-pick, two patches and one addition

`github.com/apache/iceberg-go` at v0.7.0 (2026-09-28), source only (its tests
and test data are not copied; `io/hdfs/hdfs_test.go` is the fork's own).
Upgraded from the v0.6.0 fork on 2026-11-04. The modules that write Iceberg
(artio-load here, and artio-etl) require this copy by its own module path,
`github.com/xogtatech/artio-ingest/third_party/iceberg-go`, at a pseudo-version;
no `replace` directive is involved. go.mod needs Go 1.25.9, and the upgrade
raised the dependents' arrow-go to v18.8.0. [PATCHES.md](PATCHES.md) is the
one-table summary, with upstream's status for each change.

## Cherry-pick: apply existing deletes when a copy-on-write rewrite reads a file

Upstream commit 1df76d8 (2026-10-15, "fix(table): apply existing deletes when
cow rewrites a data file (#2046)", after v0.7.0). Before it, a copy-on-write
delete/overwrite built its rewrite task from the bare data file, so the file
was read without its positional/equality deletes and rows an earlier
merge-on-read commit had removed came back. Now the classifier returns manifest
entries, `readPlanningDeletes` indexes the live deletes, and
`fileScanTaskForDataEntry` gives the rewrite a task that carries them; the
removed file also takes its deletion vector with it (v3).

Only `table/table.go` (doc comments) and `table/transaction.go` are taken; its
tests are not copied. Applied with `git apply --reject`; three `transaction.go`
hunks did not apply and were resolved by hand: (a) the
`classifyFilesForFilteredDeletions` signature and its returns, adapted to the
manifest-entry form without the same commit's neighbours (the NULL-aware
strict-evaluator change is not in v0.7.0 and was not taken); (b) the
`removed := ...` / `rewriteValidator` block at the end of
`performCopyOnWriteDeletion`, which does not exist in v0.7.0 (a later upstream
change) and was skipped. The refactor 7ed6b98 (moves the code to
`transaction_delete.go`) is not taken.

## 1. A name mapping a catalog will not accept (`table/transaction.go`)

A transaction writes the table property `schema.name-mapping.default`
whenever the table has none, at five call sites (all five are still unconditional in v0.7.0). Unity Catalog forbids
that key outright: it refuses any request carrying it, on table creation
and on commit alike, so an append is impossible while the write is
unconditional. The property exists for files that carry no Iceberg field
ids; on Unity the files must carry them anyway, which is what the loader
stamps before it pushes, so the mapping is redundant there.

`table.SuppressDefaultNameMapping`, a package variable, stops it. The
loader sets it when the catalog provider is `unity`, and nothing else
changes for any other catalog.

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
`github.com/colinmarc/hdfs/v2`, and registers the `hdfs` scheme from an
`init`. Import it for the side effect, as `io/gocloud` is imported:

    import _ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/io/hdfs"

Three things in it are worth knowing.

**Clients are cached for the life of the process**, keyed by user and
namenode. A connection per file would be untenable — a scan opens every data
file in the table — and the `IO` interface has no Close to hang a lifetime on.
Hadoop's own `FileSystem.get` caches for the same reason.

**Create truncates.** HDFS refuses an existing path where every other FileIO
here overwrites, so an existing file is removed first and the parent
directories are created, matching `LocalFS`.

**Paths are accepted in both forms.** A full `hdfs://nn:8020/a/b` from table
metadata and a bare `/a/b` from a caller that already trimmed one both reach
the same file. Getting this wrong is silent rather than loud: a namenode asked
for a path beginning `hdfs:` treats it as a relative name under the user's
home directory.

### What it does not do

Kerberos is not wired up: `ClientOptions.KerberosClient` is left nil, so this
speaks to a cluster with simple authentication only. Nor does it write into an
HDFS encryption zone — that needs the EDEK path in `artio-dr/third_party/hdfs`,
which is a fork of the same client carrying exactly that change. Both are the
next things to add if a deployment asks for them, and neither is pretended at
in the meantime.

## 3. The config response's capability list (`catalog/rest/rest.go`, adapted to v0.7.0)

`/v1/config` returns an `endpoints` array in the spec's `METHOD /path` form,
and the client reads that response only for `defaults` and `overrides`,
discarding the rest. The list is how a REST catalog states what it can do:
Microsoft Fabric's OneLake returns six entries, all `GET` or `HEAD`, because
its Iceberg view is generated from Delta tables and it accepts no metadata
write at all.

v0.7.0 does parse the list, into a private `endpointSet` for its own capability negotiation (substituting a default set when the list is absent), but exposes nothing, and the set cannot tell "said nothing" from "said the defaults". The patch keeps the raw list (`rawEndpoints`, set where the config response is read) and `Catalog.Endpoints()` returns it.
artio-etl uses it to refuse a catalog declared writable that publishes only
read endpoints, at the point the catalog is opened rather than at the first
commit — after a run has done its reads, its joins and its whole transform.

The field is optional, so `nil` means the catalog said nothing, not that it
supports nothing. Anything reading this has to keep the two apart; the
accessor's documentation says so, and the tests on the artio-etl side cover
absence, an empty list and an unparseable one.

## Patches dropped because v0.7.0 carries them

- **Truncate transform on UTF-8 bounds (`transforms.go`).** v0.7.0's
  `truncateString` truncates by code point, same as the fork's patch.
- **Hive namespace location (`catalog/hive/hive.go`).** v0.7.0's
  `CreateNamespace` defaults `LocationUri` through `defaultNamespaceLocation`
  (`<warehouse>/<db>.db`). One difference: with no warehouse and no location
  it now sends the empty string on and the metastore's own
  "Can not create a Path from an empty string" comes back, where the fork said
  which of the two properties to set.
