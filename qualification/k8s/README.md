# The Kubernetes step

    kind create cluster --name snook-qual
    docker network connect snook-qualification_default snook-qual-control-plane
    kind load docker-image snook-qual:exercise --name snook-qual
    kubectl create namespace qualification

Then `qualification/qualify.sh` runs the Job as step 8.

The cluster node is joined to the rig's Docker network so that a pod can reach
`qual-minio`, `qual-catalog` and `qual-source` by name. That is a convenience of
running both halves on one machine, and it stands in for what a real deployment
has anyway: a cluster whose pods can reach the object store and the source.

## What this step is for

Not to show that Kubernetes works. To show that the platform is the *same*
platform there — the image `docs/install.sh` builds, a contract that differs
only in the hostnames it reaches, and the assertions step 2 makes. A system
that needs different code or weaker guarantees on a cluster is two systems with
one name.

It earned its place on the first run. The pipeline had been passing on the host
for hours; on the cluster it failed immediately, twice, and both failures were
real:

**The endpoint stopped being an IP.** On the host the object store was
`127.0.0.1:9100`, and the AWS SDK cannot use virtual-host addressing with an IP
— it falls back to path-style on its own. On the cluster the endpoint was
`qual-minio`, so the SDK addressed the bucket as a subdomain,
`warehouse-mirror.qual-minio`, which resolves nowhere. Every deployment with a
DNS name for its object store would have hit this; the host runs could not.

**And the settings that would have fixed it were being ignored.** The contract
carried `props:` under each catalog. There is no such field — it is
`props_ref` — and the decoder dropped it in silence, so the S3 configuration
declared in the contract had never applied to anything. The runs worked because
the environment happened to carry the same endpoint. `contract.Load` now
rejects unknown fields, which turns that class of mistake from a silence into a
line number.

## What it exposed and did not fix

The two components read their object-store settings from two different
environment variables — `SNOOK_S3_PROPS` for the extractor's mirror writes,
`PUSHPARQ_CATALOG_PROPS` for the loader — and nothing in the contract says
where the object store is at all. So every deployment has to know both names
and keep them agreeing, and a mismatch shows up as a failed write several
components away from the line that caused it. That is recorded in
FINDINGS.md rather than fixed here.
