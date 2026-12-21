# artio-secrets

Credential references for contracts, and the scanner that keeps values out
of them. No dependencies.

| reference | where the credential lives |
|---|---|
| `env:NAME` | the owner-only file `NAME_FILE` names; the plain variable `NAME` only when environment secrets are allowed (below). `NAME_PREVIOUS` is the version before the last rotation, read the same way |
| `file:/path` | a file, trimmed (`/path.previous` likewise) |
| `vault:<mount>/data/<path>#<key>` | HashiCorp Vault KV v2; `vault:<mount>/<path>#<key>` completes to the same; the previous version is KV version N-1 (a destroyed one is skipped) |
| `awssm:<name or ARN>#<key>` | AWS Secrets Manager; `#key` selects a field of a JSON secret; the previous version is `AWSPREVIOUS` |
| `azkv:<vault>/<secret>[/<version>]` | Azure Key Vault; the previous version is the newest enabled one before current |

Every backend is configured from its platform's own variables. Vault:
`VAULT_ADDR` with `VAULT_TOKEN_FILE`, AppRole (`VAULT_ROLE_ID`,
`VAULT_SECRET_ID_FILE`) or Kubernetes (`VAULT_K8S_ROLE`), plus
`VAULT_NAMESPACE` and `VAULT_CACERT`; the Vault's certificate and name are
always verified, and `VAULT_SKIP_VERIFY=true` is refused. AWS: `AWS_REGION`
(or `AWS_DEFAULT_REGION`) with static keys (`AWS_ACCESS_KEY_ID`,
`AWS_SECRET_ACCESS_KEY_FILE`, `AWS_SESSION_TOKEN_FILE`), the ECS/EKS container endpoint
or IMDSv2; `AWS_ENDPOINT_URL_SECRETS_MANAGER` for a private endpoint. Azure:
`AZURE_TENANT_ID` + `AZURE_CLIENT_ID` with `AZURE_CLIENT_SECRET_FILE` or
`AZURE_FEDERATED_TOKEN_FILE`, or managed identity (`IDENTITY_ENDPOINT`,
`AZURE_USE_MANAGED_IDENTITY`). `secrets.FromEnv()` builds a resolver with
whatever is present; a reference to a backend that is not configured fails
with `ErrNotConfigured` naming the variable.

## Links to the secret stores

The store holds Artio's credentials, so the link to it follows the rule for
Artio's own links (`endpoint.go`), however the backend is built: through
`FromEnv` or as a struct literal (`&secrets.Vault{...}`, `&secrets.AWS{...}`,
`&secrets.Azure{...}`).

- `VAULT_ADDR`, `AWS_ENDPOINT_URL_SECRETS_MANAGER`, `AZURE_AUTHORITY_HOST`
  and `AZURE_KEYVAULT_ENDPOINT` are https, certificate and host name
  verified. Plain http is refused before any credential is used, except to
  a loopback address (127.0.0.0/8, ::1, localhost) with
  `ARTIO_ALLOW_LOOPBACK_HTTP=1`, for an emulator on one host, warned on
  stderr. The cloud metadata and managed-identity endpoints
  (169.254.169.254, the ECS/EKS container endpoint, `IDENTITY_ENDPOINT`)
  are the platform's own, set by it, and are reached as it serves them.
- `HTTPS_PROXY`/`NO_PROXY` are honoured by every client here (`proxy.go`,
  kept identical with the copies in artio-ship, artio-run, artio-extract,
  artio-tokstage, artio-load and artio-obs, and tested against the
  estate's vectors, [docs/PROXY.md](../docs/PROXY.md)): https goes through a CONNECT tunnel with
  TLS verified against the store's own name, never the proxy. Loopback,
  link-local and metadata addresses (169.254.0.0/16, fe80::/10,
  `metadata.google.internal`, `fd00:ec2::254`, `fd00:ec2::23`) and the in-cluster
  Kubernetes API are always direct, so a token request to instance
  metadata never reaches a proxy. A malformed proxy variable is refused,
  naming it; a proxy in use is announced once on stderr, credentials
  redacted.
- `VAULT_SKIP_VERIFY=true` is refused by every Vault client in this
  repository, not ignored: set `VAULT_CACERT` to the CA instead.
- A redirect is followed only to the same scheme, host and port
  (`secrets.SameOrigin`). A request to a secret store carries a token in a
  header (`X-Vault-Token`, `X-Amz-Security-Token`, `X-IDENTITY-HEADER`) or a
  credential in its body (an AppRole `secret_id`, a client secret), and Go's
  client replays custom headers, and a 307/308 body, to wherever a redirect
  points; a redirect to another host, https or not, or to another port, is
  refused, naming both ends. Point `VAULT_ADDR` at the address that serves
  requests (the cluster's load balancer, or the active node; Vault standbys
  forward requests by default rather than redirect).

## Secrets come from files

Every secret this module reads from the environment, whether a contract's
`env:NAME` or a backend's own token, is read by package `secretenv`: from
the file `NAME_FILE` names (a regular file, mode 0400 or 0600), and from the
plain variable `NAME` only when the operator opts in with
`-allow-env-secrets` or `ARTIO_ALLOW_ENV_SECRETS=1`. Opted in, each variable
used is warned about once. Not opted in, a secret supplied as `NAME` is a
startup error that names `NAME`, asks for `NAME_FILE` and names the opt-in.
`NAME` and `NAME_FILE` both set is refused in either mode.

Owner-only means, on Unix, that the mode gives group and other nothing. On
Windows, which has no mode bits, it is read from the file's access control
list: the file is refused if an allow entry gives read, write or
permission-changing access to any account other than its owner, the account
running the process, LocalSystem or Administrators (or if it has no ACL at
all). A file under the user's profile normally passes as it is; one under a
shared directory such as `C:\ProgramData` usually inherits `Users` and is
refused, with an `icacls` command in the error that fixes it.
`-require-secret-files` and `ARTIO_REQUIRE_SECRET_FILES` are still accepted;
they are the default now, and win over the opt-in when both are given. A
switch that is not a boolean is an error. Commands register both flags with
`secretenv.AddFlags`; a process that does not gets the mode from the
environment alone.

What it cannot reach is a variable a library reads for itself: `PGPASSWORD`
read by a Postgres driver, `AWS_SECRET_ACCESS_KEY` read by the AWS SDK inside
another client, `IDENTITY_HEADER` and `AWS_CONTAINER_AUTHORIZATION_TOKEN`
put there by the cloud platform. Those are outside this rule.

## Rotation

`Resolve` returns the current value and, when the backend keeps one, the
previous version. `Use` runs a function with the value and, if it reports
`ErrRejected`, tries the previous version and then a fresh read, which
covers both a database that has not yet learned the new password and a
cache that has not yet learned the rotation; any other error is returned
at once, because a network failure is not a rotation. Values are cached
for `DefaultTTL` (five minutes) so a long-running process follows a
rotation without a restart. artio-run hands both versions to artio-extract
(as the owner-only files `PARQ_DSN_FILE` and `PARQ_DSN_PREVIOUS_FILE`
name), which retries a refused login with the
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

    cd artio-secrets && go run ./cmd/scan-secrets ../deploy/scale/artifacts/contracts   # exit 1 on a finding; -q, -ext
    artio-run scan-secrets <contract.yaml|dir>...    # the same, from the runner
    artio-run validate <contract.yaml>               # refuses a contract with a value in it

The `no secrets in contracts` CI job runs it on every push over the
contract directories under `deploy/`, `tests/liverun-artifacts` and
artio-run's testdata.
