# Quickstart

```sh
cd <the directory holding artio-ingest, artio-keyring, artio-etl, mainframego>
docker compose -f artio-ingest/deploy/quickstart/compose.yaml up --build
```

Open <http://localhost:8081>.

## Why this exists

Evaluating the platform previously meant a Go toolchain, a Python environment,
Node, four sibling repositories under one parent, and a `MISSING_SIBLING` error
if any of that was wrong. That is a fair description of how the estate is
developed and a poor one of how it should be tried.

The build context is the parent directory rather than `artio-ingest/`, because the
estate builds as a group — `artio-ingest`'s modules reach `artio-keyring` and `artio-etl`
through `go.mod` replace directives pointing at siblings. The quickstart works
with that constraint rather than pretending otherwise.

## What comes up

| | |
|---|---|
| `artio` | the API, the authoring UI, and every binary, on `:8081` |
| `source` | Postgres with five customers to classify |
| `minio` | the object store the warehouse lives in |
| `catalog` | an Iceberg REST catalog over it |

The seed table carries a column of each interesting kind deliberately: an
email and a card number the classifier should flag, a `numeric(12,2)` that has
to survive as an exact decimal, and a timestamp usable as a watermark. An
empty table over three integer columns would demonstrate nothing.

## No bind mounts, deliberately

Nothing in the compose file mounts a host path. The seed is built into the
source image and the pipelines directory is a named volume.

That is not tidiness. The first version bind-mounted the seed and failed on a
machine where Docker could not share the path:

    error while creating mount source path ...: operation not permitted

which is an unhelpful thing to hand somebody in the first thirty seconds of
evaluating a product — and it happens for reasons that have nothing to do with
this project: Docker Desktop's file sharing list, a corporate profile, macOS
privacy settings on a directory, a repository on a volume the VM cannot see. A
quickstart whose whole purpose is "nothing to set up" cannot depend on the
host's filesystem being shareable.

To open your own pipelines, mount them yourself:

```sh
docker compose -f artio-ingest/deploy/quickstart/compose.yaml   run -v /path/to/pipelines:/pipelines artio
```

## What it is not

**An unauthenticated evaluation environment.** `ARTIO_AUTH=none` normally
serves loopback only; this container is reached across a bridge, so it also
sets `ARTIO_ACCEPT_UNAUTHENTICATED_NETWORK=true` — the variable a real
deployment must not set. Naming it here rather than hiding it is the point:
the quickstart says what it has given up.

The credentials are in the compose file in plain sight. The data is in volumes
`down -v` removes. Nothing here should hold anything.

For a deployment: `charts/` and the Helm values for Artio Orchestra, `docs/INSTALL.md`
for the binaries, `docs/AUTHORIZATION.md` for who may do what, and
`qualification/REQUIREMENTS.md` for what the platform expects of a cluster and
a vault.

## Stopping

```sh
docker compose -f artio-ingest/deploy/quickstart/compose.yaml down -v
```

`-v` removes the warehouse and the state directory too. Without it, the next
`up` resumes where this one stopped, which is occasionally what you want and
usually not.
