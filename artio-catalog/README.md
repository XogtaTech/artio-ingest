# artio-catalog

What the platform knows about an Iceberg catalog: which protocol a provider
speaks, and what it can be asked to do.

```go
protocol, ok := catalog.Protocol("unity")            // "rest", true
catalog.Of("unity", catalog.AcceptsNameMapping)      // Available: false, ByExperiment
catalog.Restricted(catalog.MultipleSnapshotsPerCommit) // ["unity"]
```

## Why it is a module

Both engines knew this separately.

`artio-load` had a provider-to-type function and a capability table. `artio-etl`
had a map of the same providers to the same types, whose comment said it
spelled them that way *"because the loader's catalog profiles spell them that
way"*, and its own copy of the rule about Unity Catalog and name mappings —
one fact, found once against a live workspace, written down twice in two
repositories with two independently composed explanations.

Two copies of a fact do not stay equal. These two had already drifted in both
directions before this package existed: the ETL engine's table carried
`hadoop` and the loader's did not, the loader's carried `sql` and the ETL
engine's did not. Nothing compared them, so nothing said so.

Editing one row here now fails tests in both repositories, which is the
property the arrangement is for.

## What is not here

Which providers an engine offers. That is a fact about the engine, not about
the catalog, and the two engines legitimately differ — `artio-etl` accepts
`hadoop` for documents written against the other engine and refuses `sql`
because there is no deployment behind it; `artio-load` refuses `hadoop`
because a warehouse committing by rename is not a safe multi-writer catalog.
Each keeps its own set and resolves it through `Protocol`, which fails loudly
on a name this package has never heard of.

Nor is anything a catalog will tell you itself. A table's format version is in
its metadata and an Iceberg REST catalog lists its endpoints at `/v1/config`;
those are asked for when they are needed and cannot go stale. What lives here
is what has to be remembered — see `capability.go` for how each entry was
arrived at, and `artio-load`'s conformance run for how to re-check one against
a live catalog.
