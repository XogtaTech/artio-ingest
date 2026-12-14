# Changelog

## Unreleased

### Upgrade notes

- **Installed connectors run sandboxed on Linux, and can be required to be
  signed.** artio-extract now uses artio-connect's connector trust (pinned
  to its pre-release commit; re-pin to the tag before release). With
  `ARTIO_CONNECTORS_TRUSTED_KEYS` set, an unsigned or altered connector is
  refused before it runs. On Linux, a connector that reads files outside
  its own directory (a TLS CA file its options name, say) now needs
  `ARTIO_CONNECTORS_SANDBOX_READ`, or `ARTIO_CONNECTORS_SANDBOX=off`.
  `ARTIO_CONNECTORS_ALLOW` is unchanged. See "Connectors and what they are
  trusted with" in `artio-extract/README.md`.

- **Breaking: secrets are read from files by default.** A secret `NAME` is
  read from the owner-only file (mode 0400 or 0600) that `NAME_FILE` names. A
  secret supplied as the plain environment variable `NAME` is now refused at
  startup, with an error that names `NAME`, asks for `NAME_FILE` and names the
  opt-in. **One-line opt-out:** run with `-allow-env-secrets`, or set
  `ARTIO_ALLOW_ENV_SECRETS=1`. Opted in, each variable used is warned about
  once.
  - Covered: a contract's or catalogs file's `env:NAME` references (artio-run,
    artio-etl through artio-secrets, the authoring API), the Vault, AWS
    Secrets Manager and Azure Key Vault backends' own secrets
    (`VAULT_TOKEN`, `VAULT_SECRET_ID`, `AWS_SECRET_ACCESS_KEY`,
    `AWS_SESSION_TOKEN`, `AZURE_CLIENT_SECRET`), artio-extract's
    `ARTIO_FPE_KEY`, `ARTIO_KEYRING_AUTH`, `ARTIO_VAULT_AUTH` and credential-
    bearing `ARTIO_S3_PROPS` / `ARTIO_ADLS_PROPS`, artio-load's
    `ARTIO_UNITY_TOKEN` and `ARTIO_UNITY_CLIENT_SECRET`, artio-ship's
    `--bypass-vault` credentials, and the authoring API's `ARTIO_SESSION_KEY`,
    `ARTIO_OIDC_CLIENT_SECRET` and a connection's `dsn_env`.
  - `NAME` and `NAME_FILE` both set is refused in every mode.
  - `-require-secret-files` and `ARTIO_REQUIRE_SECRET_FILES` are accepted and
    are the default now; given together with the opt-in, they win.
    `ARTIO_ALLOW_ENV_SECRETS` with a value that is not a boolean is an error.
  - The authoring API runs under uvicorn and takes the opt-in only as
    `ARTIO_ALLOW_ENV_SECRETS=1`.
  - Not covered, and cannot be: a variable a library or child tool reads for
    itself (`PGPASSWORD`, the AWS and Azure SDKs' own variables,
    `OTEL_EXPORTER_OTLP_HEADERS`), and the values artio-run hands its own
    children (`PARQ_DSN`, `CLOUDCOPY_AUTH`, `PUSHPARQ_CATALOG_PROPS`), which
    it resolved under this rule first.
- The commands in this repository require artio-secrets at a pseudo-version of
  this change; a release pins them to the artio-secrets tag.
- The platform demo writes its secrets to `.state/secrets/` and hands them
  over as `NAME_FILE` (`deploy/platform-demo/secret-files.sh`). It needs the
  matching releases of Artio Keyring, Artio Custody, Artio Orchestra, Artio
  DR and artio-etl, which read secrets the same way.
