# Security Policy

## Supported versions

`main` is where fixes land. Pre-1.0, and not yet field-proven against a live
HANA — see the status note in the README before deploying it.

## Reporting a vulnerability

**Email: security@xogtatech.com** (PGP available on request).

Please do not open a public issue for anything exploitable. We aim to
acknowledge within 3 business days and to publish a fix within 90 days, sooner
for something being exploited.

## What counts here

This connector holds database credentials for an SAP system and issues SQL
against it. The credentials a HANA reader is given usually see far more than
the one table a pipeline was written for, so the blast radius of a defect here
is the ERP rather than the pipeline.

In scope, and taken seriously:

- **SQL injection through `location`.** It becomes part of `SELECT * FROM …`
  and no dialect has a placeholder for an identifier, so the identifier
  validation is a security control rather than input tidying. It is asserted
  against `statement()` directly, because a test that goes through `Open` can
  pass while the injection sails through to the server.
- **Credential disclosure.** A DSN carries the password. A driver that echoes
  what it was given turns a mistyped hostname into a password in a log, so
  every error leaving this package is scrubbed unconditionally — it is not
  knowable from here which drivers echo.
- **TLS downgrade.** `tls: off` disables verification and must do so only when
  asked. A change that makes plaintext the default, or that silently falls
  back to it, is a vulnerability.
- **Session exhaustion.** The pool is pinned to one connection. A change that
  lets a pipeline open many is a denial of service against a shared HANA
  instance, which is a production outage for everything else using it.
- **Reading beyond what was asked for.** `options.query` is trusted by design,
  but a defect that causes a different statement to run than the contract
  named is in scope.

Out of scope: vulnerabilities in `github.com/SAP/go-hdb` — report those to SAP,
and we will take the fixed version. HANA privileges that are too broad are a
deployment problem, though the README should probably say more about it than
it does; a patch there is welcome.

## Deployment note

Give the connector's database user `SELECT` on exactly the objects the
pipelines need. Nothing in this connector can limit what its credentials can
reach, and a reader granted `CATALOG READ` or a broad schema grant will read
whatever a contract names.
