# What this fork changes, and whether upstream has it

This directory is `github.com/apache/iceberg-go` at **v0.7.0** (2026-09-28),
Apache-2.0, source only, published here as the module
`github.com/xogtatech/artio-ingest/third_party/iceberg-go`. artio-load requires
it by pseudo-version; artio-etl uses it too. The long account of each change,
with how it was applied, is [ARTIO-PATCHES.md](ARTIO-PATCHES.md).

Upstream status checked against apache/iceberg-go on 2026-12-12, when the
newest release was v0.8.0 (2026-11-27).

| Change | Files | Why | Upstream |
|---|---|---|---|
| Cherry-pick of upstream 1df76d8: a copy-on-write rewrite applies the file's existing deletes | `table/transaction.go`, `table/table.go` | Without it, a merge-on-read delete followed by a copy-on-write merge brought deleted rows back | **Fixed upstream in v0.8.0.** Drop the cherry-pick when the fork moves to v0.8.0 or later |
| `table.SuppressDefaultNameMapping` | `table/transaction.go` | A transaction always writes `schema.name-mapping.default` when the table has none; Unity Catalog refuses any request carrying that key, so no append to Unity could commit. artio-load sets the switch only for the `unity` catalog provider | **Not fixed.** v0.8.0 and main still write it unconditionally (`ensureNameMapping`) |
| An HDFS FileIO | `io/hdfs/` (new) | Upstream has no `hdfs` scheme, so a Hive warehouse on HDFS could not be read or written. Simple authentication only: Kerberos is not wired in this FileIO | **Not upstream.** v0.8.0 and main have `file`, `mem` and the gocloud object stores only |
| `rest.Catalog.Endpoints()` | `catalog/rest/rest.go` | Keeps the `endpoints` list from `/v1/config`, so a read-only catalog (Microsoft Fabric's OneLake) is refused as a write target when it is opened, not at the first commit | **Not upstream.** v0.8.0 parses the list into a private set and exposes no accessor |

Two changes the earlier v0.6.0 fork carried are gone because v0.7.0 has them:
truncation of strings by code point, and a Hive namespace's default location.

Re-check the "Not" rows when upgrading, and take each as upstream's as soon as
a release carries it.
