# Local HashiCorp Vault

A dev-mode Vault in Docker with an AppRole that can read `secret/artio/*`
and nothing else, and a two-version secret whose current password the
database does not yet have — the rotation-in-progress case the resolver
exists for.

    docker exec -i artio-keyring-test-pg psql -U postgres -d artio_keyring < deploy/vault/seed.sql
    ./deploy/vault/up.sh
    ./deploy/vault/verify.sh
    ./deploy/vault/down.sh

`up.sh` runs `hashicorp/vault:latest` as `artio-vault` on `VAULT_PORT`
(default 18300), writes the root token to `.state/root.env` and the AppRole
ids to `.state/approle.env` (mode 600, ignored by git) and prints neither.
The secret_id is a file of its own, `.state/secret-id`, which approle.env
names as `VAULT_SECRET_ID_FILE`: the Artio tools read secrets from files and
refuse `VAULT_SECRET_ID` in the environment unless told `-allow-env-secrets`.
`verify.sh` sources `.state/approle.env`, builds `artio-run` and
`artio-extract` with Go, and proves four things against the real Vault,
over AppRole and not the root token:

1. `artio-secrets` returns version 2 as current and version 1 as previous,
   is refused with a 403 outside its policy, and reports a missing secret
   as `ErrNotFound`.
2. `claims.yaml`, whose `dsn_ref` is `vault:secret/artio/claims-db#dsn`,
   runs through `artio-run` with the real `artio-extract` (and a stub
   loader): the current password is refused by Postgres, the extract
   retries with the previous version, 250 rows land, and no credential is
   written anywhere under the run directory — the manifest records
   `${PARQ_DSN}` unexpanded.
3. The same contract with the DSN pasted in is refused by
   `artio-run validate`.
4. When the artio-etl repository sits beside this one, its engine runs
   `etl/claims.pipeline.json` with a connections file whose `urlRef` is the
   same Vault reference: refused with the current password, it retries with
   the previous version and lands the 250 rows as CSV, writing no credential
   under its warehouse or manifests.

The Postgres it expects is the keyring test database on 5455
(`make test-db` in keyring, container `artio-keyring-test-pg`), seeded by
`seed.sql`; set `CLAIMS_DB` (host:port/db, default
`127.0.0.1:5455/keyring?sslmode=disable`) before `up.sh` to point
elsewhere. `down.sh` removes the container and `.state/`.
