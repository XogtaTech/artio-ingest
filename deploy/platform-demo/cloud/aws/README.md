# AWS

**Run 1 (this machine).** `policy-this-machine.json`, attached to one IAM
user or role made for the demo: the bucket and the Glue database, nothing
else. Put the credentials in Vault:

    vault/put.sh cloud/aws AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY SNOOK_CLOUD_BUCKET SNOOK_GLUE_DATABASE

**Run 2 (EKS).** Raaga's `raaga/deploy/overlays/eks` with the tokens
replaced (`eks-values.md` lists them); the runtime pods' IRSA role gets
the same policy as above plus `secretsmanager:GetSecretValue` on the
demo's secrets, or Vault on the cluster with Kubernetes auth. The
snooketl image goes to ECR:

    cd ../../../.. && docker build -f snooketl/Dockerfile -t REPLACE_ACCOUNT.dkr.ecr.REPLACE_REGION.amazonaws.com/snook-etl:demo .
    docker push REPLACE_ACCOUNT.dkr.ecr.REPLACE_REGION.amazonaws.com/snook-etl:demo
