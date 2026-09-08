# iceberg-go v0.6.0, with three patches and one addition

`github.com/apache/iceberg-go` at v0.6.0, source only (its tests and test
data are not copied). Three of the changes are upstream bugs found against a
live catalog rather than by reading, and each blocks a write entirely rather
than degrading it: the first two came from Databricks Unity Catalog, the
third from a Hive Metastore. The fourth is not a bug fix but a missing
filesystem. The modules that write
Iceberg point at this copy with a `replace` directive; nothing else about
the dependency changes, and the patches are small enough to re-apply to a
later release, or to drop when the release carries them.

## 1. A truncated bound that is not valid UTF-8 (`transforms.go`)

`TruncateTransform` sliced a string to `Width` **bytes**. Iceberg truncates
to code points. The default metrics mode is `truncate(16)`, so a column
whose values begin with a multi-byte character (a masked phone number
starting with `•`, U+2022, three bytes) got a lower bound ending mid
character. Every Go reader tolerates it; Databricks reads bounds as UTF-8
on the Java side and refuses the whole commit with a message that names
nothing: `Could not process table operation. [ErrorCode: 2012]`.

The string branch now truncates by rune.

## 2. A name mapping a catalog will not accept (`table/transaction.go`)

A transaction writes the table property `schema.name-mapping.default`
whenever the table has none, at five call sites. Unity Catalog forbids
that key outright: it refuses any request carrying it, on table creation
and on commit alike, so an append is impossible while the write is
unconditional. The property exists for files that carry no Iceberg field
ids; on Unity the files must carry them anyway, which is what the loader
stamps before it pushes, so the mapping is redundant there.

`table.SuppressDefaultNameMapping`, a package variable, stops it. The
loader sets it when the catalog provider is `unity`, and nothing else
changes for any other catalog.

## 3. A namespace that cannot be created (`catalog/hive/hive.go`)

`Catalog.CreateNamespace` sets the metastore's `Database.locationUri` only
from an explicit `location` property. Thrift's Go binding gives that field a
plain `string`, so an unset location travels as `""` rather than being
omitted, and the metastore answers

    MetaException(Can not create a Path from an empty string)

instead of applying its own default. Every namespace creation therefore fails
unless the caller passes a location — while `HiveOptions.Warehouse`, which
exists for exactly this, is parsed from the properties and then never read.

The location now falls back to Hive's own convention,
`<warehouse>/<database>.db`, and the table location follows from the
namespace. With no warehouse either, the error says which of the two to set
rather than repeating the metastore's `IllegalArgumentException`.

## 4. An HDFS FileIO (`io/hdfs/`, new)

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

    import _ "github.com/apache/iceberg-go/io/hdfs"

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

## 5. The config response's capability list (`catalog/rest/rest.go`)

`/v1/config` returns an `endpoints` array in the spec's `METHOD /path` form,
and the client reads that response only for `defaults` and `overrides`,
discarding the rest. The list is how a REST catalog states what it can do:
Microsoft Fabric's OneLake returns six entries, all `GET` or `HEAD`, because
its Iceberg view is generated from Delta tables and it accepts no metadata
write at all.

`configResponse.Endpoints` now keeps it and `Catalog.Endpoints()` exposes it.
snooketl uses it to refuse a catalog declared writable that publishes only
read endpoints, at the point the catalog is opened rather than at the first
commit — after a run has done its reads, its joins and its whole transform.

The field is optional, so `nil` means the catalog said nothing, not that it
supports nothing. Anything reading this has to keep the two apart; the
accessor's documentation says so, and the tests on the snooketl side cover
absence, an empty list and an unparseable one.
