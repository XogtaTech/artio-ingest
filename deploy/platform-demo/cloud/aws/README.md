# AWS

**Run 1 (this machine).** The lake's four namespaces exist as Glue
databases — `raw`, `silver`, `gold`, `probe` — so a table keeps its name
across lakes (`raw.customer_profile` here is `raw.customer_profile`
there), which is what the two-line diff between clouds rests on. The
principal is allowed to use them and not to make them.
`policy-this-machine.json`, attached to one IAM user made for the demo:
the bucket and those four databases, nothing else. Put the credentials in Vault:

    vault/put.sh cloud/aws AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY ARTIO_CLOUD_BUCKET ARTIO_GLUE_DATABASE

**Run 2 (EKS).** The values in this directory (`master-values.yaml`,
`agent-values.yaml`, `k8s/`) and `deploy.sh`, run as
`. vault/env.sh cloud/aws && cloud/aws/deploy.sh` against the cluster
`CLUSTER` (default `artio-demo`): it pushes the images to ECR, applies
`k8s/namespace-and-storage.yaml` (namespace `artio-orchestra`, storage class `gp3`)
and `k8s/bus-postgres.yaml` (the Postgres bus, its password made once into
the Secret `artio-orchestra-bus-database`), and installs Artio Orchestra's master and agent
charts from the artio-orchestra repository. `master-values.yaml` keeps every durable
thing in the bus's Postgres (`storageBackend: postgres`), header auth, no
Airflow, and `updateStrategy: Recreate`, since two nodes have no room for a
second master beside the first (finding 65).

**The bus.** Private by default: a ClusterIP Service, reached by the agent
in the cluster and by this machine through `kubectl port-forward`
(`artio-orchestra/up-cloud.sh`). Every TCP session is TLS — `pg_hba.conf`
admits `hostssl` only — with a server certificate that `deploy.sh` issues
from a CA of its own (Secret `artio-orchestra-bus-tls`; the CA's key is
discarded after issuance, the CA certificate is the Secret
`artio-orchestra-bus-ca`). Every agent connects with
`sslmode=verify-full` against that CA: the agent image's entrypoint
(`agent-entrypoint.sh`) writes the CA where the DSN's `sslrootcert` names
it. The master, in the same cluster, connects with `sslmode=require`.
For agents in other clouds, run

    BUS_PUBLIC=1 BUS_SOURCE_RANGES=<their egress CIDRs, comma-separated> cloud/aws/deploy.sh

which adds the NLB of `k8s/bus-public.yaml`, open only to those ranges
(an open range such as `0.0.0.0/0` is refused), records its address in
`.state/artio-orchestra/bus-public.host` and re-issues the certificate to
name it. `cloud/gcp/deploy.sh` and `cloud/azure/deploy.sh` then give their
agents a verify-full DSN to that address (`bus-agent-secrets.sh`). A run
without `BUS_PUBLIC=1` removes the NLB again.
`down.sh [up|down]` scales the nodegroup (`NODEGROUP`, default `work5`) to
zero or back to two, keeping the cluster and the bus's volume; when the demo
user may not update the nodegroup it prints the command for CloudShell.
The agent's pod reaches the
lake through an **EKS Pod Identity** association on its service account,
`artio-orchestra/artio-orchestra-agent`, to the role `artio-demo-artio-orchestra-agent` carrying the
lake policy — no OIDC provider, no key in the cluster. The EBS driver's
controller needs its own Pod Identity association too — service account
`kube-system/ebs-csi-controller-sa`, a role carrying
`AmazonEBSCSIDriverPolicy` — because a pod cannot borrow the node role
through the instance metadata service; without it every volume stays
pending. The cluster runs on `m7i-flex.large`, the largest type a Free
Tier account may launch: two nodes of 2 vCPU and 8 GB. The agent asks for
nearly a whole node (6 Gi requested, 6800 Mi limit) and is replaced rather
than rolled, since its state volume and its memory cannot be held twice; a
job on it runs artio-etl with `-memory 2GiB`, spill under `/tmp/etl-spill`
and the Go runtime told the pod's ceiling (`artio-orchestra/run-job-eks.sh`). The
history merge streams both of its sides through that spill space, so a
ten-million-row day fits in the pod (README findings 41–45).

The three images are built for `linux/amd64` with `docker buildx` from
registry-hosted bases and pushed by `deploy.sh`: the master
(`artio-orchestra-master:demo`), artio-etl (`artio-etl:local`) and the agent with
artio-etl and `etl/` in it (`artio-orchestra-agent-artio:demo`, from
`agent.Dockerfile`; `--build-arg CLOUD=gke` makes the GKE variant).
`PUSH=0 deploy.sh` re-applies the charts and values alone. `eks-values.md` is the earlier
plan for the artio-orchestra repository's `deploy/overlays/eks` (IRSA roles, RDS),
which `deploy.sh` and the values here replaced.
