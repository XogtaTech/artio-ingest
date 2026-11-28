# Local security assessment — 2026-09-09

This is a source-assisted, isolated security assessment, not certification of a
live deployment or a claim that the entire platform is vulnerability-free.
Only synthetic secrets and loopback test servers were used. No customer data,
live cloud resources, production directories, or production LDAP were tested.
The website was excluded. Changes are uncommitted pending owner review.

## Reproduced findings and remediation

### High: LDAP credentials sent to an unverified directory

The authoring API's LDAP client defaulted to `CERT_NONE`; a local fake LDAP
server with an untrusted certificate, or a certificate for the wrong host,
received a bind and could authenticate arbitrary credentials. `ldap://` also
performed a bind without requiring StartTLS.

The client now requires certificate-chain and hostname validation. `ldaps://`
uses TLS immediately; `ldap://` requires StartTLS before binding, with no
cleartext fallback. Referral following is disabled, username DN components are
escaped, empty credentials are rejected, and connections are unbound on exit.

**Deployment change:** directories must offer LDAPS or StartTLS. For a private
CA, set `ARTIO_LDAP_CA_CERTS` to the PEM CA bundle; otherwise system trust is
used. The certificate must match the configured hostname. HTTP Basic also
requires HTTPS between browsers and the API when it is not restricted to a
trusted local development environment. Set `ARTIO_COOKIE_SECURE=true` behind
HTTPS. Do not expose `ARTIO_AUTH=none` as a shared network service.

**Update, same day:** that last sentence is now enforced rather than advised.
`ARTIO_AUTH=none` refuses any request whose peer is not loopback, because a
rule with no mechanism holds only while everyone remembers it, and the way
this one stops holding needs nobody to make a mistake — a container binds
0.0.0.0 because that is what containers do, and the default goes on meaning
"no authentication" while quietly ceasing to mean "loopback". What it would
have served is the home directory: with no `ARTIO_BROWSE_ROOTS` set,
`browse.roots()` is `~` and the working directory, and the API lists and
samples file contents inside its roots. A deployment that means to serve the
network unauthenticated sets `ARTIO_ACCEPT_UNAUTHENTICATED_NETWORK=true` and
has said so in a string somebody can grep for.

Tests: `artio-ingest-api/tests/test_auth_security.py`, including a real loopback TLS
handshake, an LDAP bind response, and a trusted-directory positive control.

### High: protection requests followed redirects outside configured endpoints

Local fake services redirected protection requests to a second listener.
HTTP 307/308 replayed request bodies; other redirect codes could also forward
authentication headers or accept responses from an unauthorized endpoint.
Go's default redirect handling is not a sufficient boundary for PANs, PII,
restricted capabilities, or bearer credentials.

Redirects are now refused by the Artio Keyring encrypt/decrypt client, Artio Ingest
tokenization client, Artio Custody gateway, tokenize-to-vault store client, and
Artio Custody filetokenize/fileexport HTTP clients. Custom transports and mTLS are
preserved; supplied HTTP clients are copied rather than mutated.

**Deployment change:** configure the final service URL directly. HTTP-to-HTTPS
or migration redirects are no longer accepted on these protection calls.
These restrictions do not change unrelated Vault HA or catalog routing.

Tests: the affected packages' `redirect_security_test.go` files, covering
301/302/303/307/308 where applicable, default and supplied HTTP clients,
encryption/decryption, and PAN cleanup after a refused store.

### Medium: credentials and protected data copied into diagnostics

Malformed JDBC URLs and a real pgx configuration error exposed synthetic
credentials. JDBC lineage also fell back to the original URL on parse failure
and could retain semicolon-style credentials. These paths now avoid raw URLs
and driver text; database read failures expose a safe operation/category.
Cancellation and deadline errors retain their standard identities. Credential
rotation still examines the original error internally before sanitization.

OIDC exchange errors no longer copy arbitrary provider exception text into an
unauthenticated HTTP response. Artio Keyring/tokenization HTTP error bodies no longer
enter ordinary error strings: a proxy can echo request data even when the real
backend normally does not. Artio Keyring's erased-subject structured field remains
available for authorized remediation, but its generic error string omits the
subject identity. Treat structured error fields as sensitive data too.

Tests: `artio-etl/internal/sources/credential_security_test.go`, the authentication
security tests, and protection-client error-response regressions.

## Build security

The installed default Go executable was 1.26.5. A local `govulncheck` scan
identified reachable standard-library vulnerabilities fixed in 1.26.6.
The reported IDs were GO-2026-6218 (URL path complexity), GO-2026-6090
(TLS handshake message limits), GO-2026-5972 (ASN.1 recursion), and
GO-2026-5026 (IDNA/Punycode validation).
Affected edited modules/workspaces and the SASL transport select Go 1.26.8
through toolchain directives, retaining their existing language minimums.
Do not override this with `GOTOOLCHAIN=local` on an older compiler. Library
toolchain preferences do not govern downstream consumers: release builds and
integrators must independently use a patched Go toolchain. Rebuild existing
binaries; source changes do not patch already-deployed executables.

## Verification results

- 16 authentication tests passed, including real loopback LDAP TLS and OIDC
  authorization-code round trips. No external identity provider was contacted.
- Race-enabled suites passed for Artio Keyring client/API, Artio Ingest tokenization,
  Artio Custody gateway/store/file commands, ArtioETL sources/runner/spill, and Thrift
  SASL. The concurrent owner-authored spill change was left intact.
- Post-fix `govulncheck` reported no reachable vulnerabilities in the scanned
  Artio Keyring client/API, Artio Custody gateway/store client, Artio Ingest tokenization,
  ArtioETL source, Thrift SASL, and mainframe reader/copybook/decode packages.
  The SASL dependency graph still lists advisories in modules whose affected
  packages/symbols were not used; this is not a dependency-wide clean report.
- Ten-second fuzz campaigns passed for mainframe framing (17,953 executions)
  and copybook parsing (1,440,063 executions). These are bounded probes, not
  exhaustive parser verification or proof of denial-of-service resistance.

## Assessment limits and follow-up

- This pass focused on authentication, protection HTTP clients, and diagnostic
  boundaries. It is not exhaustive coverage of every connector or dependency.
- Review of Artio Orchestra candidates found same-project downstream resolution and
  later governance-handoff cleanup; neither was changed without a valid exploit.
- Explicit SQL authoring is a privileged capability, not a sandbox. Give source
  connections read-only, narrowly scoped database roles and restrict who can
  author contracts or connection settings.
- TLS termination, network segmentation, service identities, directory policy,
  cloud IAM, Kubernetes admission, and stored artifact permissions need tests
  in the actual customer deployment. They were not exercised here.
- Provider-specific redirect behavior (including Vault HA), TLS options,
  arbitrary third-party errors, file parsers, Java/Spark execution, and
  archive code require further targeted assessment. No clean bill of health
  is implied for untested paths.
- If affected deployments existed, review access to past logs/manifests and
  rotate potentially exposed credentials according to the owner's incident
  process. No live credentials were accessed or rotated by this assessment.
