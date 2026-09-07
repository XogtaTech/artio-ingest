# iceberg-go v0.6.0, with two patches

`github.com/apache/iceberg-go` at v0.6.0, source only (its tests and test
data are not copied), carrying two changes. Both are upstream bugs found
against a live Databricks Unity Catalog, and both are needed before a
managed Iceberg table there can be written at all. The modules that write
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
