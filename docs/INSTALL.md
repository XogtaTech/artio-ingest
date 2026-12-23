# Installing the platform

## For customers: the binary release

Customers install prebuilt binaries and never receive source:

    curl -fsSL https://downloads.xogtatech.com/artio/install.sh | sh
    curl -fsSL https://downloads.xogtatech.com/artio/install.sh | sudo sh -s -- --version 1.4.0

`release/install.sh --help` lists the options. It verifies the archive against
`SHA256SUMS`, runs every tool before switching anything, switches all tools
together through one `current` symlink, and keeps the previous version for
rollback. Air-gapped hosts use `--archive` and `--checksums` with files copied
across; an internal mirror uses `--base-url` (https or file).

| Platform | Tools |
|---|---|
| linux amd64, arm64, ppc64le; macOS amd64, arm64 | all six |
| AIX ppc64 | `artio-decode`, `artio-ship` (the mainframe-side pair; the rest do not build for AIX) |

`release/package.sh` builds that release; `release/README.md` covers
publishing it.

## Internal: building from source

    sh docs/install.sh [prefix]        # default /usr/local

That script is the procedure for building from the estate's source, which is
what development and qualification use. This document explains what it does and what it
needs; it does not repeat the commands, because a document that repeats
commands drifts from them and the drift is invisible until somebody follows the
document on a machine that has never had this project on it.

`qualification/Dockerfile` runs `docs/install.sh` in exactly such a machine, so
a procedure that has stopped working stops that build.

## Trying it, in one command

Nothing installed, no toolchain, no sibling checkouts:

    docker compose -f artio-ingest/deploy/quickstart/compose.yaml up --build

Then open <http://localhost:8081>. A Postgres source with five customers is
waiting, the object store and Iceberg catalog are running, and the authoring
UI is served from the same port as the API.

The sample table carries a column of each interesting kind on purpose — an
email and a card number the classifier should flag, a `numeric(12,2)` balance
that has to stay exact, a timestamp that can serve as a watermark — so the
first thing seen is the product's actual opinion rather than an empty page
over three integer columns.

**It authenticates nobody and its credentials are in the compose file.** It is
for deciding whether the platform is worth an afternoon, not for holding
anything. `docker compose ... down -v` removes it entirely. What a real
deployment needs is below, in `docs/AUTHORIZATION.md`, and in
`qualification/REQUIREMENTS.md`.

## What it needs

A Go toolchain at or above the version `go.mod` declares, and this
repository. Nothing else needs to be checked out: the modules require each
other, `artio-keyring` and `gomainframe` by version, which the module proxy
serves. No `go.mod` has a `replace`; the XogtaTech hamba/avro fork is
required by its own module path, `github.com/xogtatech/avro/v2`.

`artio-etl` is a separate repository. When it is checked out beside this one
(`<parent>/artio-etl`) the installer builds it from there; otherwise it
installs `github.com/xogtatech/artio-etl/cmd/artio-etl` at `ARTIO_ETL_VERSION`
(default `latest`).

Each command can also be installed on its own, without a checkout
(artio-extract from v1.8.1 and artio-decode from v1.3.3):

    go install github.com/xogtatech/artio-ingest/artio-run/cmd/artio-run@<version>

## What it installs

`artio-decode`, `artio-extract`, `artio-ship`, `artio-load`, `artio-run` and
`artio-etl` into `<prefix>/bin`. Everything else in the tree is a library or a
development tool.

The two extractor variants that need a vendor's C library — `-tags db2sql` and
`-tags odbcsql` — are deliberately not built. They fail on a machine without
that library, and a failure at install time for something most deployments do
not use would make the whole procedure look broken. See `docs/native-drivers.md`.

## Versions

Every binary answers `-version`, and the value is stamped at install time from
`git describe`, or from `ARTIO_VERSION` and `ARTIO_REVISION` for a build from a
tarball with no git to ask.

This matters more than it looks. The version reaches the `tool_version` field
of every manifest the platform writes, and before it was stamped that field
read `"dev"` in every chain-of-custody record this project had ever produced —
a record that can say which tool wrote it but not which build. The question a
custody record exists to answer is usually "does this run predate the fix", and
`"dev"` cannot answer it.

## Setting up the authoring API for a team

The default, `ARTIO_AUTH=none`, serves loopback only and treats the person at
that keyboard as the administrator. It is the right posture for one engineer on
one machine and refuses anything else, so a shared deployment has to choose an
authentication mode — and, with it, who may change settings.

    (umask 077; openssl rand -hex 32 > /etc/artio/session-key)
    ARTIO_SESSION_KEY_FILE=/etc/artio/session-key   # required whenever auth is on
    ARTIO_COOKIE_SECURE=true                        # behind HTTPS, which it should be
    ARTIO_BROWSE_ROOTS=/srv/pipelines               # narrow the filesystem boundary

Secrets are read from files. Every Artio component reads a secret `NAME`
from the owner-only file (mode 0400 or 0600) that `NAME_FILE` names, and
refuses the plain variable `NAME` with an error naming `NAME_FILE`, unless
the operator opts in with `-allow-env-secrets` (the Go commands) or
`ARTIO_ALLOW_ENV_SECRETS=1` (any of them, the API included); opted in, each
variable used is warned about once. That covers the API's session key and
OIDC client secret, a contract's `env:NAME` references, `VAULT_TOKEN` and
`VAULT_SECRET_ID`, `ARTIO_FPE_KEY`, `ARTIO_KEYRING_AUTH`, `ARTIO_VAULT_AUTH`
and the Unity token and client secret. It cannot cover a variable a library
reads for itself, such as `PGPASSWORD` or the AWS SDK's
`AWS_SECRET_ACCESS_KEY`.

`ARTIO_BROWSE_ROOTS` is worth setting deliberately. Left unset it is the home
directory of the account the API runs as, and the API lists and samples file
contents inside its roots.

### Against a directory (LDAP)

    ARTIO_AUTH=basic
    ARTIO_LDAP_URL=ldaps://dc.corp.example
    ARTIO_LDAP_BIND_DN_TEMPLATE='CN={username},OU=Staff,DC=corp,DC=example'
    ARTIO_LDAP_CA_CERTS=/etc/ssl/corp-ca.pem    # only for a private CA
    ARTIO_ADMIN_GROUP='CN=artio-admins,OU=Groups,DC=corp,DC=example'

The directory must offer LDAPS or StartTLS; there is no cleartext fallback. It
must also expose `memberOf` on the user's own entry — Active Directory does,
OpenLDAP needs the `memberof` overlay — because that is where group membership
is read from, over the user's own connection. No service account is involved.

### Against an identity provider (OIDC)

    ARTIO_AUTH=oidc
    ARTIO_OIDC_ISSUER=https://keycloak.example/realms/artio
    ARTIO_OIDC_CLIENT_ID=artio
    ARTIO_OIDC_CLIENT_SECRET_FILE=/etc/artio/oidc-client-secret
    ARTIO_OIDC_REDIRECT_URI=https://artio.corp.example/v1/auth/callback
    ARTIO_OIDC_SCOPE='openid profile email groups'
    ARTIO_ADMIN_GROUP=artio-admins

Most providers send no group claim unless asked, which is what the scope is
for: Keycloak wants a `groups` client scope, Entra ID emits them only when the
app registration is configured to.

### Who may do what

`ARTIO_ADMIN_GROUP` is **required** whenever authentication is on. Its members
may add and remove connections and catalogs and set the git remote. Everybody
else may do everything else — discover, classify, draft, map, check quality
and publish — and may read the settings, because a pipeline is built by
choosing a connection and a catalog.

Leaving it unset does not mean "no restriction". It means nobody is an
administrator, and every settings route refuses with a message naming the
variable. `docs/AUTHORIZATION.md` is the full description.

## Verifying an installation

    artio-run -version
    artio-load -version
    artio-extract -version
    artio-etl -version

Built from source, four lines naming the same version and revision is a
complete installation. A binary release's tools report their own
repositories' releases (artio-etl in 1.10.3 reports 1.7.4), and
`current/TOOL_VERSIONS` in the install directory lists what each must say;
`install.sh` refuses an archive whose tools say anything else. A mixed set
other than that means a partial upgrade, which is the failure this check is for:
`artio-run` passes `-business-date` to `artio-load`, and an older `artio-load`
rejects it.

For a deployment with authentication on, sign in and ask the API who it thinks
you are:

    curl -su "$USER" https://artio.corp.example/v1/auth/me

    {"user":"alice","admin":true,"auth_mode":"basic","admin_group_configured":true}

`admin_group_configured: false` means `ARTIO_ADMIN_GROUP` is unset and nobody
can change settings. `admin: false` for somebody who should be an
administrator means the directory did not return the group — on LDAP, check
that `memberOf` is readable by the user themselves.
