# snook-secrets

Credential references for contracts, and the scanner that keeps values out
of them. No dependencies.

| reference | where the credential lives |
|---|---|
| `env:NAME` | an environment variable (`NAME_PREVIOUS` is the version before the last rotation, if set) |
| `file:/path` | a file, trimmed (`/path.previous` likewise) |
| `vault:<mount>/data/<path>#<key>` | HashiCorp Vault KV v2; `vault:<mount>/<path>#<key>` completes to the same; the previous version is KV version N-1 |
| `awssm:<name or ARN>#<key>` | AWS Secrets Manager; `#key` selects a field of a JSON secret; the previous version is `AWSPREVIOUS` |
| `azkv:<vault>/<secret>[/<version>]` | Azure Key Vault; the previous version is the newest enabled one before current |

Every backend is configured from its platform's own variables: `VAULT_ADDR`
with a token, AppRole (`VAULT_ROLE_ID`, `VAULT_SECRET_ID` or
`VAULT_SECRET_ID_FILE`) or Kubernetes (`VAULT_K8S_ROLE`); `AWS_REGION` with
static keys, the ECS/EKS container endpoint or IMDSv2; `AZURE_TENANT_ID` +
`AZURE_CLIENT_ID` with a secret or a federated token file, or managed
identity. `secrets.FromEnv()` builds a resolver with whatever is present;
a reference to a backend that is not configured fails naming the variable.

## Rotation

`Resolve` returns the current value and, when the backend keeps one, the
previous version. `Use` runs a function with the value and, if it reports
`ErrRejected`, tries the previous version and then a fresh read — which
covers both a database that has not yet learned the new password and a
cache that has not yet learned the rotation. Values are cached for
`DefaultTTL` (five minutes) so a long-running process follows a rotation
without a restart. snook-run hands both versions to snook-extract, which
retries a refused login with the previous one; that is the grace period,
end to end.

## Scanner

`scan.Paths` reads YAML and JSON and reports a literal in a credential
field, a password in a connection URL, and the token formats providers
issue (AWS keys, private keys, JWTs, Vault, GitHub, Azure SAS, Slack,
Google). It matches field names on whole segments — `auth_ref` and
`api_token` count, `author_npi` and `tokenization` do not — and never
repeats a value it found. A line ending in a comment with `secrets:allow`
is exempt, for a fixture that genuinely holds a fake.

    go run ./cmd/scan-secrets deploy/scale/artifacts/contracts   # exit 1 on a finding
    snook-run scan-secrets <contract.yaml|dir>...                # the same, from the runner
    snook-run validate <contract.yaml>                            # refuses a contract with a value in it

CI runs it on every contract directory in this repository on every push.
