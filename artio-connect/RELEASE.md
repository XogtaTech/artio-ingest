# Releasing artio-connect

artio-connect is developed inside the Artio Ingest tree
(`artio-ingest/artio-connect`) and published as its own public repository,
`github.com/xogtatech/artio-connect`. It must be tagged **before** any
module that depends on it (artio-hana first among them) drops its in-tree
`replace`.

## Gate

In the checkout that will be tagged:

```sh
sh ci/check.sh            # gofmt, vet, build, race tests, mod verify, govulncheck
```

And with the oldest supported toolchain, which CI also runs:

```sh
GOTOOLCHAIN=go1.22.0 go test ./...
```

Before tagging:

1. The module path is exactly `github.com/xogtatech/artio-connect`, and no
   mixed-case import remains (`grep -rn XogtaTech .` finds nothing in Go
   files).
2. `go.mod` has no `replace` and no `require` — the module depends on the
   standard library only. There is no `go.sum` because there is nothing to
   sum; `go mod tidy` creates none.
3. Review the exported API (`go doc -all .`) against `STABILITY.md`; for
   v1.0.0 that review *is* the compatibility commitment.
4. `LICENSE` (Apache-2.0) and `NOTICE` name Xogta Technologies Limited; every
   Go file carries `SPDX-License-Identifier: Apache-2.0`.
5. `CHANGELOG.md` has the entry for the version being tagged.

## Publishing from fresh history

The public repository starts from this directory's files, not from the Artio
Ingest history. Either:

```sh
# the directory's own history, rewritten to be the repository root
git clone --no-local /path/to/artio-ingest artio-connect-publish
cd artio-connect-publish
git filter-repo --subdirectory-filter artio-connect
```

or a fresh start:

```sh
mkdir artio-connect-publish && cd artio-connect-publish
cp -R /path/to/artio-ingest/artio-connect/. .
git init -b main && git add -A && git commit -s -m "artio-connect v1.0.0"
```

Check the result builds alone, with no sibling directories: `sh ci/check.sh`.
Then add the remote, push `main`, and wait for CI to pass on GitHub.

## Tag

```sh
git tag -s v1.0.0 -m "artio-connect v1.0.0"
git push origin v1.0.0
```

Then confirm the proxy and checksum database have it:

```sh
GOPROXY=https://proxy.golang.org GOFLAGS=-mod=mod \
  go list -m github.com/xogtatech/artio-connect@v1.0.0
```

## After the tag

Dependants switch from the in-tree copy to the tag — artio-hana by its own
`RELEASE.md`, then artio-extract (`require github.com/xogtatech/artio-connect
v1.0.0`, drop its `replace`, `go mod tidy`).
