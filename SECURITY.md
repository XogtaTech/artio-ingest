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

This repository's code, on its `main` branch (there are no tagged releases
yet, so `main` is the supported version):

- the commands `artio-decode`, `artio-extract`, `artio-ship`, `artio-load`
  and `artio-run`, and the libraries beside them (`artio-tokstage` and its
  `tokclient`, `artio-dq`, `artio-secrets`, `artio-obs`, `artio-catalog`,
  `artio-legacyenv`);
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
- A connector executable installed in the connectors directory: it is trusted
  as the platform binary is (see "Connectors and what they are trusted with"
  in `artio-extract/README.md`). A way for an unlisted executable to run while
  `ARTIO_CONNECTORS_ALLOW` is set is in scope.
- Findings that need an attacker who already controls the host or the account
  that runs the platform.

## Audits so far

All security testing of this code so far has been internal: our own reviews,
an internal pre-production penetration test and a local assessment, both in
September 2026 (`docs/preprod-pentest-2026-09-09.md`,
`docs/security-assessment-2026-09-09.md`),
`govulncheck` on every push and fuzzing nightly. No third party has audited it
and it holds no certification.
