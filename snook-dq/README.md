# snook-dq

Column-level data-quality checks over Parquet, evaluated before anything is
committed. Shared by snook-extract (pipeline stage) and snook-load (pre-commit
gate) — one implementation, so a rule means the same thing wherever it runs.

## Checks

Column-scoped: `not_null`, `accepted_range`, `accepted_values`,
`matches_pattern`, `max_length`. Aggregate (whole-file): `unique`,
`row_count_min`, `row_count_delta_pct_max` (compares against the previous
run's manifest, so a quiet source is normal and a vanished table is loud).

Rules arrive as JSON on the contract's `dq.rules` block; `on_fail` defaults to
`fail` — a rejected batch stops the load before any commit.

## Shape

```go
results, err := dq.Evaluate(paths, rules, open) // open is a dq.Opener
```

`Opener` abstracts where the bytes live: `LocalOpener` for files this machine
holds, `BytesOpener` wrapping anything that can produce bytes (snook-load reads
through the table's FileIO so object-store credentials come from catalog
config). Callers dispatch per file — see snook-load's `mixedOpener`.

## Tests

`go test ./...` — rule semantics, aggregate tier, opener abstraction.
