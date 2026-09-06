# snook-secrets

Credential references for contracts, and the scanner that keeps values out
of them. No dependencies.

| reference | where the credential lives |
|---|---|
| `env:NAME` | an environment variable (`NAME_PREVIOUS` is the version before the last rotation, if set) |
| `file:/path` | a file, trimmed (`/path.previous` likewise) |
| `vault:<mount>/data/<path>#<key>` | HashiCorp Vault KV v2; `vault:<mount>/<path>#<key>` completes to the same; the previous version is KV version N-1 (a destroyed one is skipped) |
| `awssm:<name or ARN>#<key>` | AWS Secrets Manager; `#key` selects a field of a JSON secret; the previous version is `AWSPREVIOUS` |
| `azkv:<vault>/<secret>[/<version>]` | Azure Key Vault; the previous version is the newest enabled one before current |

Every backend is configured from its platform's own variables. Vault:
`VAULT_ADDR` with `VAULT_TOKEN`, AppRole (`VAULT_ROLE_ID`, `VAULT_SECRET_ID`
or `VAULT_SECRET_ID_FILE`) or Kubernetes (`VAULT_K8S_ROLE`), plus
`VAULT_NAMESPACE`, `VAULT_CACERT` and `VAULT_SKIP_VERIFY`. AWS: `AWS_REGION`
(or `AWS_DEFAULT_REGION`) with static keys, the ECS/EKS container endpoint
or IMDSv2; `AWS_ENDPOINT_URL_SECRETS_MANAGER` for a private endpoint. Azure:
`AZURE_TENANT_ID` + `AZURE_CLIENT_ID` with `AZURE_CLIENT_SECRET` or
`AZURE_FEDERATED_TOKEN_FILE`, or managed identity (`IDENTITY_ENDPOINT`,
`AZURE_USE_MANAGED_IDENTITY`). `secrets.FromEnv()` builds a resolver with
whatever is present; a reference to a backend that is not configured fails
with `ErrNotConfigured` naming the variable.

## Rotation

`Resolve` returns the current value and, when the backend keeps one, the
previous version. `Use` runs a function with the value and, if it reports
`ErrRejected`, tries the previous version and then a fresh read, which
covers both a database that has not yet learned the new password and a
cache that has not yet learned the rotation; any other error is returned
at once, because a network failure is not a rotation. Values are cached
for `DefaultTTL` (five minutes) so a long-running process follows a
rotation without a restart. snook-run hands both versions to snook-extract
(`PARQ_DSN`, `PARQ_DSN_PREVIOUS`), which retries a refused login with the
previous one; that is the grace period, end to end.

## Scanner

`scan.Paths` reads YAML and JSON (`.yaml`, `.yml`, `.json`; `.git`,
`node_modules`, `vendor`, `dist` and virtualenvs are skipped) and reports a
literal in a credential field, a password in a connection URL, and the
token formats providers issue (AWS access keys, private keys, JWTs, Vault,
GitHub, Azure SAS, Slack, Google API keys). It matches field names on
whole segments: `auth_ref` and `api_token` count, `author_npi` and
`tokenization` do not. A reference, an env placeholder or a `<...>` /
`CHANGEME` / `{{...}}` stand-in passes. The report never repeats a value it
found. A line carrying a comment with `secrets:allow` is exempt, for a
fixture that genuinely holds a fake.

    cd snook-secrets && go run ./cmd/scan-secrets ../deploy/scale/artifacts/contracts   # exit 1 on a finding; -q, -ext
    snook-run scan-secrets <contract.yaml|dir>...    # the same, from the runner
    snook-run validate <contract.yaml>               # refuses a contract with a value in it

The `no secrets in contracts` CI job runs it on every push over the
contract directories under `deploy/`, `tests/liverun-artifacts` and
snook-run's testdata.
