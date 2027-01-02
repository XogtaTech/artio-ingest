# Binary releases

Customers get binaries, never source. This directory is how they get them.

| File | Runs where | What it does |
|---|---|---|
| `package.sh` | a release machine with the four sibling checkouts | Cross-compiles the tools for every platform, archives them and writes `SHA256SUMS` |
| `install.sh` | the customer's host, usually as `curl ... \| sh` | Downloads, verifies and installs one platform's archive |

## Cutting a release

Before the tag, on the commit that gets it, and the commit is noted with the results:

- The security checks are green, and so are `ci.yml`, `estate-kms.yml` and `nightly.yml`, each
  started by hand on main. A run by hand has every job, also those that a pull request or a push skips.
- **`ci/mac.sh` is green on a Mac.** This is required, and no workflow runs it:
  it tries what an operator runs on a Mac with the tools macOS has. It takes
  some minutes and changes nothing there. No tag while it is red.

- **`qualification/vaults.sh` is green** on a Linux machine with Docker, with the releases of
  artio-custody and artio-keyring that this one is made with: half an hour or so.
  No workflow runs it either.

- **`qualification/transform.sh` is green** there too, with the rig up and the artio-etl release that
  this one is made with: a minute or two.

Then:

    ARTIO_VERSION=1.4.0 sh release/package.sh dist

It refuses to run if any of the four repositories has uncommitted changes, or
if `dist/1.4.0` already exists. Builds are `CGO_ENABLED=0 -trimpath -s -w`
(AIX `-w` only: on XCOFF the build information is found through the symbol
table `-s` removes, and `-w` alone gives the same size), and the script fails
if any binary still contains the build machine's path or carries build
information `go version -m` cannot read.

`ARTIO_VERSION` is artio-ingest's release: it names the channel directory and
the archives, and artio-ingest's tools report it. Each other tool reports its
own repository's release, the tag its sibling checkout is at, so artio-etl
in the 1.10.3 archives reports 1.7.4 (a sibling at no release tag is
refused). `XOGTA_COMPONENT_VERSIONS`, the list
`release/estate/package-estate.sh` takes, names a platform's versions:

    ARTIO_VERSION=1.10.3 XOGTA_COMPONENT_VERSIONS="artio-etl=1.7.4.1.0.0.0-1" sh release/package.sh dist

For a sibling that is still the release of its checkout's tag, or it is refused.

Every archive's `TOOL_VERSIONS` lists each tool and the version it reports,
and `install.sh` checks each tool against it.

`release/test/package-test.sh` builds every default target and checks each
binary's build information, stamp and `TOOL_VERSIONS`, then installs this
host's archive; `release/test/install-versions-test.sh` checks the installer
against stub tools. Both run in CI (`release channel`).

To publish a patch to an older line without making it the default, set
`ARTIO_SET_LATEST=no`.

## Publishing

Upload `dist/` as it is to the download host. `install.sh` expects exactly this
layout under its base URL:

    <base>/install.sh
    <base>/latest.txt                                    one line: the default version
    <base>/<version>/SHA256SUMS                          archives and inventories
    <base>/<version>/artio-<version>-<os>-<arch>.tar.gz
    <base>/<version>/artio-<version>-<os>-<arch>.BUILDINFO.txt

The default base URL is `https://downloads.xogtatech.com/artio`, set in
`install.sh`. Never overwrite a published `<version>/`: customers who
reinstall a version must get the same bytes.

The estate installer uses `https://downloads.xogtatech.com/estate` the same
way, with `xogta-<role>-<version>-linux-amd64.tar.gz` archives.

downloads.xogtatech.com is a subdomain of the company's web hosting. Its
files sit in `~/artio-downloads/` on the hosting account (`artio/` and
`estate/` under it), outside the website's `public_html`, which a site deploy
replaces. Upload a new version first and change `latest.txt` last, over SSH:

    tar -cf - 1.4.0 | ssh -p 65002 <account> 'cd ~/artio-downloads/artio && tar -xf -'
    ssh -p 65002 <account> 'cd ~/artio-downloads/artio/1.4.0 && sha256sum -c SHA256SUMS'

then upload `install.sh` and `latest.txt`. (macOS's `rsync` is openrsync,
which reports success here without copying anything.) The site's CDN caches
for a while, so purge it after changing `latest.txt`.

Each archive contains `bin/`, `BUILDINFO.txt`, `TOOL_VERSIONS`, `SHA256SUMS`,
`LICENSE`, `THIRD_PARTY_NOTICES.md`, `THIRD_PARTY_LICENSES.txt`, `VERSION` and
`etc/artio-production.env`, the production environment file (connector
signatures required, sandbox strict; see "Connectors and what they are
trusted with" in `artio-extract/README.md`). It contains no source.

`BUILDINFO.txt` is the resolved module inventory of every binary in `bin/`:
`go version -m` per binary (`release/buildinfo.sh`), so the Go version and
each dependency's version and sum come from the binary itself, not from a
source pin a module selection could have raised. Which Connect is inside the
shipped extractor:

    grep artio-connect BUILDINFO.txt

The archive's own `SHA256SUMS` covers `bin/*`, `BUILDINFO.txt` and `TOOL_VERSIONS`
(`sha256sum -c SHA256SUMS` inside the unpacked archive), and the inventory is
also published beside the archive and listed in the version's `SHA256SUMS`, so
it can be read before anything is downloaded and unpacked.

The estate archives (`release/estate/package-estate.sh`) carry the same
`LICENSE`, `VERSION`, `BUILDINFO.txt` and archive `SHA256SUMS` (a role with
no binaries says so in its inventory), each inventory is published beside
its archive, and under `notices/<repository>/` the LICENSE, NOTICE
and third-party notice files of every repository whose binaries or charts the
role ships, copied from the checkouts they were built from.

## Platform releases

This repository keeps its own semver releases. Artio is also released as one
platform, tagged on [artio](https://github.com/xogtatech/artio): `v1.0.0`
for GA, `v1.0.0.100` for its first service pack, `v1.0.0.101` for that
service pack's first cumulative hotfix. Every artifact of one platform drop
carries `<this repository's version>.<platform>.<service pack>-<build>`, the
way Cloudera Runtime's hadoop-common `3.1.1.7.3.1.700-158` does: v1.7.0 in Artio 1.0.0 GA, build 1, is `1.7.0.1.0.0.0-1`, and v1.8.0 in its first service pack (Artio 1.0.0.100) is `1.8.0.1.0.0.100-<build>`.
`-version` prints it: the link-time stamps (`artio-obs/version.Version`,
`main.version`) take any version string. `release/estate/package-estate.sh`
builds the platform's estate archives with `XOGTA_VERSION` set to the
platform (`1.0.0.0-1`) and `XOGTA_COMPONENT_VERSIONS` naming each
repository's full version, so every binary in an archive says which release
of its own repository it is. Go module tags (`artio-run/v1.7.0`) stay plain
semver: Go accepts no other.
The build number and every part's release are in the umbrella's
`platform.json`; `scripts/platform.py` there prints each full version.

## What the installer guarantees

- Nothing is installed unless the archive matches `SHA256SUMS`.
- Every tool runs, and reports the version the archive's `TOOL_VERSIONS`
  records for it, from the install directory before the live installation is
  changed (an archive without it, 1.4.0, needs every tool to report the
  archive's version). A wrong-architecture
  archive or a failed upgrade leaves the previous version in place.
- All tools switch together through `<install-dir>/current`.
- The version it replaced is kept for rollback, and older versions are removed.
- It does not overwrite a command it did not install, and `--uninstall` removes
  only a directory that looks like one of its installations.

## Not covered yet

`SHA256SUMS` comes from the same server as the archives, so it detects
corruption but not a compromised download host. Signing `SHA256SUMS`
(minisign or cosign, with the public key embedded in `install.sh`) would close
that gap.
