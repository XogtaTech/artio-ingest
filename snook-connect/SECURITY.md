# Security Policy

## Supported versions

`main` is where fixes land. Pre-1.0; the `Source` interface is stable in
intent but not yet under a compatibility promise.

## Reporting a vulnerability

**Email: security@xogtatech.com** (PGP available on request).

Please do not open a public issue for anything exploitable. We aim to
acknowledge within 3 business days and to publish a fix within 90 days.

## What counts here

This package is small and has no dependencies, so its own attack surface is
close to nothing. The security-relevant part is what it makes *other* people's
code do.

- **A conformance rule that passes a connector it should refuse.** The suite
  is what a platform relies on before running somebody else's connector
  against production data. A gap in `Verify` is a gap in everyone's review.
- **Unbounded behaviour the contract permits.** A connector that never returns
  EOF, or returns rows forever, must be caught by the suite rather than by the
  operator. `drainLimit` exists because it was not.
- **Anything in the contract that invites a value to be interpreted rather
  than carried.** Every value is text on purpose; a change that makes this
  package parse, evaluate or type-infer is one to argue about in public before
  it is written.

Out of scope: vulnerabilities in a third-party connector. Report those to
whoever wrote it — though if the conformance suite should have caught it, that
part is ours and we want to hear.
