#!/bin/sh
# Make this host the Artio Orchestra control plane.
#
# Artio Orchestra is Kubernetes-first: its charts, its NetworkPolicies and its identity
# model are written against a cluster, and running it any other way would be
# testing something this estate does not deploy. So this role installs k3s — a
# single-node Kubernetes — and the charts the repository already publishes.
#
# The bus is the Postgres transport rather than Kafka (ADR 0002): the same
# MessageBus contract, one process instead of a broker, on a box whose job is
# the control plane rather than the data path.
#
# Images come from one of two places, in this order:
#
#   a pull secret, when secrets.env carries GHCR_USERNAME and GHCR_TOKEN
#   a local tarball, when /opt/xogta/images/*.tar exists — built elsewhere for
#   linux/amd64 and copied here, for an estate with no registry access
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/lib.sh"

need_root
os_check

: "${XOGTA_ESTATE_CONF:=/etc/xogta/estate.conf}"
# shellcheck disable=SC1090
. "$XOGTA_ESTATE_CONF"
THIS_BIND_IP=${THIS_BIND_IP:-${THIS_MESH_IP:-}}
: "${THIS_BIND_IP:?estate.conf must set THIS_BIND_IP}"
TRANSPORT=${TRANSPORT:-wireguard}
PRIVATE_CIDR=${PRIVATE_CIDR:-10.77.0.0/24}
: "${MESH_IF:=wg0}"
: "${MESH_PORT:=51820}"

ARTIO_ORCHESTRA_NS=${ARTIO_ORCHESTRA_NS:-artio-orchestra}
ARTIO_ORCHESTRA_VERSION=${ARTIO_ORCHESTRA_IMAGE_TAG:-0.1.0}
ARTIO_ORCHESTRA_API_PORT=${ARTIO_ORCHESTRA_API_PORT:-8080}
ARTIO_ORCHESTRA_NODEPORT=${ARTIO_ORCHESTRA_NODEPORT:-30080}
CHARTS=$here/charts
[ -d "$CHARTS/master" ] || fail "the role archive has no charts/master (package-estate.sh copies them from the artio-orchestra repository)"

tls_prepare

step "packages"
pkg_install ca-certificates curl openssl

step "network"
net_setup "$TRANSPORT"

step "k3s"
if ! command -v k3s >/dev/null 2>&1; then
	# The API server answers on the mesh address and nowhere else: this is a
	# control plane for this estate, not a cluster on the internet. Traefik and
	# ServiceLB are left out — nothing here needs an ingress controller, and
	# the one Service is reached over the mesh.
	curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC="server \
		--bind-address $THIS_BIND_IP \
		--advertise-address $THIS_BIND_IP \
		--node-ip $THIS_BIND_IP \
		--tls-san $THIS_BIND_IP \
		--disable traefik \
		--disable servicelb \
		--write-kubeconfig-mode 0600" sh -
fi
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
for _ in $(seq 1 60); do k3s kubectl get nodes >/dev/null 2>&1 && break; sleep 2; done
k3s kubectl get nodes >/dev/null 2>&1 || fail "k3s did not come up"
say "k3s up: $(k3s kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}')"

step "helm"
if ! command -v helm >/dev/null 2>&1; then
	curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash >/dev/null
fi

step "namespace and images"
k3s kubectl get namespace "$ARTIO_ORCHESTRA_NS" >/dev/null 2>&1 || k3s kubectl create namespace "$ARTIO_ORCHESTRA_NS" >/dev/null
image_repo=ghcr.io/xogtatech/artio-orchestra-master
if [ -r /etc/xogta/secrets.env ]; then
	# shellcheck disable=SC1091
	. /etc/xogta/secrets.env
fi
if [ -n "${GHCR_USERNAME:-}" ] && [ -n "${GHCR_TOKEN:-}" ]; then
	k3s kubectl -n "$ARTIO_ORCHESTRA_NS" delete secret ghcr --ignore-not-found >/dev/null
	k3s kubectl -n "$ARTIO_ORCHESTRA_NS" create secret docker-registry ghcr \
		--docker-server=ghcr.io --docker-username="$GHCR_USERNAME" --docker-password="$GHCR_TOKEN" >/dev/null
	pull_secret=ghcr
	say "image pull secret installed for ghcr.io"
elif ls /opt/xogta/images/*.tar >/dev/null 2>&1; then
	for t in /opt/xogta/images/*.tar; do
		say "importing $(basename "$t")"
		k3s ctr images import "$t" >/dev/null
	done
	pull_secret=""
	say "images imported into containerd; the chart will not pull"
else
	fail "no image source: set GHCR_USERNAME and GHCR_TOKEN in secrets.env, or place image tarballs in /opt/xogta/images"
fi

step "bus"
# The Postgres bus, from the chart the repository already ships.
helm upgrade --install artio-orchestra-bus "$CHARTS/postgres" \
	--namespace "$ARTIO_ORCHESTRA_NS" --wait --timeout 10m >/dev/null
say "bus up"

step "master"
values=/etc/xogta/artio-orchestra-master-values.yaml
cat >"$values" <<EOF
# Written by the estate installer. The control plane for this estate: one
# replica, the Postgres bus, and header authentication because the only thing
# that reaches the API is the mesh.
transport: postgres
master:
  tenantId: ${ESTATE_NAME:-xogta}
  replicas: 1
  storageBackend: postgres
  updateStrategy: Recreate
  image:
    repository: $image_repo
    tag: "$ARTIO_ORCHESTRA_VERSION"
    pullPolicy: IfNotPresent
  api:
    port: $ARTIO_ORCHESTRA_API_PORT
  auth:
    mode: header
    adminRole: ${ARTIO_ORCHESTRA_ADMIN_ROLE:-artio-orchestra-admins}
    headerRolesTrusted: true
EOF
if [ -n "$pull_secret" ]; then
	printf '  imagePullSecrets:\n    - name: %s\n' "$pull_secret" >>"$values"
fi
helm upgrade --install artio-orchestra-master "$CHARTS/master" \
	--namespace "$ARTIO_ORCHESTRA_NS" -f "$values" --wait --timeout 15m >/dev/null ||
	{ k3s kubectl -n "$ARTIO_ORCHESTRA_NS" get pods; fail "the master chart did not become ready"; }

# One way in, on the mesh: a NodePort the mesh address answers on. The chart's
# Service is ClusterIP, which nothing outside the cluster can reach.
k3s kubectl -n "$ARTIO_ORCHESTRA_NS" patch service artio-orchestra-master-api \
	-p "{\"spec\":{\"type\":\"NodePort\",\"ports\":[{\"port\":$ARTIO_ORCHESTRA_API_PORT,\"targetPort\":$ARTIO_ORCHESTRA_API_PORT,\"nodePort\":$ARTIO_ORCHESTRA_NODEPORT,\"name\":\"http\"}]}}" >/dev/null

step "metrics"
metrics_node
metrics_server

step "firewall"
# k3s needs its own traffic on the mesh; fw_apply already trusts the mesh
# interface, and the cluster's pod network is internal to this host.
fw_apply "$TRANSPORT" "$PRIVATE_CIDR" "${SSH_PORT:-22}" "$MESH_PORT"

step "ready"
if wait_http "http://$THIS_BIND_IP:$ARTIO_ORCHESTRA_NODEPORT/health/ready" 120; then
	say "artio-orchestra master ready at http://$THIS_BIND_IP:$ARTIO_ORCHESTRA_NODEPORT"
else
	k3s kubectl -n "$ARTIO_ORCHESTRA_NS" get pods
	fail "the master API did not answer /health/ready"
fi
say "done: artio-orchestra. kubeconfig at /etc/rancher/k3s/k3s.yaml"
