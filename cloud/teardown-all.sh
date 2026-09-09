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
#   sh cloud/teardown-all.sh --delete   # delete it
#
# Each cloud is independent: a missing CLI or missing credentials skips that
# cloud and says so, rather than failing the run. Nothing here is reversible.
set -eu

DELETE=no
[ "${1:-}" = "--delete" ] && DELETE=yes

AWS_REGION=${AWS_REGION:-us-east-1}
AWS_CLUSTER=${AWS_CLUSTER:-snook-demo}
GCP_PROJECT=${GCP_PROJECT:-snook-demo-260905}
GCP_REGION=${GCP_REGION:-us-central1}
GCP_CLUSTER=${GCP_CLUSTER:-snook-demo}
AZ_GROUP=${AZ_GROUP:-snook-demo}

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
	echo "  still running (check by hand):"
	aws ec2 describe-instances --region "$AWS_REGION" \
		--filters Name=instance-state-name,Values=running \
		--query 'Reservations[].Instances[].[InstanceId,InstanceType]' --output text 2>/dev/null |
		sed 's/^/    /' || true
fi

# ── GCP ─────────────────────────────────────────────────────────────
say "GCP ($GCP_PROJECT, $GCP_REGION)"
if ! command -v gcloud >/dev/null 2>&1; then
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
fi

# ── Azure ───────────────────────────────────────────────────────────
say "Azure (resource group $AZ_GROUP)"
if ! command -v az >/dev/null 2>&1; then
	echo "  az CLI not installed. Deleting the resource group removes everything"
	echo "  in it in one step:"
	echo "    az group delete --name $AZ_GROUP --yes"
	echo "  Databricks workspaces are billed separately from the group's compute;"
	echo "  check the workspace is gone too."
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
	echo "  delete with: kind delete cluster --name snook-qual"
fi

if [ "$DELETE" = no ]; then
	printf '\nNothing was deleted. Re-run with --delete.\n'
fi
