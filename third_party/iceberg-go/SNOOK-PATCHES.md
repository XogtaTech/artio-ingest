# iceberg-go v0.6.0, with three patches

`github.com/apache/iceberg-go` at v0.6.0, source only (its tests and test
data are not copied), carrying three changes. Each is an upstream bug found
against a live catalog rather than by reading, and each blocks a write
entirely rather than degrading it. The first two came from Databricks Unity
Catalog, the third from a Hive Metastore. The modules that write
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
