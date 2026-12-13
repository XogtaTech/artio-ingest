# Compatibility

What can run with what. This file exists so an operator upgrading does not
have to guess, and so "supported" has a version attached rather than being a
vibe. It is updated whenever any of these boundaries move.

## Contract format

| Contract `version` | Read by | Notes |
|---|---|---|
| 1 | artio-run ≥ first release | The only version. A v2 will be added only when a breaking change forces it, and readers of v1 keep working for one full minor cycle after that. |

## Engine capabilities (what validates what)

Contract validation is capability-gated: a contract naming a feature the
executing engine lacks is refused at authoring/validate time, never at run
time. Current defaults:

| Capability | Default | Enabled by |
|---|---|---|
| iceberg destinations | always on | — |
| delta destinations | **off** | `-allow-delta` on `artio-run validate/run`, and only meaningful against a loader built with `-tags delta` |
| dlp.luhn_scan | **off** | not implemented in any build yet; the schema field stays reserved |

Column-level `luhn: true` on fpe tokenization columns is honoured by
artio-tokstage ≥ the release that introduced `Column.Luhn`; older engines
refuse the contract loudly rather than silently ignoring the flag.

## Cross-binary protocol surfaces

These change rarely and are pinned by golden tests on both sides:

| Surface | Producer → consumer | Stability |
|---|---|---|
| Extract manifest (`*.manifest.json`) | artio-extract → artio-ship, artio-load | Fields additive only; consumers ignore unknown keys |
| Ingest manifest | artio-load internal | Not a cross-binary interface |
| Fingerprint (schema) | contract → extract → load | Byte-for-byte canonical; changing it reads as drift by design. See `TestFingerprintGoldenParity` and the Python parity suite |
| Governance bundle / lineage facets | artio-run → collectors | OpenLineage facet shapes; additive |
| Tokenization vault API | tokclient → artio-custody | mTLS + bearer; custody documents its own compatibility separately |

## Dependency floors

| Dependency | Floor | Why this floor |
|---|---|---|
| Go | 1.26 (`artio-catalog`, `artio-dq`, `artio-legacyenv`, `artio-obs`, `artio-tokstage`); 1.26.11 (the commands, `artio-secrets`) | Per-module `go.mod` is authoritative. The commands sit at 1.26.11 because what they require does: `mainframeconv` and `artio-keyring/client` declare it, and so do the pinned versions of this repository's libraries until the pins move. CI builds every module with the newest Go 1.26 release |
| iceberg-go | the fork of v0.7.0 in `third_party/iceberg-go` | Pre-1.0 upstream; the patches and their upstream status are in `third_party/iceberg-go/PATCHES.md`. Call sites are isolated in `artio-load/internal/ice` behind `// SEAM:` markers |
| gomainframe | v1.1.0+ (pinned at a commit after v1.1.0) | Strict packed-decimal sign validation landed in v1.0.3; earlier versions decode digit sign nibbles as positive values |
| arrow-go | v18 | Shared with iceberg-go's pin; do not bump independently |

## Known coexistence rules

- A loader built with `-tags delta` cannot be the same binary as the Iceberg
  loader (Arrow Flight.proto collision). Ship them as separate artifacts;
  contracts say which one they mean.
- artio-custody must be ≥ the tokclient talking to it; the client assumes
  idempotent assignment under retry, which early vault prototypes did not
  guarantee.
