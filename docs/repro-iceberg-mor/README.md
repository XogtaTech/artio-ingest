# A merge-on-read delete over `AddFiles` removes nothing and reports success

This is the reproduction behind the guard `MergeOnReadUnsafe`, defined in
`artio-load/internal/ice/ice.go` and applied in
`artio-load/cmd/artio-load/main.go`. It is standalone: no Artio Ingest code, only
`iceberg-go`'s own API, so it can be filed upstream as it stands.

## What happens

The same table, the same delete, the same predicate. The only variable is how
the data got there — and it is the only thing that matters:

```
v2  Append (table wrote it)      before=5 after=3   two rows removed
v2  AddFiles (handed over)       before=5 after=5   nothing removed
v3  Append (table wrote it)      before=5 after=3   two rows removed
v3  AddFiles (handed over)       before=5 after=5   nothing removed
```

The failing cases do not error and are not skipped. They commit a `delete`
snapshot that contains no delete file:

```
v2  Append     op=delete  added-delete-files=1   scan returns 3
v2  AddFiles   op=delete  added-delete-files=0   scan returns 5
v3  Append     op=delete  added-delete-files=1   scan returns 3
v3  AddFiles   op=delete  added-delete-files=0   scan returns 5
```

An empty delete commit is worse than a refusal, because the snapshot history
records that a delete happened.

For an upsert that means the incoming batch lands on top of the rows it was
meant to supersede, so a key ends up present twice with both its old and its new
value. That is worse than a failed run, because it is silent and the duplicate
only surfaces when somebody reads the table.

## Why it matters here

Everything this platform ingests arrives through `AddFiles` — that is what
committing a file by reference means. So the one path we use is the path the
delete does not work on, and the table's own `write.delete.mode=merge-on-read`
is silently ignored.

`artio-load` therefore declines merge-on-read loudly and rewrites instead.
PyIceberg takes the same position: it recognises the mode, warns, and falls back
to copy-on-write.

## Versions tested

| version | result |
|---|---|
| `v0.6.0` (latest release, tagged 2026-05-21) | fails |
| `main` @ `v0.6.1-0.20260813112846-5f44b7d6f2c2` — 493 commits later | fails |

Format version makes no difference: v2 writes a positional delete file and v3
writes a deletion vector, both work over `Append`, and neither is produced over
`AddFiles`. `main` carries
substantial delete work — deletion vectors, a RoaringBitmap dependency, an
equality-delete write path, `RowDelta.RemoveDeletes` — and none of it changes
this. The delete path does branch on the mode and does call
`performMergeOnReadDeletion`, so the mode is read; it is the interaction with
files that arrived through `AddFiles` that produces nothing.

Worth noting when reading upstream: the README lists "Write Pos Delete" and
"Write Eq Delete" as supported, which is why this is worth writing down rather
than assuming it is a known gap.

## Running it

Needs an Iceberg REST catalog on `localhost:8181` with a `raw` namespace, and a
Parquet file of five rows — `id` int64 1..5, `note` string.

```sh
go mod init morprobe && go get github.com/apache/iceberg-go@main
go run . /path/to/base.parquet
```

It creates `raw.probe_native_v2`, `raw.probe_added_v2` and their v3
counterparts, prints the before/after comparison (the first table above; the
snapshot properties in the second were read from the catalog afterwards),
and leaves the tables for inspection. `@main` resolves to whatever is newest;
to reproduce the row above exactly, pin
`@v0.6.1-0.20260813112846-5f44b7d6f2c2`.
