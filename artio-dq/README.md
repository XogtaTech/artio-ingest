# artio-dq

Column-level data-quality checks over Arrow record batches and Parquet
files, evaluated before anything is committed. Shared by artio-extract
(in the stream, before tokenization) and artio-load (pre-commit gate over
files somebody else produced), so one implementation gives the same answer
wherever a rule runs.

## Checks

Column-scoped, and the only ones this package evaluates: `not_null`,
`accepted_values`, `accepted_range`, `matches_pattern`, `max_length`,
`unique`. `unique` accumulates across every file it is given, so the parts
of a parallel extract are checked as one set. `matches_pattern` compiles
with RE2 first and falls back to a backtracking engine (`regexp2`) for
lookaround, because the platform's own suggested card-number rule uses a
negative lookahead. A backtracking match is bounded at 1 s per value: one
that runs out of time fails the rule (or warns, with `on_fail: warn`), naming
the timeout, instead of counting as a mismatch or hanging the run.

The history-scoped rules, `row_count_min` and `row_count_delta_pct_max`,
are answered from the run manifests by artio-run and are deliberately
absent here: `Evaluate` skips them without opening a file.

Rules arrive as JSON on the contract's `dq.rules` block (`check`, `column`
or `columns`, `values`, `pattern`, `min`, `max`, `value`, `on_fail`).
`on_fail` defaults to `fail`; `warn` records the verdict without stopping
the run. A result is `pass`, `warn` or `fail` with a detail line that
carries at most three examples; `Failed(results)` says whether the batch
is rejected.

## Shape

```go
results, err := dq.Evaluate(paths, rules, open) // open is a dq.Opener; nil means LocalOpener

ev, _ := dq.NewBatchEvaluator(rules)  // nil when no column rule is declared
ev.Batch(rec)                          // per arrow.Record, safe for concurrent use
results := ev.Results()
```

`Evaluate` is the file path, used by artio-load. `BatchEvaluator` is the
streaming path, used by artio-extract's pipeline so the checks see source
values before tokenization and before there is a file. Both fold into the
same evaluators.

`Opener` abstracts where the bytes live: `LocalOpener` for files this
machine holds, `BytesOpener` wrapping anything that can produce bytes
(artio-load reads through the table's FileIO so object-store credentials
come from catalog config). Callers dispatch per file; see `mixedOpener` in
`artio-load/cmd/artio-load/dq.go`, which reads shards still held locally
from disk and already-landed ones through the table.

## Tests

`go test ./...` covers rule semantics, `unique` spanning parts, lookaround
patterns, the opener abstraction (bytes and local agree) and that a
row-count-only rule set opens nothing.
