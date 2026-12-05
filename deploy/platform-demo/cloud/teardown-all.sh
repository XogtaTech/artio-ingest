#!/bin/sh
# Delete everything the demo estate created, in every cloud.
#
# Written after a day on which AWS billed about $29 and the GKE cluster that
# was believed deleted turned out to be running. The lesson is in the shape of
# this script: parking is not deleting. `cloud/aws/down.sh` scales a nodegroup
# to zero and says so plainly — the control plane, the NAT gateway and the
# volumes keep billing, and a cluster nobody is using costs about the same as
# one somebody is.
#
#   sh cloud/teardown-all.sh            # show what is running, delete nothing
#   sh cloud/teardown-all.sh --delete   # delete the clusters and what bills beside them
#   sh cloud/teardown-all.sh --nuke     # delete the containing project / resource group
#
# There is no single "delete everything" in AWS, and it is worth being plain
# about that rather than implying otherwise. GCP and Azure both have one, but
# it sits a level above the resources: deleting the *project* or the *resource
# group* takes everything inside it with it, and nothing smaller is exhaustive.
# AWS has no equivalent below closing the account, so --nuke there deletes the
# CloudFormation stacks that created things and then sweeps by resource type —
# which is thorough, and still not a guarantee. Check the bill afterwards.
#
# Each cloud is independent: a missing CLI or missing credentials skips that
# cloud and says so, rather than failing the run. Nothing here is reversible.
set -eu

DELETE=no
NUKE=no
case "${1:-}" in
--delete) DELETE=yes ;;
--nuke) DELETE=yes NUKE=yes ;;
esac

AWS_REGION=${AWS_REGION:-us-east-1}
AWS_CLUSTER=${AWS_CLUSTER:-artio-demo}
GCP_PROJECT=${GCP_PROJECT:-}
GCP_REGION=${GCP_REGION:-us-central1}
GCP_CLUSTER=${GCP_CLUSTER:-artio-demo}
AZ_GROUP=${AZ_GROUP:-artio-demo}

say() { printf '\n== %s\n' "$1"; }
run() {
	if [ "$DELETE" = yes ]; then
		echo "  + $*"
		"$@" || echo "  ! failed, continuing"
	else
		echo "  would run: $*"
	fi
}

# ── AWS ─────────────────────────────────────────────────────────────
say "AWS ($AWS_REGION)"
if ! command -v aws >/dev/null 2>&1; then
	echo "  aws CLI not installed — run this from CloudShell"
elif ! aws sts get-caller-identity >/dev/null 2>&1; then
	echo "  not authenticated — run this from CloudShell, or 'aws login' first"
else
	if aws eks describe-cluster --region "$AWS_REGION" --name "$AWS_CLUSTER" >/dev/null 2>&1; then
		echo "  cluster $AWS_CLUSTER exists"
		for ng in $(aws eks list-nodegroups --region "$AWS_REGION" --cluster-name "$AWS_CLUSTER" \
			--query 'nodegroups[]' --output text 2>/dev/null); do
			echo "  nodegroup $ng"
			run aws eks delete-nodegroup --region "$AWS_REGION" \
				--cluster-name "$AWS_CLUSTER" --nodegroup-name "$ng"
			[ "$DELETE" = yes ] && aws eks wait nodegroup-deleted --region "$AWS_REGION" \
				--cluster-name "$AWS_CLUSTER" --nodegroup-name "$ng" 2>/dev/null || true
		done
		run aws eks delete-cluster --region "$AWS_REGION" --name "$AWS_CLUSTER"
	else
		echo "  no cluster $AWS_CLUSTER"
	fi

	# These bill on their own and outlive the cluster. A NAT gateway is about
	# $1.10 a day before data charges, each load balancer about $0.55, and an
	# unattached volume bills until it is deleted.
	say "AWS: what bills after the cluster is gone"
	for nat in $(aws ec2 describe-nat-gateways --region "$AWS_REGION" \
		--filter Name=state,Values=available --query 'NatGateways[].NatGatewayId' \
		--output text 2>/dev/null); do
		echo "  NAT gateway $nat"
		run aws ec2 delete-nat-gateway --region "$AWS_REGION" --nat-gateway-id "$nat"
	done
	for lb in $(aws elbv2 describe-load-balancers --region "$AWS_REGION" \
		--query 'LoadBalancers[].LoadBalancerArn' --output text 2>/dev/null); do
		echo "  load balancer $lb"
		run aws elbv2 delete-load-balancer --region "$AWS_REGION" --load-balancer-arn "$lb"
	done
	for vol in $(aws ec2 describe-volumes --region "$AWS_REGION" \
		--filters Name=status,Values=available --query 'Volumes[].VolumeId' \
		--output text 2>/dev/null); do
		echo "  unattached volume $vol"
		run aws ec2 delete-volume --region "$AWS_REGION" --volume-id "$vol"
	done
	for eip in $(aws ec2 describe-addresses --region "$AWS_REGION" \
		--query 'Addresses[?AssociationId==null].AllocationId' --output text 2>/dev/null); do
		echo "  idle elastic IP $eip"
		run aws ec2 release-address --region "$AWS_REGION" --allocation-id "$eip"
	done
	if [ "$NUKE" = yes ]; then
		# The closest thing AWS has to a delete-all: the stacks that created
		# the cluster and its network, then the things created outside them.
		say "AWS: stacks, buckets, registries"
		for st in $(aws cloudformation describe-stacks --region "$AWS_REGION" \
			--query 'Stacks[?starts_with(StackName, `eksctl-`)].StackName' \
			--output text 2>/dev/null); do
			echo "  stack $st"
			run aws cloudformation delete-stack --region "$AWS_REGION" --stack-name "$st"
		done
		for b in $(aws s3api list-buckets --query 'Buckets[].Name' --output text 2>/dev/null); do
			case "$b" in
			artio-demo-*|*-artio-*)
				echo "  bucket $b"
				# A bucket with objects in it will not delete; empty it first.
				run aws s3 rm "s3://$b" --recursive
				run aws s3api delete-bucket --bucket "$b" --region "$AWS_REGION"
				;;
			esac
		done
		for r in $(aws ecr describe-repositories --region "$AWS_REGION" \
			--query 'repositories[].repositoryName' --output text 2>/dev/null); do
			echo "  ECR repository $r"
			run aws ecr delete-repository --region "$AWS_REGION" --repository-name "$r" --force
		done
	fi

	echo "  still running (check by hand):"
	aws ec2 describe-instances --region "$AWS_REGION" \
		--filters Name=instance-state-name,Values=running \
		--query 'Reservations[].Instances[].[InstanceId,InstanceType]' --output text 2>/dev/null |
		sed 's/^/    /' || true
fi

# ── GCP ─────────────────────────────────────────────────────────────
say "GCP ($GCP_PROJECT, $GCP_REGION)"
if [ -z "$GCP_PROJECT" ]; then
	# No default: --nuke deletes the whole project, so it is never guessed.
	echo "  GCP_PROJECT not set; skipped"
elif ! command -v gcloud >/dev/null 2>&1; then
	echo "  gcloud not installed"
else
	if gcloud container clusters describe "$GCP_CLUSTER" --region "$GCP_REGION" \
		--project "$GCP_PROJECT" >/dev/null 2>&1; then
		echo "  cluster $GCP_CLUSTER exists"
		run gcloud container clusters delete "$GCP_CLUSTER" --region "$GCP_REGION" \
			--project "$GCP_PROJECT" --quiet
	else
		echo "  no cluster $GCP_CLUSTER (or no permission to see it)"
	fi
	echo "  buckets:"
	gcloud storage buckets list --project "$GCP_PROJECT" --format='value(name)' 2>/dev/null |
		sed 's/^/    gs:\/\//' || echo "    (no permission to list)"

	if [ "$NUKE" = yes ]; then
		# This is GCP's delete-all, and it is the whole project. Everything in
		# it goes: clusters, buckets, BigLake datasets, service accounts, the
		# lot. The project is recoverable for 30 days and then is not.
		say "GCP: delete the project"
		echo "  project $GCP_PROJECT — everything in it, recoverable for 30 days"
		run gcloud projects delete "$GCP_PROJECT" --quiet
	fi
fi

# ── Azure ───────────────────────────────────────────────────────────
say "Azure (resource group $AZ_GROUP)"
if ! command -v az >/dev/null 2>&1; then
	echo "  az CLI not installed (brew install azure-cli). Azure's delete-all is"
	echo "  the resource group — everything inside one goes with it:"
	echo "    az login"
	echo "    az group list --output table            # find the ones to remove"
	echo "    az group delete --name $AZ_GROUP --yes"
	echo
	echo "  A Databricks workspace lives in its own resource group, usually a"
	echo "  managed one named after the workspace. Deleting the workspace's own"
	echo "  group removes the managed one with it; check both are gone."
elif [ "$NUKE" = yes ]; then
	# Azure's delete-all: every group, which is every resource.
	for g in $(az group list --query '[].name' --output tsv 2>/dev/null); do
		echo "  resource group $g"
		run az group delete --name "$g" --yes --no-wait
	done
else
	run az group delete --name "$AZ_GROUP" --yes
fi

# ── local ───────────────────────────────────────────────────────────
say "local"
if command -v docker >/dev/null 2>&1; then
	echo "  containers still up:"
	docker ps --format '    {{.Names}}' || true
	echo "  stop the qualification rig with: sh qualification/rig.sh down"
fi
if command -v kind >/dev/null 2>&1 && kind get clusters 2>/dev/null | grep -q .; then
	echo "  kind clusters: $(kind get clusters 2>/dev/null | tr '\n' ' ')"
	echo "  delete with: kind delete cluster --name artio-qual"
fi

if [ "$DELETE" = no ]; then
	printf '\nNothing was deleted.\n'
	printf '  --delete  the clusters, and what bills alongside them\n'
	printf '  --nuke    the containing project / resource group / stacks\n'
fi
if [ "$NUKE" = yes ]; then
	printf '\nCheck the bill in 24 hours. A sweep by resource type is thorough\n'
	printf 'and is not a proof: anything created outside the names this script\n'
	printf 'knows about is still there.\n'
fi
