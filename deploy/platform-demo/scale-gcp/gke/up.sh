#!/bin/sh
# Everything the GCP scale runs need, in one project, from nothing. Idempotent:
# a step whose result exists is skipped. Run with an owner's gcloud login; the
# runs themselves use the service account this makes, never that login.
#
#   PROJECT=<project id> scale-gcp/gke/up.sh [step ...]
#
# Steps, in order (all when none is named):
#   apis      enable the services
#   lake      the lake bucket, the BigLake Iceberg catalog, the runner service account
#   vault     the runner's key and the names, into the estate's Vault (secret/artio/cloud/gcp)
#   release   the private release bucket, with the platform release published into it
#   install   install the platform on this machine from that bucket, with curl
#   cluster   the GKE Autopilot cluster, workload identity for the agent, Artifact Registry
#   image     the GKE agent image, the platform installed into it from the release bucket
#   bus       Artio Orchestra's bus in the cluster
#   agent     the GKE agent (Helm)
#
# REGION (default us-central1), CLUSTER (artio-scale), CATALOG (artio_scale),
# ARTIO_VERSION (the release in scale-gcp/.release/latest.txt) and
# AGENT_CPU / AGENT_MEMORY / AGENT_SCRATCH (the ETL pod: 8, 32Gi, 200Gi).
set -eu
H=$(cd "$(dirname "$0")/.." && pwd); DEMO=$(cd "$H/.." && pwd); X=$(cd "$DEMO/../../.." && pwd)
: "${PROJECT:?set PROJECT to the GCP project id}"
REGION=${REGION:-us-central1}; CLUSTER=${CLUSTER:-artio-scale}; CATALOG=${CATALOG:-artio_scale}
BUCKET=${BUCKET:-artio-scale-lake-$PROJECT}; RELBUCKET=${RELBUCKET:-artio-scale-release-$PROJECT}
SA_NAME=artio-scale-runner; SA="$SA_NAME@$PROJECT.iam.gserviceaccount.com"
REPO="$REGION-docker.pkg.dev/$PROJECT/artio-scale"
VERSION=${ARTIO_VERSION:-$(cat "$H/.release/latest.txt")}
RELEASE_URL="https://storage.googleapis.com/$RELBUCKET/artio"
ST="$H/.state/gke"; mkdir -p "$ST"; chmod 700 "$ST"
KUBE="$ST/kubeconfig"
g() { gcloud --project "$PROJECT" --quiet "$@"; }
say() { printf '\033[1m%s\033[0m\n' "$*"; }

step_apis() {
	say "apis"
	g services enable storage.googleapis.com biglake.googleapis.com bigquery.googleapis.com \
		container.googleapis.com artifactregistry.googleapis.com iam.googleapis.com \
		iamcredentials.googleapis.com cloudresourcemanager.googleapis.com
}

step_lake() {
	say "lake: gs://$BUCKET, catalog $CATALOG, $SA"
	g storage buckets describe "gs://$BUCKET" >/dev/null 2>&1 ||
		g storage buckets create "gs://$BUCKET" --location="$REGION" --uniform-bucket-level-access
	g biglake iceberg catalogs describe "$CATALOG" >/dev/null 2>&1 ||
		g biglake iceberg catalogs create "$CATALOG" --catalog-type biglake \
			--default-location "gs://$BUCKET/warehouse" --credential-mode end-user
	g iam service-accounts describe "$SA" >/dev/null 2>&1 ||
		g iam service-accounts create "$SA_NAME" --display-name "artio scale runner"
	for role in roles/biglake.admin roles/serviceusage.serviceUsageConsumer roles/bigquery.user; do
		g projects add-iam-policy-binding "$PROJECT" --member "serviceAccount:$SA" --role "$role" --condition=None >/dev/null
	done
	g storage buckets add-iam-policy-binding "gs://$BUCKET" --member "serviceAccount:$SA" --role roles/storage.objectAdmin >/dev/null
}

# The key goes from gcloud to Vault through a file only this user can read,
# and the file is removed; it is never printed.
step_vault() {
	say "vault: secret/artio/cloud/gcp"
	. "$DEMO/.state/vault/root.env"
	key="$ST/key.json"
	(umask 077; g iam service-accounts keys create "$key" --iam-account "$SA" >/dev/null)
	python3 - "$key" "$PROJECT" "$BUCKET" "$CATALOG" "$DEMO/.state/vault/gcp-key.json" <<'PY' | curl -sf -o /dev/null -H "X-Vault-Token: $VAULT_ROOT_TOKEN" -X POST --data @- http://127.0.0.1:18300/v1/secret/data/artio/cloud/gcp
import base64, json, sys
key, project, bucket, catalog, keyfile = sys.argv[1:6]
print(json.dumps({"data": {
    "GCP_PROJECT": project, "ARTIO_GCS_BUCKET": bucket, "GCP_BIGLAKE_CATALOG": catalog,
    "GOOGLE_APPLICATION_CREDENTIALS_B64": base64.b64encode(open(key, "rb").read()).decode(),
    # The contracts read CATALOG_PROPS from here by reference; it names the
    # key file vault/env.sh writes from GOOGLE_APPLICATION_CREDENTIALS_B64.
    "CATALOG_URI": "https://biglake.googleapis.com/iceberg/v1/restcatalog",
    "CATALOG_PROPS": f"warehouse=bl://projects/{project}/catalogs/{catalog},gcp.project={project},"
                     f"gcp.catalog={catalog},gcp.credentials-file={keyfile}",
    "LANDED_PREFIX": f"gs://{bucket}/landed"}}))
PY
	rm -f "$key"
	echo "  written (the key is not shown)"
}

step_release() {
	say "release: $VERSION -> gs://$RELBUCKET/artio (private)"
	g storage buckets describe "gs://$RELBUCKET" >/dev/null 2>&1 ||
		g storage buckets create "gs://$RELBUCKET" --location="$REGION" --uniform-bucket-level-access \
			--public-access-prevention
	cp "$X/artio-ingest/release/install.sh" "$H/.release/install.sh"
	g storage rsync -r "$H/.release" "gs://$RELBUCKET/artio"
	g storage buckets add-iam-policy-binding "gs://$RELBUCKET" --member "serviceAccount:$SA" --role roles/storage.objectViewer >/dev/null
}

# The customer's procedure, on this machine: curl the installer from the
# private bucket and run it, with a token for the bucket. What was installed
# before (by the local rehearsal) is replaced by what the bucket serves.
step_install() {
	say "install: curl $RELEASE_URL/install.sh | sh"
	T=$(gcloud auth print-access-token)
	curl -fsSL -H "Authorization: Bearer $T" "$RELEASE_URL/install.sh" |
		ARTIO_DOWNLOAD_TOKEN=$T sh -s -- --base-url "$RELEASE_URL" --version "$VERSION"
}

step_cluster() {
	say "cluster: $CLUSTER (Autopilot, $REGION)"
	g container clusters describe "$CLUSTER" --region "$REGION" >/dev/null 2>&1 ||
		g container clusters create-auto "$CLUSTER" --region "$REGION" --release-channel regular
	export KUBECONFIG="$KUBE"
	g container clusters get-credentials "$CLUSTER" --region "$REGION" >/dev/null
	g iam service-accounts add-iam-policy-binding "$SA" --role roles/iam.workloadIdentityUser \
		--member "serviceAccount:$PROJECT.svc.id.goog[artio-orchestra/artio-orchestra-agent]" >/dev/null
	g artifacts repositories describe artio-scale --location "$REGION" >/dev/null 2>&1 ||
		g artifacts repositories create artio-scale --repository-format=docker --location "$REGION"
}

step_image() {
	say "image: $REPO/artio-orchestra-agent:$VERSION"
	sed "s/\"bl:\/\/projects\/[^\"]*\"/\"bl:\/\/projects\/$PROJECT\/catalogs\/$CATALOG\"/; s/\"gcp.project\": \"[^\"]*\"/\"gcp.project\": \"$PROJECT\"/; s/\"gcp.catalog\": \"[^\"]*\"/\"gcp.catalog\": \"$CATALOG\"/" \
		"$DEMO/etl/catalogs.gke.json" >"$H/gke/catalogs.gke.json"
	gcloud auth print-access-token | docker login -u oauth2accesstoken --password-stdin "https://$REGION-docker.pkg.dev" >/dev/null
	ARTIO_DOWNLOAD_TOKEN=$(gcloud auth print-access-token) docker buildx build --platform linux/amd64 \
		-f "$H/gke/agent.Dockerfile" --build-context artio-orchestra="$X/artio-orchestra" --build-context demo="$DEMO" \
		--build-arg RELEASE_URL="$RELEASE_URL" --build-arg ARTIO_VERSION="$VERSION" \
		--build-arg INSTALL_SHA256="$(shasum -a 256 "$H/.release/install.sh" | awk '{print $1}')" \
		--secret id=artio_token,env=ARTIO_DOWNLOAD_TOKEN -t "$REPO/artio-orchestra-agent:$VERSION" --push "$H/gke"
}

# put_secret NAME KEY=VALUE...: create or replace a Secret in artio-orchestra
# with no value on a command line (ps shows a process's arguments to every
# user): the manifest goes to kubectl on stdin, each value base64-encoded by
# the shell's printf, a builtin, as cloud/artio/daemon.sh does.
put_secret() {
	_ps_name=$1; shift
	{
		printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\ntype: Opaque\ndata:\n' "$_ps_name"
		for _ps_kv in "$@"; do
			printf '  %s: %s\n' "${_ps_kv%%=*}" "$(printf '%s' "${_ps_kv#*=}" | base64 | tr -d '\n')"
		done
	} | kubectl -n artio-orchestra apply -f - >/dev/null
}

step_bus() {
	say "bus: artio-orchestra-bus in the cluster"
	export KUBECONFIG="$KUBE"
	kubectl get namespace artio-orchestra >/dev/null 2>&1 || kubectl create namespace artio-orchestra
	if ! kubectl -n artio-orchestra get secret artio-orchestra-bus-password >/dev/null 2>&1; then
		(umask 077; openssl rand -hex 24 | tr -d "\n" >"$ST/bus-password")
		kubectl -n artio-orchestra create secret generic artio-orchestra-bus-password --from-file=password="$ST/bus-password" >/dev/null
		put_secret artio-orchestra-bus-database \
			dsn="postgres://artio-orchestra:$(cat "$ST/bus-password")@artio-orchestra-bus.artio-orchestra.svc.cluster.local:5432/artio-orchestra?sslmode=disable"
	fi
	kubectl apply -f "$H/gke/bus.yaml"
	kubectl -n artio-orchestra rollout status statefulset/artio-orchestra-bus --timeout=10m
}

step_agent() {
	say "agent: gke-agent (${AGENT_CPU:-8} CPU, ${AGENT_MEMORY:-32Gi}, scratch ${AGENT_SCRATCH:-200Gi})"
	export KUBECONFIG="$KUBE"
	sed -e "s|REPLACE_SA|$SA|; s|REPLACE_IMAGE|$REPO/artio-orchestra-agent|; s|REPLACE_TAG|$VERSION|" \
		-e "s|REPLACE_CPU|${AGENT_CPU:-8}|g; s|REPLACE_MEMORY|${AGENT_MEMORY:-32Gi}|g; s|REPLACE_SCRATCH|${AGENT_SCRATCH:-200Gi}|" \
		"$H/gke/agent-values.yaml" >"$ST/agent-values.yaml"
	kubectl -n artio-orchestra create configmap artio-etl-env --from-literal=GOMEMLIMIT="${ETL_GOMEMLIMIT:-26GiB}" \
		--from-literal=ARTIO_ETL_MEMORY="${ETL_MEMORY:-20GiB}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
	helm dependency build "$X/artio-orchestra/deploy/helm/agent" >/dev/null 2>&1 || true
	helm upgrade --install artio-orchestra-agent "$X/artio-orchestra/deploy/helm/agent" -n artio-orchestra -f "$ST/agent-values.yaml" --wait --timeout 20m
	kubectl -n artio-orchestra get pods -o wide
}

ALL="apis lake vault release install cluster image bus agent"
# shellcheck disable=SC2048 # step names are single words; the split is intended
for s in ${*:-$ALL}; do "step_$s"; done
