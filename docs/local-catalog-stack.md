# A local stack for the catalog paths

What can be tested on a laptop, what cannot, and how far each one got. The point
of building this was to find out how much of the cloud test plan could be
retired for free. The answer is: the object-store path entirely, the Polaris
path with more work, and the Databricks path not at all.

## Running

| what | port | state |
|---|---|---|
| MinIO | 9000, console 9001 | working — `minioadmin` / `minioadmin` |
| Iceberg REST on MinIO | 8182 | working, S3FileIO against the `warehouse` bucket |
| Iceberg REST on local disk | 8181 | the original, untouched |
| Unity Catalog (OSS) | 8090 | running, and does not carry what we use |
| Apache Polaris | 8183 | running and authenticating, no catalog yet |

All on the `artiobench` docker network. MinIO is reachable from other containers
as `http://artio-minio:9000` and from the host as `http://localhost:9000`.

## What this already paid for

Running the loader against MinIO rather than a local warehouse found that
**artio-load could not write to object storage at all** — the `s3://` scheme was
never registered, so any catalog on object storage would fail on first read. The
whole cloud plan assumes S3. That alone justified the container.

It also let the shard-aware merge be timed against object storage rather than a
warm page cache: 2.13s to 0.35s on a batch touching four of twelve shards.

## Unity Catalog: does not help, and that is the finding

The open-source server implements catalogs, schemas and tables, and neither of
the two surfaces this platform uses:

```
200  /api/2.1/unity-catalog/catalogs
404  /api/2.1/unity-catalog/entity-tag-assignments
404  /api/2.1/unity-catalog/iceberg-rest/v1/config
```

No release through 0.5.1 mentions either. They are Databricks-managed features.
So T1's tag-writing test cannot be shrunk by testing locally — see
`history/2026-08-cloud-test-plan.md`.

## Polaris: running, no catalog, and why

Polaris starts, bootstraps, and issues OAuth tokens; `GET /api/management/v1/catalogs`
returns 200. Creating a catalog is where it stops, and both storage types fail
for different reasons:

- **S3 against MinIO** fails inside `AwsCredentialsStorageIntegration` — Polaris
  vends credentials by calling AWS STS to assume the role in `roleArn`, and
  MinIO has no STS. This is worth knowing generally: Polaris's S3 storage
  assumes real AWS credential vending, not an S3-compatible endpoint with static
  keys.
- **FILE** is refused outright: `Unsupported storage type: FILE`. Enabling it is
  a feature flag, and in 1.7.0 every form tried either failed to bind
  (`POLARIS_FEATURES_ALLOW_INSECURE_STORAGE_TYPES`) or broke the image's own
  defaults at startup — `polaris.features."SUPPORTED_CATALOG_STORAGE_TYPES" ...
  does not map to any root`, thrown against the jar's bundled
  `application.properties`.

So the remaining work is Polaris configuration rather than anything about this
platform: either the correct 1.7.0 syntax for the storage-type feature flag, or
Polaris configured with static S3 credentials instead of STS assume-role.

Worth finishing, because Polaris is the only open-source catalog that speaks the
protocol this platform writes through. The `polaris` provider itself has run
against a real Polaris since: Apache Polaris on AKS over ADLS Gen2 was the third
catalog on every contract on the platform demo's days 10 and 11, every ingestion
committed into it, and Artio DR replicated to and from it
(`deploy/platform-demo/GUIDE-previous.md`, section 5k). What is unfinished is
this local stack, not the provider.
