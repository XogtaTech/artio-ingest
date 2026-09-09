# The Kubernetes step

The exercise **assumes a cluster**. It does not make one, and it does not put
the image on one.

That division is the point. Provisioning a cluster, giving it a registry it can
pull from and letting its pods reach the object store are infrastructure, and
they belong to whoever runs the platform. The application has never created its
own cluster; a qualification that quietly did so would be qualifying a
deployment shape nobody uses, and would report a green step for infrastructure
it had built to suit itself.

So step 8 checks its preconditions and reports which one is missing. No cluster
is NOT RUN — the exercise was not given one. A cluster that is there and cannot
run the Job is a FAIL, because that is the platform's problem.

## What to have ready

In [REQUIREMENTS.md](../REQUIREMENTS.md), with the Vault side beside it. In
short: a cluster and a context naming it (`kind-snook-qual`, or
`SNOOK_QUAL_KUBECONTEXT`), the `qualification` namespace, the image reachable
by the cluster, and pods able to reach the source, the object store and the
catalogs.

## Getting those on a laptop

Not part of the exercise. Written down because the exercise needs them and
somebody has to do it:

    kind create cluster --name snook-qual
    docker network connect snook-qualification_default snook-qual-control-plane
    docker build -f qualification/Dockerfile -t snook-qual:exercise ..
    kind load docker-image snook-qual:exercise --name snook-qual
    kubectl create namespace qualification

The network connect gives a pod `qual-minio`, `qual-catalog` and `qual-source`
by name, standing in for what a real deployment has anyway. On a real cluster
the image comes from a registry and neither that line nor the load exists.

## What this step found the first time it ran

The pipeline had been passing on the host for hours. On the cluster it failed
immediately, twice, and both failures were real.

**The endpoint stopped being an IP.** On the host the object store was
`127.0.0.1:9100`, and the AWS SDK cannot use virtual-host addressing with an IP
— it falls back to path-style on its own. On the cluster the endpoint was
`qual-minio`, so the SDK addressed the bucket as a subdomain,
`warehouse-mirror.qual-minio`, which resolves nowhere. Every deployment with a
DNS name for its object store would have hit this. The host runs could not.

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
where the object store is at all. Every deployment has to know both names and
keep them agreeing, and a mismatch surfaces as a failed write several
components away from the line that caused it. Recorded in FINDINGS.md.
