# Compatibility

What can run with what. This file exists so an operator upgrading does not
have to guess, and so "supported" has a version attached rather than being a
vibe. It is updated whenever any of these boundaries move.

## Contract format

| Contract `version` | Read by | Notes |
|---|---|---|
| 1 | snook-run ≥ first release | The only version. A v2 will be added only when a breaking change forces it, and readers of v1 keep working for one full minor cycle after that. |

## Engine capabilities (what validates what)

Contract validation is capability-gated: a contract naming a feature the
executing engine lacks is refused at authoring/validate time, never at run
time. Current defaults:

| Capability | Default | Enabled by |
|---|---|---|
| iceberg destinations | always on | — |
| delta destinations | **off** | `-allow-delta` on `snook-run validate/run`, and only meaningful against a loader built with `-tags delta` |
| dlp.luhn_scan | **off** | not implemented in any build yet; the schema field stays reserved |

Column-level `luhn: true` on fpe tokenization columns is honoured by
snook-tokstage ≥ the release that introduced `Column.Luhn`; older engines
refuse the contract loudly rather than silently ignoring the flag.

## Cross-binary protocol surfaces

These change rarely and are pinned by golden tests on both sides:

| Surface | Producer → consumer | Stability |
|---|---|---|
| Extract manifest (`*.manifest.json`) | snook-extract → snook-ship, snook-load | Fields additive only; consumers ignore unknown keys |
| Ingest manifest | snook-load internal | Not a cross-binary interface |
| Fingerprint (schema) | contract → extract → load | Byte-for-byte canonical; changing it reads as drift by design. See `TestFingerprintGoldenParity` and the Python parity suite |
| Governance bundle / lineage facets | snook-run → collectors | OpenLineage facet shapes; additive |
| Tokenization vault API | tokclient → snook-custody | mTLS + bearer; custody documents its own compatibility separately |

## Dependency floors

| Dependency | Floor | Why this floor |
|---|---|---|
| Go | 1.23 (snook-run), 1.25 elsewhere | Per-module `go.mod` is authoritative |
| iceberg-go | v0.6.0 | Pre-1.0 upstream; every call site is isolated in `internal/ice` behind `// SEAM:` markers — upgrade by fixing one file |
| gomainframe | v1.0.3+ | Strict packed-decimal sign validation landed in v1.0.3; earlier versions decode digit sign nibbles as positive values |
| arrow-go | v18 | Shared with iceberg-go's pin; do not bump independently |

## Known coexistence rules

- A loader built with `-tags delta` cannot be the same binary as the Iceberg
  loader (Arrow Flight.proto collision). Ship them as separate artifacts;
  contracts say which one they mean.
- snook-custody must be ≥ the tokclient talking to it; the client assumes
  idempotent assignment under retry, which early vault prototypes did not
  guarantee.
