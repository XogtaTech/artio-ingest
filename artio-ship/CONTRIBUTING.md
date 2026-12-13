# Contributing to artio-ship

Thank you for contributing to artio-ship, part of Artio. Contributions are
accepted under the repository's Business Source License 1.1 (see LICENSE at
the repository root).

## Development setup

```bash
git clone https://github.com/xogtatech/artio-ingest
cd artio-ingest/artio-ship
./scripts/bootstrap.sh   # downloads deps, runs tests, builds native binary
```

## Adding a cloud provider

Each provider lives in `internal/provider/<name>/`. It must implement the
`provider.Provider` interface — six methods:

| Method | Purpose |
|---|---|
| `Name()` | Returns the provider's canonical `provider.Name` constant |
| `VaultFields()` | Lists KV v2 field names to fetch for a given auth method |
| `BuildCredentials()` | Assembles typed credentials from raw Vault data |
| `BuildDestURL()` | Constructs the destination URL for the transfer backend |
| `BuildManifestURL()` | Constructs the manifest trigger URL |
| `Env()` | Returns env vars to inject into the backend subprocess |
| `ValidateConfig()` | Checks provider-specific required fields |

Self-register in `init()`:
```go
func init() {
    provider.Register(provider.MyCloud, func() provider.Provider {
        return &MyCloudProvider{}
    })
}
```

Add a blank import in `cmd/artio-ship/main.go` to trigger registration.

## Security requirements

Every credential field must be `[]byte`, never `string`. Call `creds.Zero()`
via `defer` immediately after obtaining credentials. Never log credential
values — `SecureLogger` redacts known patterns but defence-in-depth means
never constructing a string with a credential in the first place.

## Tests

- Aim for 100% line coverage on provider URL builders and credential extraction
- Use `net/http/httptest` for Vault mock — no external dependencies
- Use the `TestHelperProcess` subprocess pattern for backend tests
- Run `make test` before submitting

## Code style

- `go fmt` and `go vet` must pass
- `golangci-lint run ./...` must pass
- Copyright header on every new file:
  ```
  // Copyright 2026 Xogta Technologies Limited
  // SPDX-License-Identifier: BUSL-1.1
  // Licensed under the Business Source License 1.1; see LICENSE at the repository root.
  ```

## Submitting changes

1. Fork the repository
2. Create a feature branch: `git checkout -b feature/oracle-cloud-provider`
3. Make your changes with tests
4. Run `make ci` — all checks must pass
5. Open a pull request against `main`

## Reporting security issues

Please do **not** open public issues for security vulnerabilities.
Email security@xogtatech.com with a description and reproduction steps.
