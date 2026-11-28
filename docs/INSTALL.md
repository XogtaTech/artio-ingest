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

A Go toolchain at or above the version `go.mod` declares, and **four
repositories checked out as siblings under one parent**:

    <parent>/
      artio/          this repository
      artio-keyring/        envelope encryption; artio-extract's tokenizer uses it
      artio-etl/       the transformation engine
      mainframego/    record framing; artio-decode reads copybook data with it

The modules find each other through `go.mod` `replace` directives pointing at
those paths, so no single repository builds on its own. That is a real property
of the layout rather than an accident of the installer, and the installer says
so with `MISSING_SIBLING` rather than letting the Go toolchain report it as a
missing package fifty lines later.

The list came out of a clean-environment build. `mainframego` was absent from
the first version of it: on a development machine every sibling is already
there, so an undocumented dependency costs nothing until the day somebody
installs from scratch. If a new `replace` is added, this list changes:

    grep -h '=> \.\./\.\./' artio-ingest/*/go.mod artio-etl/go.mod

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

    ARTIO_SESSION_KEY=$(openssl rand -hex 32)   # required whenever auth is on
    ARTIO_COOKIE_SECURE=true                    # behind HTTPS, which it should be
    ARTIO_BROWSE_ROOTS=/srv/pipelines           # narrow the filesystem boundary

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
    ARTIO_OIDC_CLIENT_SECRET=...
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

Four lines naming the same version and revision is a complete installation. A
mixed set means a partial upgrade, which is the failure this check is for:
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
