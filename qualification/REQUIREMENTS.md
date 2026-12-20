# What the platform requires of its environment

This is a statement of requirements, not a setup procedure, and the difference
is the point. The platform does not build a cluster, does not create a Vault
and does not put secrets in one. It states what it needs to find and fails
plainly when it is not there.

A qualification exercise that provisioned its own infrastructure would be
qualifying a deployment shape nobody runs, and would report a green result for
an environment it had built to suit itself. So `qualify.sh` reports NOT RUN
when a requirement below is missing, and FAIL only when everything is present
and the platform still cannot do its job.

## On the cluster

The application assumes a cluster exists and that someone else runs it.

| | Requirement |
|---|---|
| **Namespace** | One to deploy into. The exercise uses `qualification`. |
| **Image** | `artio-qual:exercise` — what `qualification/Dockerfile` builds from `docs/install.sh` — pullable by the cluster, from a registry or preloaded into a local one. |
| **Egress** | Pods must resolve and reach the source database, the object store and every catalog the contract names. |
| **Config** | A ConfigMap carrying the contract, and a Secret carrying the credentials, both mounted by the Job. `k8s/job.yaml` is the shape. |
| **Nothing else** | No CRDs, no operator, no admission webhook, no cluster-scoped RBAC. The workload is an ordinary Job. |

### Egress, and why it is worth restricting

The platform needs to reach the source database, the object store, every
catalog the contract names, and the vault. It needs nothing else, and there is
no NetworkPolicy shipped for it — Artio Orchestra's charts have three, Artio Ingest and
artio-etl have none.

`k8s/network-policy.yaml` is that list turned into a policy: a default-deny
egress and an allow-list beside it. Apply both — NetworkPolicies are additive,
so the deny is what makes the allow mean anything. The addresses in it are
placeholders and need replacing with the ones your contract names; a policy
that allows `0.0.0.0/0` because nobody knew the addresses is the same as no
policy except that it looks like one.

The specific thing it denies is the cloud metadata endpoint,
`169.254.169.254`, via an `except` on the outbound rule. A workload that can
reach it can usually assume the node's role, which turns "ran code in a pod"
into "holds the cloud account". Belt and braces at the platform level too: on
AWS require IMDSv2 with a hop limit of 1; on GKE use Workload Identity with
metadata concealment; on AKS deny the address outright.

What the platform does **not** require, and will not do for itself: creating
the cluster, creating the namespace, pushing the image, or opening network
paths. Each of those failing is reported as a missing precondition rather than
repaired.

### The object store needs naming twice

An honest requirement rather than a design anyone would choose. Two components
read their object-store settings from two different variables:

    ARTIO_S3_PROPS           the extractor's mirror writes
    PUSHPARQ_CATALOG_PROPS   the loader's catalog and data files

Both take the same `s3.endpoint=...,s3.path-style-access=...` string, and
nothing in the contract says where the object store is, so every deployment
must set both and keep them agreeing. A mismatch surfaces as a failed write
several components away from the line that caused it.

`s3.path-style-access=true` is required for MinIO and any S3-compatible store
that is not AWS. Leaving it out is survivable only when the endpoint is an IP
address, because the AWS SDK cannot use virtual-host addressing with one and
falls back on its own — which is exactly why this went unnoticed until the
pipeline ran on a cluster, where the endpoint had a name.

## In Vault

The platform resolves references, it does not write secrets. A contract names
what it needs and the deployment is expected to have put it there.

### How a reference is written

    vault:<mount>/data/<path>#<key>      the form the scaffold writes
    vault:<mount>/<path>#<key>           completed to the KV-v2 form above

`secret/data/artio/cloud/aws#CATALOG_PROPS` reads the key `CATALOG_PROPS` from
the secret at `artio/cloud/aws` in the `secret` mount. The other schemes a
reference may use are `env:`, `file:`, `awssm:` and `azkv:`; Vault is the one
this profile assumes.

### What must exist

| Reference in the contract | What the secret holds |
|---|---|
| `source.dsn_ref` | The source DSN, whole — `postgres://user:password@host:5432/db?sslmode=require`. Not a password on its own. |
| `destination.catalog.props_ref` | The catalog's properties as `k=v,k=v`, including the object-store endpoint and `s3.path-style-access` where the store needs it. |
| `destination.catalogs_also[].catalog.props_ref` | The same, per mirror catalog. Each mirror has its own. |
| `transfer.auth_ref` | Object-store credentials for `artio-ship`. A reference with no `#key` is passed as a Vault secret *path*, which is what that tool expects. |
| `tokenization.vault` | The Vault the tokenizer reaches for `vault-token` and `encrypt` modes. Modes that are computed locally — `mask`, `pseudonymize` — contact nothing, though the schema requires the field regardless. |

### How the platform authenticates

Standard `VAULT_*` variables, read once at startup:

    VAULT_ADDR              required
    VAULT_TOKEN             or the AppRole pair below
    VAULT_ROLE_ID           with VAULT_SECRET_ID or VAULT_SECRET_ID_FILE
    VAULT_K8S_ROLE          Kubernetes auth, for a pod with a service account
    VAULT_NAMESPACE         Vault Enterprise
    VAULT_CACERT            a private CA
    VAULT_SKIP_VERIFY       true is refused: the Vault is always verified

On a cluster, `VAULT_K8S_ROLE` with the pod's own service-account token is the
shape that avoids putting a long-lived token in a Secret.

### Rotation

The resolver reads the current version of a KV-v2 secret and, where the mount
keeps history, the version before it. That previous value rides alongside as
`PARQ_DSN_PREVIOUS_FILE`, and an authentication failure — and only an authentication
failure, not a refused connection — retries once with it. So a credential
rotated between the moment a run resolves it and the moment it connects still
opens the connection.

This requires KV-v2 with versioning on. A mount without history gives the
current value and no fallback, which works and gives up that one recovery.

## Who may change what

The authoring API separates two roles, and a qualified deployment has to have
decided which people are in which.

    ARTIO_AUTH=basic|oidc         authorization applies in both
    ARTIO_ADMIN_GROUP=...         the group whose members may change settings
    ARTIO_SESSION_KEY=...         >= 32 bytes, required whenever auth is on
    ARTIO_COOKIE_SECURE=true      behind HTTPS
    ARTIO_BROWSE_ROOTS=...        narrow the filesystem boundary deliberately

Members of `ARTIO_ADMIN_GROUP` may add and remove connections and catalogs and
set the git remote. Everybody else authenticated may discover, classify,
draft, check and publish, and may read the settings.

`ARTIO_ADMIN_GROUP` is a precondition, not a default: unset means nobody may
change settings, and the exercise reports that as a missing precondition
rather than working around it. The same applies to the key vault —
`ARTIO_KEYRING_API_TOKEN` on the vault and `ARTIO_KEYRING_AUTH` on the caller must
hold the same value, or every protection request refuses.

`artio-ingest/docs/AUTHORIZATION.md` describes the split; `docs/INSTALL.md` has the
directory and identity-provider settings.

## What the exercise does with all this

Reports it. Step 8 checks the cluster preconditions and names the missing one;
the steps that need credentials read them from the environment the deployment
provides. Nothing here is created by the exercise, and a green report says the
platform worked in an environment somebody else built — which is the only kind
of green worth having.
