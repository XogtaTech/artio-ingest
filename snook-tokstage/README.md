# snook-tokstage

In-stream protection: the tokenization stage that sits inside snook-extract's
pipeline, so a protected column never exists in cleartext on disk. Values are
transformed in memory, ahead of the writer. The stage is handed the
contract's `tokenization.columns` verbatim (`Column`: `name`, `class`,
`mode`, `tweak_scope`, `luhn`, `mask_keep_last`, `subject_column`,
`subject_type`, `determinism`, `on_unavailable`), and what it did is
recorded in the run manifest as `Stats`.

## Modes

- **fpe**: FF1 format-preserving encryption (NIST SP 800-38G), embedded and
  stateless, keyed from the environment (snook-extract reads
  `SNOOK_FPE_KEY`). Digits stay digits, letters stay letters, separators stay
  put, so downstream format validation keeps passing. The tweak is derived
  from `tweak_scope` (`column` by default; wider scopes opt in to linkage).
  Optional `luhn` keeps the check digit valid across encryption (recomputed,
  not enciphered); a non-digit value on a Luhn column is refused rather than
  silently dropping the guarantee. Values below FF1's minimum domain fail
  the run rather than produce something that only looks encrypted.
- **vault-token**: irreversible surrogate tokens from a licensed snook-custody
  endpoint, through `tokclient`. Requires that endpoint; a contract asking
  for it with no vault refuses to run rather than write the column in the
  clear. `luhn` on a vault column is a contract error.
- **encrypt**: the value sealed under its subject's own key by a `KeyVault`
  (Keyring, a separate repository; snook-extract wires it from
  `SNOOK_KEYRING_URI`). The contract must name `subject_column`,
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

`tokclient` is the snook-custody batch client and ships here even though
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
to misuse. `go.mod` requires `github.com/xogtatech/keyring/core`, replaced
with the sibling checkout at `../../keyring/core`, although no file in this
module imports it; the interfaces above are how Keyring stays out of the
import graph.
