# What this fork changes, and whether upstream has it

This directory is `github.com/apache/iceberg-go` at **v0.8.0** (2026-11-27),
Apache-2.0, source only, published here as the module
`github.com/xogtatech/artio-ingest/third_party/iceberg-go`. artio-load requires
it by pseudo-version; artio-etl uses it too. The long account of each change,
with how it was applied, is [ARTIO-PATCHES.md](ARTIO-PATCHES.md); what could be
offered upstream, and how, is [UPSTREAM-PROPOSALS.md](UPSTREAM-PROPOSALS.md).

Upstream status checked against apache/iceberg-go on 2026-12-13: the newest
release is v0.8.0, and `main` (7d009a7, 2026-12-11) was read as well.

| Change | Files | Why | Upstream |
|---|---|---|---|
| `table.SuppressDefaultNameMapping` | `table/transaction.go`, `table/transaction_delete.go` | A transaction writes `schema.name-mapping.default` when the table has none; Unity Catalog refuses any request carrying that key, so no append to Unity could commit. artio-load and artio-etl set the switch only for a `unity` catalog | **Partly upstream.** v0.8.0 added `WithoutAutoNameMapping()`, but only `AddDataFiles`, `ReplaceDataFiles`, `ReplaceFiles` and dynamic partition overwrite take it. `AddDataFilesByPath` and `ReplaceDataFilesByPath` (what both users call) and the copy-on-write paths of `Delete` still write the key unconditionally, in v0.8.0 and on main |
| An HDFS FileIO | `io/hdfs/` (new) | Upstream has no `hdfs` scheme, so a Hive warehouse on HDFS could not be read or written. On artio-dr's colinmarc/hdfs v2.12.0 fork; reads of one file are serialised, since a Parquet reader reads columns concurrently | **Not upstream.** v0.8.0 and main have `file`, `mem` and the gocloud object stores only |
| Kerberos for the Hive catalog and the HDFS FileIO | `internal/hadoopsec/` (new), `catalog/hive/client.go`, `catalog/hive/hive.go`, `catalog/hive/options.go`, `io/hdfs/` | A kerberised Hive Metastore and HDFS (the norm on Cloudera CDP) could not be reached: upstream's metastore client is `NOSASL`, its only Kerberos path cgo. Reads `core-site.xml`, `hdfs-site.xml`, `hive-site.xml`, a principal and keytab; SASL through thriftsasl; HDFS HA nameservices and encryption zones | **Not upstream.** v0.8.0 and main connect `NOSASL` only and have no HDFS FileIO |
| `rest.SetProxy` | `catalog/rest/proxy.go` (new), `catalog/rest/rest.go` | The catalog's own transports used `http.ProxyFromEnvironment`, and a catalog loaded by properties cannot be handed a transport, so it could not follow Artio's proxy rule (always-direct hosts, malformed variable refused, proxy announced and recorded). artio-load sets it at startup | **Not upstream.** v0.8.0 and main hard-code `http.ProxyFromEnvironment` |
| What `/v1/config` may change | `catalog/rest/server_config.go` (new), `catalog/rest/rest.go` | The server's defaults and overrides were merged unchecked: an override moving `oauth2-server-uri` to another host received the client's credential at the next token request, and an override of `rest.tls.skip-verify` true turned off certificate verification. A server layer may not set `rest.tls.skip-verify` true (any other value is dropped), nor move `oauth2-server-uri` or `uri` to another scheme or host; each is refused, naming the key | **Not upstream.** v0.8.0 and main merge the server's layers as they come |
| `rest.Catalog.Endpoints()` | `catalog/rest/rest.go` | Keeps the `endpoints` list from `/v1/config`, so a read-only catalog (Microsoft Fabric's OneLake) is refused as a write target when it is opened, not at the first commit | **Not upstream.** v0.8.0 and main parse the list into a private set and expose no accessor |

Dropped at this rebase because v0.8.0 has it:

- **Cherry-pick of upstream 1df76d8** (a copy-on-write rewrite applies the
  file's existing deletes, so a merge-on-read delete followed by a
  copy-on-write merge no longer brings deleted rows back). v0.8.0 carries it,
  and the code it was in has since moved to `table/transaction_delete.go`.

Dropped earlier, at the v0.7.0 rebase: truncation of strings by code point,
and a Hive namespace's default location.

Re-check the rows above when upgrading, and take each as upstream's as soon as
a release carries it.

## Base, licence and attribution

- **Upstream:** https://github.com/apache/iceberg-go, tag `v0.8.0`
  (commit `31c1c25bf60041d757ccffd9e360324009868434`), with no cherry-picks.
- **Licence:** Apache License 2.0. Upstream's `LICENSE` and `NOTICE` are kept
  in this directory unchanged, and every source file keeps its ASF header.
  Every patched hunk carries an `ARTIO PATCH` comment; `io/hdfs/` is new and
  says so in its package documentation.
- **Module path:** `github.com/xogtatech/artio-ingest/third_party/iceberg-go`.
  Every Go reference to `github.com/apache/iceberg-go` (imports, `go:linkname`
  targets, doc references, `icebergModulePath`) was rewritten to it, and gofmt
  re-sorted the imports. Web URLs and the two telemetry names
  (`instrumentationName` in `metrics/otel`, `scope` in
  `internal/scanmetrics`) keep upstream's. The rewrite is mechanical and is
  not counted as a patch.

## The diff, as checked

On 2026-12-13 this directory was compared with the `v0.8.0` module source
(less `*_test.go` and `testdata/`) after applying the same module-path rewrite
and gofmt to it. Only these files differ, which is the table above and
nothing else:

| File | Changed lines |
|---|---|
| `table/transaction.go` | 17 (the switch, and its check in `ensureNameMapping`) |
| `table/transaction_delete.go` | 4 (the switch at the two copy-on-write delete paths) |
| `catalog/rest/rest.go` | 23 (`Endpoints()`) |
| `io/hdfs/` | new package |
| `go.mod`, `go.sum` | the module path, `github.com/colinmarc/hdfs/v2 v2.4.0` for `io/hdfs`, and its Kerberos indirects |
| `internal/recipe/Dockerfile`, `internal/recipe/Dockerfile.spark4` | 2 each, comments only: `checkov:skip` lines for upstream's integration-test images, which a repository-wide Checkov scan reaches (added 2026-12-20) |

Upstream's tests and test data are not copied, so upstream's own suite does
not run against this copy. The patched behaviour is tested where it is used:
`io/hdfs/hdfs_test.go` here, and artio-load's and artio-etl's tests.

## Offered upstream

Nothing has been opened at apache/iceberg-go; no issue or pull request is
recorded. [UPSTREAM-PROPOSALS.md](UPSTREAM-PROPOSALS.md) has a ready proposal
for each remaining change: `Catalog.Endpoints()`, `WithoutAutoNameMapping`
for the by-path and delete paths, and an `hdfs` FileIO (which would want
Kerberos before it is worth proposing).

## Exit condition

The fork goes when an iceberg-go release (a) lets a caller stop the default
name mapping on `AddDataFilesByPath`, `ReplaceDataFilesByPath` and `Delete`
as v0.8.0 already does on `AddDataFiles`, (b) exposes the `/v1/config`
endpoint list, and (c) can read and write `hdfs://` locations. (c) binds only
artio-load, which registers the scheme; artio-etl does not import `io/hdfs`
and could move to upstream on (a) and (b) alone.

## Re-syncing with upstream

1. Download the new release's source (`go mod download -json
   github.com/apache/iceberg-go@<tag>` gives its directory) and copy it here
   over the old copy, leaving out `*_test.go` and `testdata/`; keep
   `io/hdfs/` and the three `*.md` files of this fork.
2. Rewrite the module path in every `.go` file except web URLs and the two
   telemetry names, then the module line, then gofmt:

       find . -name '*.go' -print0 | xargs -0 perl -pi -e \
         'next if /^\s*const (instrumentationName|scope) = "github\.com\/apache\/iceberg-go/;
          s#(?<!://)(?<![\w/])github\.com/apache/iceberg-go(?=[/"\s\]`.]|$)#github.com/xogtatech/artio-ingest/third_party/iceberg-go#g'
       perl -pi -e 's#^module github\.com/apache/iceberg-go$#module github.com/xogtatech/artio-ingest/third_party/iceberg-go#' go.mod
       gofmt -w .

   Applied to the previous base, this reproduces the previous fork exactly,
   less the patches; check that again before trusting it on a new one.
3. Re-apply each row of the table above that the release does not carry
   (search for `ARTIO PATCH`; the commits are in
   `git log -- third_party/iceberg-go`), `go get
   github.com/colinmarc/hdfs/v2@v2.4.0`, and update this file,
   ARTIO-PATCHES.md and UPSTREAM-PROPOSALS.md.
4. `go build ./... && go test ./io/hdfs/` here, then push and re-pin both
   users: `go get github.com/xogtatech/artio-ingest/third_party/iceberg-go@<commit>`
   in `artio-load` and in artio-etl, adapt them to the release's API, and run
   their tests.

## How the pin is checked

The users require this module at a pseudo-version of a pushed commit, and
`go.sum` plus `go mod verify` in CI hold them to that commit's content.
artio-ingest's `ci/check.sh` lists, under "pins behind the tree", any module
whose directory has changed since the commit its users pin, ignoring `*.md`;
it reports rather than fails. The GitHub workflow does not run that
comparison, so a change here that is not re-pinned is visible locally but is
not a CI failure.
