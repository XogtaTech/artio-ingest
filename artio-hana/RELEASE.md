# Releasing artio-hana

artio-hana is developed inside the Artio Ingest tree (`artio-ingest/artio-hana`)
beside the in-tree artio-connect, which its `go.mod` reaches through a
`replace`. A released go.mod cannot carry that replace — it points at a
directory nobody else has — so **artio-connect is tagged first**.

## 1. artio-connect v1.0.0 is published

Follow `artio-connect/RELEASE.md` to its end, and confirm the proxy serves it:

```sh
GOPROXY=https://proxy.golang.org GOFLAGS=-mod=mod \
  go list -m github.com/xogtatech/artio-connect@v1.0.0
```

## 2. Drop the replace

In the tree being released:

```sh
go mod edit -dropreplace github.com/xogtatech/artio-connect
go mod edit -require github.com/xogtatech/artio-connect@v1.0.0
go mod tidy
git diff go.mod go.sum     # go.sum gains artio-connect's lines; no replace remains
```

## 3. Gate

```sh
CI=1 sh ci/check.sh        # CI=1 makes a leftover replace fatal, as on GitHub
```

And against a real HANA, from an amd64 host (`testdata/hana-express/`):

```sh
ARTIO_HANA_HOST=... ARTIO_HANA_USER=... ARTIO_HANA_PASSWORD=... \
ARTIO_HANA_TLS_SKIP_VERIFY=true go test -run Live -count=1 -v ./...
```

Before tagging:

1. The module path is exactly `github.com/xogtatech/artio-hana`, and no
   mixed-case import remains.
2. `LICENSE` (Apache-2.0) and `NOTICE` name Xogta Technologies Limited; every
   Go file carries `SPDX-License-Identifier: Apache-2.0`.
3. `THIRD_PARTY_NOTICES.md` lists every direct dependency at the version in
   `go.mod`.
4. `CHANGELOG.md` has the entry for the version being tagged, and the README's
   Status says what the release has and has not been run against.

## 4. Publish from fresh history

As for artio-connect — the directory's own history made the repository root,
or a fresh start:

```sh
git clone --no-local /path/to/artio-ingest artio-hana-publish
cd artio-hana-publish
git filter-repo --subdirectory-filter artio-hana
# then apply step 2 on top, and commit it signed off
```

```sh
mkdir artio-hana-publish && cd artio-hana-publish
cp -R /path/to/artio-ingest/artio-hana/. .
# apply step 2
git init -b main && git add -A && git commit -s -m "artio-hana v0.1.0"
```

Check it builds alone, with no sibling directories (`CI=1 sh ci/check.sh`),
push `main`, and wait for CI.

## 5. Tag

```sh
git tag -s v0.1.0 -m "artio-hana v0.1.0"
git push origin v0.1.0
GOPROXY=https://proxy.golang.org GOFLAGS=-mod=mod \
  go list -m github.com/xogtatech/artio-hana@v0.1.0
```

## 6. In Artio Ingest

artio-extract requires both modules. Once both tags resolve, drop its two
replaces, require `artio-connect v1.0.0` and `artio-hana v0.1.0`, and
`go mod tidy`. The in-tree artio-hana keeps its replace until then, so
development continues against the in-tree contract.
