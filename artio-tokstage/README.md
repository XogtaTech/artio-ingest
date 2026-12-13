# artio-tokstage

In-stream protection: the tokenization stage that sits inside artio-extract's
pipeline, so a protected column never exists in cleartext on disk. Values are
transformed in memory, ahead of the writer. The stage is handed the
contract's `tokenization.columns` verbatim (`Column`: `name`, `class`,
`mode`, `tweak_scope`, `luhn`, `mask_keep_last`, `subject_column`,
`subject_type`, `determinism`, `on_unavailable`), and what it did is
recorded in the run manifest as `Stats`.

## Modes

- **fpe**: FF1 format-preserving encryption (NIST SP 800-38G), embedded and
  stateless, keyed by the deployment (artio-extract reads `ARTIO_FPE_KEY`
  from the owner-only file `ARTIO_FPE_KEY_FILE` names, a 256-bit AES key as
  64 hex characters; shorter keys are refused, and so is the plain variable
  unless the operator opts in with `-allow-env-secrets`). Digits stay digits, letters stay letters, separators stay
  put, so downstream format validation keeps passing. The tweak is derived
  from `tweak_scope` (`column` by default; wider scopes opt in to linkage).
  Optional `luhn` keeps the check digit valid across encryption (recomputed,
  not enciphered); a non-digit value on a Luhn column is refused rather than
  silently dropping the guarantee. Values below FF1's minimum domain fail
  the run rather than produce something that only looks encrypted.
- **vault-token**: irreversible surrogate tokens from a licensed artio-custody
  endpoint, through `tokclient`. Requires that endpoint; a contract asking
  for it with no vault refuses to run rather than write the column in the
  clear. `luhn` on a vault column is a contract error.
- **encrypt**: the value sealed under its subject's own key by a `KeyVault`
  (Artio Keyring, a separate repository; artio-extract wires it from
  `ARTIO_KEYRING_URI`). The contract must name `subject_column`,
  `subject_type` and `determinism` (`none` or `subject`); `on_unavailable`
  is `fail` by default or `skip`, and skipping never substitutes another
  mode. Applied through `ApplyColumnWithSubjects`.
- **pseudonymize**: keyed HMAC-SHA256 under a key derived from the fpe key
  and the column's tweak, rendered as `psn_` and twenty hex characters;
  joinable wherever the scope is shared.
- **mask**: alphanumerics replaced, separators kept, the last
  `mask_keep_last` characters (0 to 32) left visible; a `pci` column may keep
  at most four.
- **none**: classified and deliberately not protected; recorded nowhere.

## Shape

```go
s, _ := tokstage.New(tokstage.Options{Dataset: ..., Columns: cols, Key: key, Vault: v, KeyVault: kv, Workers: n})
out, err := s.ApplyColumnCtx(ctx, "PAN", values, present)
```

Column-at-a-time: the vault's interface is a batch, so values are windowed
client-side and resolved in as few round trips as the budget allows. FPE
maps locally, fanned out over `Workers` goroutines (default 2, capped at
GOMAXPROCS), and ignores ctx; the vault and key-vault calls honour it. Safe
for concurrent use: one stage serves every parallel extract writer.

`tokclient` is the artio-custody batch client and ships here even though
the vault is the paid add-on. It fails closed by rule: an unreachable vault,
a request past its timeout, or a response of the wrong length aborts the
run. Requests carry up to `Window` (10,000) values, `DefaultConcurrency` is
2, and retries stop after `MaxAttempts` (6). The endpoint path is a setting
(`DefaultPath` is `/v1/batch/tokenize`; the gateway proxies `/v1/tokenize`).
It reports how much of a run was assignment and how much was lookup when
the endpoint says.

`fpe` runs a power-on known-answer self-test that gates `New`
(`SelfTestStatus`), and reports whether the Go Cryptographic Module is in
FIPS mode (`ModuleEnabled`, build with `GOFIPS140=v1.0.0`) separately from
whether FF1 itself sits in a validated boundary (`FIPSValidated`, currently
false).

## Tests

`go test ./...`: FF1 against the NIST vectors (`fpe/ff1_test.go`), the
frozen-vector regression, Luhn, tweak scopes, self-test and FIPS status,
the text operators, encrypt ordering, vault fail-closed behaviour,
concurrency, benchmarks. The crypto is deterministic; there are no nonces
to misuse. `go.mod` has no requirements and no `replace`: the module builds on
its own with the standard library, and the interfaces above are how Artio
Keyring stays out of the import graph.

## Cost

Measured on a 12-core M4 Pro, Go 1.26, `go test -bench . -benchmem`
(`bench_test.go`), before and after the 2 November 2026 pass over the
cipher's hot path:

| | before | after |
|---|---|---|
| FF1 alone, 9 digits | 1,219 ns, 11 allocs | 687 ns, 1 alloc (0 via `EncryptTo`) |
| `ApplyColumn`, FPE, 10k SINs | 1.40M values/s, 12 allocs/value | 2.31M values/s, 1 alloc/value |
| `ApplyColumn` overlapped on 12 cores | 3.8M values/s | 6.4M values/s |
| `ApplyColumn`, pseudonymize, 10k names | — | 14.1M values/s |

What changed, in order of effect: the CBC-MAC chaining value over P and the
fixed part of Q is computed once per call rather than once per round (three of
every four AES block calls were re-hashing the same bytes); the Feistel
arithmetic runs on machine words whenever a half fits one, which is every PAN,
SIN and phone number, with the `math/big` path kept for longer values and the
two held together by `TestFastPathMatchesBigPath`; the CBC-MAC XORs a block at
a time; `EncryptTo` writes into the caller's buffer; pseudonymize keeps one
HMAC per worker and resets it. The remaining allocation per value is the
output string.

None of this moves a run on its own. The extract is latency-bound in its
transform stage before it is CPU-bound here (see
`estate-lab/FINDINGS-retrieval.md`); what this buys is headroom on the source
machines once that stage is widened.
