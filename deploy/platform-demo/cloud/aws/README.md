# AWS

**Run 1 (this machine).** The lake's four namespaces exist as Glue
databases — `raw`, `silver`, `gold`, `probe` — so a table keeps its name
across lakes (`raw.customer_profile` here is `raw.customer_profile`
there), which is what the two-line diff between clouds rests on. The
principal is allowed to use them and not to make them.
`policy-this-machine.json`, attached to one IAM user made for the demo:
the bucket and those four databases, nothing else. Put the credentials in Vault:

    vault/put.sh cloud/aws AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY SNOOK_CLOUD_BUCKET SNOOK_GLUE_DATABASE

**Run 2 (EKS).** The values in this directory (`master-values.yaml`,
`agent-values.yaml`, `k8s/`) and `deploy.sh`. The agent's pod reaches the
lake through an **EKS Pod Identity** association on its service account,
`raaga/raaga-agent`, to the role `snook-demo-raaga-agent` carrying the
lake policy — no OIDC provider, no key in the cluster. The EBS driver's
controller needs its own Pod Identity association too — service account
`kube-system/ebs-csi-controller-sa`, a role carrying
`AmazonEBSCSIDriverPolicy` — because a pod cannot borrow the node role
through the instance metadata service; without it every volume stays
pending. The cluster runs on `m7i-flex.large`, the largest type a Free
Tier account may launch: two nodes of 2 vCPU and 8 GB. The agent asks for
nearly a whole node (6 Gi requested, 6800 Mi limit) and is replaced rather
than rolled, since its state volume and its memory cannot be held twice; a
job on it runs snook-etl with `-memory 2GiB`, spill under `/tmp/etl-spill`
and the Go runtime told the pod's ceiling (`raaga/run-job-eks.sh`). The
history merge streams both of its sides through that spill space, so a
ten-million-row day fits in the pod (README findings 41–45).

The three images — the master, snook-etl and the agent with snook-etl in
it — are built for `linux/amd64` with `docker buildx` from registry-hosted
bases and pushed by `deploy.sh`; `PUSH=0 deploy.sh` re-applies the charts
and values alone.
