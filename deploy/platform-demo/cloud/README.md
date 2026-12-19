# cloud/ — what the multi-cloud runs need, by cloud

Everything here is configuration the runs read or an operator applies;
no value in this directory is a secret. Credentials live in the estate's
Vault (`vault/put.sh cloud/<cloud> …`) and reach the tools by reference.

| Directory | Holds |
|---|---|
| `aws/` | `policy-this-machine.json`, the IAM policy for this machine's principal (Run 1); for EKS (Run 2) `deploy.sh`, `down.sh`, the values for Artio Orchestra's master and agent charts (`master-values.yaml`, `agent-values.yaml`), the agent image with artio-etl in it (`agent.Dockerfile`), the bus secrets for agents in other clusters (`bus-agent-secrets.sh`), the bus certificate's renewal (`bus-renew.sh`, `bus-cert.sh`) and the namespace, storage class and bus manifests and roles under `k8s/` |
| `gcp/` | the Cloud Shell commands for the service account, the bucket and the BigLake catalog (Run 1) and for the GKE cluster and its workload-identity binding (Run 2) in its README; `deploy.sh` and `agent-values.yaml` for the agent chart on GKE |
| `teardown-all.sh` | Delete the estate in every cloud. Read-only by default; `--delete` removes the clusters and the NAT gateways, load balancers, volumes and elastic IPs that keep billing after them; `--nuke` removes the containing GCP project, the Azure resource groups and the eksctl CloudFormation stacks. AWS has no delete-all below closing the account, which is why the three modes differ per cloud. |
| `azure/` | a note on the service principal and the Polaris catalog it would use; no scripts or values yet |
| `artio/` | Artio DR's Iceberg replication between the two lakes: `iceberg.yaml` and `run.sh` for the first pass from this machine (every table into `*_replica` namespaces on GCP), and `gke/` and `eks/` with the config and the Kubernetes Job for one pass of silver and gold on a pod beside the target, applied by `deploy-gke.sh` (AWS to GCP) and `deploy-eks.sh` (GCP to AWS) |

The Vault paths the runs read, one secret per cloud, each with the keys
its tools expect:

    secret/artio/cloud/aws        AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY ARTIO_CLOUD_BUCKET ARTIO_GLUE_DATABASE
    secret/artio/cloud/gcp        GCP_PROJECT ARTIO_GCS_BUCKET GCP_BIGLAKE_CATALOG GOOGLE_APPLICATION_CREDENTIALS_B64
    secret/artio/cloud/azure      the keys azure/README.md names; nothing reads them yet

`vault/env.sh cloud/<cloud>` logs in with the artio-run AppRole and exports
that secret's keys into the shell (typed into bash or zsh; a script, in any
shell, sources `vault/env.sh` and calls `artio_vault_env cloud/<cloud>`); for GCP it also writes the key file to
`.state/vault/gcp-key.json` and derives `CATALOG_URI`, `CATALOG_PROPS` and
`LANDED_PREFIX`. `env.sh` selects the target from `ARTIO_TARGET` or, absent
that, `.state/target` (local, the default; aws; gcp; azure; or several,
"aws gcp", in which case every named cloud's secret is loaded and the
generic names are the first's). The contracts and the pipelines name the
catalogs and the mirrors themselves and carry only references (Glue as the
primary catalog, a BigLake mirror; `etl/catalogs.*.json` per lake); nothing
in them is a value.
