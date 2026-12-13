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

## Base, licence and attribution

- **Upstream:** https://github.com/apache/iceberg-go, tag `v0.7.0`
  (commit `89a9104ec3639d38ab07e4461721cb5270e95571`), plus the one
  cherry-picked commit above.
- **Licence:** Apache License 2.0. Upstream's `LICENSE` and `NOTICE` are kept
  in this directory unchanged, and every source file keeps its ASF header.
  The `Endpoints()` hunks carry an `ARTIO PATCH` comment; the name-mapping
  switch is `SuppressDefaultNameMapping` in `table/transaction.go`; the
  cherry-pick is upstream's own code and is not marked.
- **Module path:** `github.com/xogtatech/artio-ingest/third_party/iceberg-go`.
  Every import of `github.com/apache/iceberg-go` inside the copy was rewritten
  to it (and gofmt re-sorted those imports); that rewrite is mechanical and is
  not counted as a patch.

## The diff, as checked

On 2026-12-13 this directory was compared with the `v0.7.0` module source
after undoing the module-path rewrite and running gofmt over both. Only
these files differ, which is the table above and nothing else:

| File | Changed lines |
|---|---|
| `table/transaction.go` | 346 (the cherry-pick and the name-mapping switch) |
| `table/table.go` | 16 (the cherry-pick's doc comments) |
| `catalog/rest/rest.go` | 20 (`Endpoints()`) |
| `io/hdfs/` | new package |
| `go.mod`, `go.sum` | the module path, `github.com/colinmarc/hdfs/v2 v2.4.0` for `io/hdfs`, and its Kerberos indirects |

Upstream's tests and test data are not copied, so upstream's own suite does
not run against this copy. The patched behaviour is tested where it is used:
`io/hdfs/hdfs_test.go` here, and artio-load's and artio-etl's tests.

## Offered upstream

None of the three patches has been proposed to apache/iceberg-go; no issue or
pull request is recorded. The candidates are `Catalog.Endpoints()` (small,
self-contained) and an opt-out for the default name mapping. The HDFS FileIO
would need Kerberos before it is worth proposing.

## Exit condition

The fork goes when an iceberg-go release (a) does not write
`schema.name-mapping.default` unconditionally, or lets a caller turn it off,
(b) exposes the `/v1/config` endpoint list, and (c) can read and write
`hdfs://` locations. Until then the next step is to move the fork to v0.8.0,
which drops the cherry-pick.

## Re-syncing with upstream

1. Download the new release's source (`go mod download -json
   github.com/apache/iceberg-go@<tag>` gives its directory) and copy it here
   over the old copy, leaving out `*_test.go` and `testdata/`.
2. Rewrite `github.com/apache/iceberg-go` to this module path throughout,
   then gofmt.
3. Re-apply each row of the table above that the release does not carry,
   (the commits are in `git log -- third_party/iceberg-go`), and update this
   file and ARTIO-PATCHES.md.
4. `go build ./... && go test ./io/hdfs/` here, then push and re-pin both
   users: `go get github.com/xogtatech/artio-ingest/third_party/iceberg-go@<commit>`
   in `artio-load` and in artio-etl, and run their tests.

## How the pin is checked

The users require this module at a pseudo-version of a pushed commit
(`v0.0.0-20261207135843-f4800a2f7082` in artio-load and artio-etl as of
this writing), and `go.sum` plus `go mod verify` in CI hold them to that
commit's content. `ci/check.sh` lists, under "pins behind the tree", any
module whose directory has changed since the commit its users pin, ignoring
`*.md`; it reports rather than fails. The GitHub workflow does not run that
comparison, so a change here that is not re-pinned is visible locally but is
not a CI failure.
