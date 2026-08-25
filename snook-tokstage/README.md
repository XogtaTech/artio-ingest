# snook-tokstage

In-stream protection: the tokenization stage that sits inside snook-extract's
pipeline, so a protected column never exists in cleartext on disk — values are
transformed in memory, ahead of the writer.

## Modes

- **fpe** — FF1 format-preserving encryption (NIST SP 800-38G), embedded and
  stateless, keyed from the environment. Digits stay digits, separators stay
  put, so downstream format validation keeps passing. Optional `Luhn` flag
  keeps the check digit valid across encryption (recomputed, not enciphered);
  non-digit values on a Luhn column are refused rather than silently dropping
  the guarantee.
- **vault-token** — irreversible random tokens from a licensed snook-custody
  endpoint. Requires that endpoint; refuses to run "in the clear" without it.

## Shape

```go
s, _ := tokstage.New(tokstage.Options{Dataset: ..., Columns: cols, Key: key})
out, err := s.ApplyColumnCtx(ctx, "PAN", values, present)
```

Column-at-a-time: the vault's interface is a batch, so values are windowed
client-side and resolved in one round trip. FPE maps locally and ignores ctx;
the vault call honours it. Safe for concurrent use — one stage serves every
parallel extract writer.

## Tests

`go test ./...` — FF1 against NIST vectors (`fpe/fips_test.go`), frozen-vector
regression, concurrency, benchmarks. The crypto is deterministic; there are no
nonces to misuse.
