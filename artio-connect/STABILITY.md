# artio-connect v1 stability policy

This policy applies from `v1.0.0`.

artio-connect is an interface other people implement. A change to it is a
change to every connector in existence and to every platform that runs them,
so the promise here is stronger than for an ordinary library: a connector
written against v1.0.0 compiles and behaves correctly against every later v1
release, without being touched.

## The module version is the contract version

There is no separate contract number. A connector does not declare one, and a
platform does not check one: what a connector was built against is the
artio-connect version in its `go.mod`, and the Go toolchain's minimal version
selection picks the one a platform is built with. Earlier pre-release builds
carried a `Contract` field on `Registration` and a `Version` constant; they
were removed before v1.0.0 because a value compiled into both sides of the
check could never fail it.

## What v1 promises

Semantic import versioning, and in particular:

- **`Source` is frozen.** Its three methods, their signatures and their
  documented meaning — text forms, absence, `io.EOF`, sticky errors,
  cancellation, `Close` semantics — do not change for the life of v1. No
  method is ever added to it, because adding one breaks every connector.
- **`Opener`, `Config`, `Registration`, `TablesRequest`, `KeysRequest`,
  `Table`, `TableKeys`, `Fixture`, `Row` and `TB` keep every field and
  signature they have.** Their fields may grow; none is removed or retyped.
- **New capability arrives as something optional:** an interface a `Source`
  may also implement (a platform discovers it with a type assertion and works
  without it), a new optional field on a struct (its zero value meaning what
  v1.0.0 did), or a new function. A connector that ignores the addition keeps
  working.
- **The text forms in the `Source` documentation are fixed.** A connector
  that writes a value in its documented form today is correct for all of v1.
  A form may be added for a type the list does not yet name.
- **`Register`, `Lookup`, `Kinds`, `Registered`, `Verify` and
  `VerifyRegistration` keep their signatures.** `ErrNoCredential` and
  `Config.ResolveCredential` keep their meaning.

## What may change in a minor or patch release

- **The conformance suite may get stricter**, when it was passing a connector
  that breaks a rule the documentation already states. That is a bug fix in
  the suite, not a change to the contract: the connector was already wrong.
  Each such change is called out in `CHANGELOG.md` with the rule it enforces,
  so a connector author whose test starts failing knows why.
- Error message wording, and documentation that clarifies without changing
  meaning.

The suite never gets stricter about something the documentation does not
say. A new rule is a change to the contract and needs a /v2.

## If there is ever a /v2

A `/v2` module path is a new import path, and a platform built with both would
otherwise have two registries — connectors registered with one invisible to
the other. So a `github.com/xogtatech/artio-connect/v2` must **bridge to the
v1 registry**: v2 imports v1, and a connector registered through either
version is visible to a platform that looks it up through either, adapted at
the boundary. Until that bridge exists and is tested, there is no v2.

## Supported Go versions

v1.0.0 requires Go 1.22 or newer. CI runs the floor and the newest stable
release. The floor follows the oldest Go release the Go team still supports
where practical; raising it requires a minor release and a note in
`CHANGELOG.md`, never a patch.

The module has no dependencies outside the standard library, and that is part
of the promise: a dependency added to an interface is a dependency added to
every connector.

## Security

Reports go privately to `security@xogtatech.com`; see `SECURITY.md`. A
conformance rule that passes a connector it should refuse is treated as a
security defect, because platforms rely on the suite before running somebody
else's connector against their data.
