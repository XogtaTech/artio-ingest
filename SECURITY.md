# Security policy

## Reporting a vulnerability

Email **security@xogtatech.com**. Please do not open a public issue for a
vulnerability.

Say what you found, where (file, command, endpoint or commit), how to reproduce
it, and what an attacker gains. A proof of concept helps but is not required.
We aim to acknowledge a report within 3 business days, keep you told as we
work on it, and agree a disclosure date with you. We credit reporters who want
to be credited.

There is no bug bounty: we cannot pay for reports.

## What is in scope

This repository's code, in the latest release ([CHANGELOG.md](CHANGELOG.md))
and on its `main` branch; fixes go into the next release:

- the commands `artio-decode`, `artio-extract`, `artio-ship`, `artio-load`
  and `artio-run`, and the libraries beside them (`artio-tokstage` and its
  `tokclient`, `artio-dq`, `artio-secrets`, `artio-obs`, `artio-catalog`);
- the authoring API and UI (`artio-ingest-api`, `artio-ingest-ui`);
- the fork of apache/iceberg-go in `third_party/iceberg-go`, for what this
  repository changed (see its `PATCHES.md`); a flaw in upstream code is
  better reported to Apache Iceberg as well;
- the installers under `release/`.

Of particular interest: a credential, card number or protected value reaching
a log, a manifest, a file or the command line; tokenization that does not fail
closed; a path the API's confinement lets out; authentication or
authorization bypass in the API; and anything that lets a contract run what
it should not.

## What is not

- The rigs under `deploy/` (the platform demo, the scale matrix, the
  benchmarks, the test beds). They run on one machine with demonstration
  passwords and certificates on purpose, and are not deployment manifests.
- Artio Custody, Artio Keyring and the other Artio parts: they have their own
  repositories, and reports for them go to the same address.
- What a connector executable does within what it is allowed: without
  trusted keys it is trusted as the platform binary is, and on Linux it is
  confined only as far as artio-connect's sandbox goes (see "Connectors and
  what they are trusted with" in `artio-extract/README.md`). In scope: an
  unlisted executable running while `ARTIO_CONNECTORS_ALLOW` is set, an
  unsigned or altered one running while `ARTIO_CONNECTORS_TRUSTED_KEYS` is
  set, and a sandboxed connector reaching what the README says it cannot
  (report sandbox escapes in artio-connect, which implements it).
- Findings that need an attacker who already controls the host or the account
  that runs the platform.

## Avro decoding

`artio-extract` decodes Avro with `github.com/xogtatech/avro/v2` v2.32.0, the
XogtaTech fork of `github.com/hamba/avro/v2` under its own module path,
required in `artio-extract/go.mod` (no `replace`). The fork carries fixes for the three advisories
against hamba v2.31.0: GO-2026-5046 (CPU exhaustion when an array or map block
count is huge), GO-2026-5047 (integer overflow: MinInt64 counts, overflowing
cumulative counts, negative block sizes) and GO-2026-5048 (unbounded map
allocation). `govulncheck` reports none of them, and the CI scan fails on any
reachable vulnerability.

The only place untrusted Avro is decoded is the Avro feed reader in
`artio-extract/internal/fileextract`, and it does not hand the library raw
bytes. [`github.com/xogtatech/avroguard`](https://github.com/xogtatech/avroguard),
our shared pre-validator (its README says which check answers which
advisory), parses the container header and every block itself, refusing a
block over 64 MiB stored or decompressed, more than 4,194,304 records in a block, a string or bytes value over 8 MiB, more
than 4,194,304 items in one array or map (summed across its blocks), nesting
deeper than 128 levels and schema text nested deeper than 512. It then walks
every datum in the block against the schema, so each count the library will
loop over has been checked (MinInt64 refused, sums bounded, items present in
the block's bytes, zero-width items capped at 1,048,576 per block) before the
library decodes it under a dedicated `avro.Config` behind a `recover`. The
feed reader additionally refuses map-typed schemas. Crafted inputs for each
advisory are in the library's own tests and fuzzer, and
`fileextract/avro_bounds_test.go` checks them against the feed reader's limits.

## Audits so far

All security testing of this code so far has been internal: our own reviews,
an internal pre-production penetration test and a local assessment, both in
September 2026 (`docs/preprod-pentest-2026-09-09.md`,
`docs/security-assessment-2026-09-09.md`),
`govulncheck` on every push and fuzzing nightly. No third party has audited it
and it holds no certification.
