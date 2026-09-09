# Installing the platform

    sh docs/install.sh [prefix]        # default /usr/local

That script is the procedure. This document explains what it does and what it
needs; it does not repeat the commands, because a document that repeats
commands drifts from them and the drift is invisible until somebody follows the
document on a machine that has never had this project on it.

`qualification/Dockerfile` runs `docs/install.sh` in exactly such a machine, so
a procedure that has stopped working stops that build.

## What it needs

A Go toolchain at or above the version `go.mod` declares, and **four
repositories checked out as siblings under one parent**:

    <parent>/
      snook/          this repository
      keyring/        envelope encryption; snook-extract's tokenizer uses it
      snooketl/       the transformation engine
      mainframego/    record framing; snook-decode reads copybook data with it

The modules find each other through `go.mod` `replace` directives pointing at
those paths, so no single repository builds on its own. That is a real property
of the layout rather than an accident of the installer, and the installer says
so with `MISSING_SIBLING` rather than letting the Go toolchain report it as a
missing package fifty lines later.

The list came out of a clean-environment build. `mainframego` was absent from
the first version of it: on a development machine every sibling is already
there, so an undocumented dependency costs nothing until the day somebody
installs from scratch. If a new `replace` is added, this list changes:

    grep -h '=> \.\./\.\./' snook/*/go.mod snooketl/go.mod

## What it installs

`snook-decode`, `snook-extract`, `snook-ship`, `snook-load`, `snook-run` and
`snook-etl` into `<prefix>/bin`. Everything else in the tree is a library or a
development tool.

The two extractor variants that need a vendor's C library — `-tags db2sql` and
`-tags odbcsql` — are deliberately not built. They fail on a machine without
that library, and a failure at install time for something most deployments do
not use would make the whole procedure look broken. See `docs/native-drivers.md`.

## Versions

Every binary answers `-version`, and the value is stamped at install time from
`git describe`, or from `SNOOK_VERSION` and `SNOOK_REVISION` for a build from a
tarball with no git to ask.

This matters more than it looks. The version reaches the `tool_version` field
of every manifest the platform writes, and before it was stamped that field
read `"dev"` in every chain-of-custody record this project had ever produced —
a record that can say which tool wrote it but not which build. The question a
custody record exists to answer is usually "does this run predate the fix", and
`"dev"` cannot answer it.

## Verifying an installation

    snook-run -version
    snook-load -version
    snook-extract -version
    snook-etl -version

Four lines naming the same version and revision is a complete installation. A
mixed set means a partial upgrade, which is the failure this check is for:
`snook-run` passes `-business-date` to `snook-load`, and an older `snook-load`
rejects it.
