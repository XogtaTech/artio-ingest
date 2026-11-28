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
second master beside the first (finding 65). `k8s/bus-public.yaml` puts an
NLB in front of the bus so the GKE agent can join the same master
(password authentication, no TLS for the demo; finding 49).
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
