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
# With Agents in the estate (the agent role, on source hosts) it also gives
# them their way in: a database role each on the bus, and that database over
# TLS on the mesh ("agents" below). Whoever reaches the Master's API then
# decides what those hosts run, so the API stops trusting the mesh and answers
# this host alone.
#
# Images come from one of two places, in this order:
#
#   a pull secret, when secrets.env carries GHCR_USERNAME and GHCR_TOKEN
#   a local tarball, when /opt/xogta/images/*.tar exists — built elsewhere for
#   linux/amd64 and copied here, for an estate with no registry access
set -eu

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is copied beside this script in the role archive (package-estate.sh), so it is not at this path in the repo
. "$here/lib.sh"

need_root
os_check

: "${XOGTA_ESTATE_CONF:=/etc/xogta/estate.conf}"
# shellcheck disable=SC1090 # the estate description install.sh passes in XOGTA_ESTATE_CONF; its path is known only at install time
. "$XOGTA_ESTATE_CONF"
THIS_BIND_IP=${THIS_BIND_IP:-${THIS_MESH_IP:-}}
: "${THIS_BIND_IP:?estate.conf must set THIS_BIND_IP}"
TRANSPORT=${TRANSPORT:-wireguard}
PRIVATE_CIDR=${PRIVATE_CIDR:-10.77.0.0/24}
: "${MESH_IF:=wg0}"
: "${MESH_PORT:=51820}"

ARTIO_ORCHESTRA_NS=${ARTIO_ORCHESTRA_NS:-artio-orchestra}
# The image tag package-estate.sh recorded from the artio-orchestra release the
# charts came from; ARTIO_ORCHESTRA_IMAGE_TAG overrides it.
ARTIO_ORCHESTRA_VERSION=${ARTIO_ORCHESTRA_IMAGE_TAG:-$(cat "$here/orchestra-image-tag" 2>/dev/null || true)}
[ -n "$ARTIO_ORCHESTRA_VERSION" ] || fail "no image tag: the archive has no orchestra-image-tag and ARTIO_ORCHESTRA_IMAGE_TAG is not set"
ARTIO_ORCHESTRA_API_PORT=${ARTIO_ORCHESTRA_API_PORT:-8080}
# The Master API is served on the mesh over https only, on this port, with
# this host's estate certificate (the CA the vault links verify against); the
# chart's own Service stays ClusterIP, reached from this host alone.
ARTIO_ORCHESTRA_API_TLS_PORT=${ARTIO_ORCHESTRA_API_TLS_PORT:-30443}
ARTIO_ORCHESTRA_BUS_TLS_PORT=${ARTIO_ORCHESTRA_BUS_TLS_PORT:-30432}
TLS=/etc/xogta/tls
# The source hosts with the agent role, by name (estate.sh).
ORCHESTRA_AGENTS=${ORCHESTRA_AGENTS:-}

# Pinned upstream releases this role installs when the host does not already
# have them, each with the sha256 the download must match. Bumping one means
# changing the version and its checksums together, from the project's own
# published sums.
K3S_VERSION=v1.37.3+k3s1
K3S_TAG=v1.37.3%2Bk3s1
K3S_RELEASE=https://github.com/k3s-io/k3s/releases/download/$K3S_TAG
K3S_SHA256_AMD64=08ff1663d3e1aa392785c3d8928a33b296ccb6753037e00b490ce35a9810ec3c
K3S_SHA256_ARM64=7bbdc4f00188922273a26ab6309a9faa5ae197bd9665a2c30f9449a51693af84
K3S_INSTALL_SH_SHA256=ed01f89fd977bf20ac1516bbebf8370bf3ddbaa55dac8aba610956a4c78cc00b
HELM_VERSION=v3.22.2
HELM_SHA256_AMD64=ceb5ab7ba9f8e973a79c23fe68b5932dbf4f943cb2de0679aaf54e68794a9ffd
HELM_SHA256_ARM64=1206981b10ab2ec836a94c9b9041712baf465d58bf89841d57366d4e04c80e7d

CHARTS=$here/charts
[ -d "$CHARTS/master" ] || fail "the role archive has no charts/master (package-estate.sh copies them from the artio-orchestra repository)"

tls_prepare

for f in ca.pem host.crt host.key; do
	[ -s "$TLS/$f" ] || fail "no $TLS/$f: estate.sh pushes this host's estate certificate before the role runs"
done

step "packages"
pkg_install ca-certificates curl openssl perl stunnel4 # perl is for pg_scram

step "network"
net_setup "$TRANSPORT"

step "k3s"
if ! command -v k3s >/dev/null 2>&1; then
	# The API server answers on the mesh address and nowhere else: this is a
	# control plane for this estate, not a cluster on the internet. Traefik and
	# ServiceLB are left out — nothing here needs an ingress controller, and
	# the one Service is reached over the mesh.
	#
	# Nothing is piped from the internet into a root shell. The k3s binary and
	# k3s's install script (which writes the systemd unit) are fetched at a
	# pinned release and checked against the sha256s below, taken from that
	# release's sha256sum-<arch>.txt and from the script at its tag; the
	# script then installs the binary already in place rather than
	# downloading its own. K3S_BINARY_URL with K3S_BINARY_SHA256, and
	# K3S_INSTALL_SCRIPT_URL with K3S_INSTALL_SCRIPT_SHA256, name others.
	a=$(host_arch)
	if [ -n "${K3S_BINARY_URL:-}" ]; then
		k3s_url=$K3S_BINARY_URL
		[ -n "${K3S_BINARY_SHA256:-}" ] || fail "K3S_BINARY_URL is set: give K3S_BINARY_SHA256, the sha256 of that binary"
		k3s_want=$K3S_BINARY_SHA256
	else
		case $a in
			amd64 ) k3s_url=$K3S_RELEASE/k3s k3s_want=$K3S_SHA256_AMD64 ;;
			arm64 ) k3s_url=$K3S_RELEASE/k3s-arm64 k3s_want=$K3S_SHA256_ARM64 ;;
		esac
	fi
	if [ -n "${K3S_INSTALL_SCRIPT_URL:-}" ]; then
		k3s_script_url=$K3S_INSTALL_SCRIPT_URL
		[ -n "${K3S_INSTALL_SCRIPT_SHA256:-}" ] || fail "K3S_INSTALL_SCRIPT_URL is set: give K3S_INSTALL_SCRIPT_SHA256, the sha256 of that script"
		k3s_script_want=$K3S_INSTALL_SCRIPT_SHA256
	else
		k3s_script_url=https://raw.githubusercontent.com/k3s-io/k3s/$K3S_TAG/install.sh
		k3s_script_want=$K3S_INSTALL_SH_SHA256
	fi
	k3s_tmp=$(mktemp -d)
	fetch_pinned "$k3s_url" "$k3s_want" "$k3s_tmp/k3s" || fail "k3s binary not installed (see above)"
	fetch_pinned "$k3s_script_url" "$k3s_script_want" "$k3s_tmp/install.sh" || fail "k3s install script not run (see above)"
	install -m 0755 "$k3s_tmp/k3s" /usr/local/bin/k3s
	INSTALL_K3S_SKIP_DOWNLOAD=true INSTALL_K3S_EXEC="server \
		--bind-address $THIS_BIND_IP \
		--advertise-address $THIS_BIND_IP \
		--node-ip $THIS_BIND_IP \
		--tls-san $THIS_BIND_IP \
		--disable traefik \
		--disable servicelb \
		--write-kubeconfig-mode 0600" sh "$k3s_tmp/install.sh"
	rm -rf "$k3s_tmp"
	say "k3s $K3S_VERSION installed"
fi
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
# "get nodes" succeeds with an empty list before this node has registered, so
# the wait is for the node itself to be Ready.
for _ in $(seq 1 90); do
	k3s kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready" { ok = 1 } END { exit !ok }' && break
	sleep 2
done
k3s kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready" { ok = 1 } END { exit !ok }' ||
	fail "k3s did not come up (no Ready node)"
say "k3s up: $(k3s kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}')"

step "helm"
if ! command -v helm >/dev/null 2>&1; then
	# The release tarball at a pinned version, checked against the sha256 below
	# (helm's own .sha256sum for that file), rather than helm's moving install
	# script piped into a root shell. HELM_URL names another tarball, with
	# HELM_SHA256.
	a=$(host_arch)
	if [ -n "${HELM_URL:-}" ]; then
		helm_url=$HELM_URL
		[ -n "${HELM_SHA256:-}" ] || fail "HELM_URL is set: give HELM_SHA256, the sha256 of that archive"
		helm_want=$HELM_SHA256
	else
		helm_url=https://get.helm.sh/helm-$HELM_VERSION-linux-$a.tar.gz
		case $a in
			amd64 ) helm_want=$HELM_SHA256_AMD64 ;;
			arm64 ) helm_want=$HELM_SHA256_ARM64 ;;
		esac
	fi
	helm_tmp=$(mktemp -d)
	fetch_pinned "$helm_url" "$helm_want" "$helm_tmp/helm.tgz" || fail "helm not installed (see above)"
	tar -xzf "$helm_tmp/helm.tgz" -C "$helm_tmp"
	helm_bin=$(find "$helm_tmp" -type f -name helm | sed -n 1p)
	[ -n "$helm_bin" ] || fail "$helm_url has no helm binary"
	install -m 0755 "$helm_bin" /usr/local/bin/helm
	rm -rf "$helm_tmp"
	say "helm $(helm version --short 2>/dev/null) installed"
fi

step "namespace and images"
k3s kubectl get namespace "$ARTIO_ORCHESTRA_NS" >/dev/null 2>&1 || k3s kubectl create namespace "$ARTIO_ORCHESTRA_NS" >/dev/null
image_repo=ghcr.io/xogtatech/artio-orchestra-master
if [ -r /etc/xogta/secrets.env ]; then
	# shellcheck disable=SC1091 # /etc/xogta/secrets.env exists only on an installed host (estate.sh writes it)
	. /etc/xogta/secrets.env
fi
if [ -n "${GHCR_USERNAME:-}" ] && [ -n "${GHCR_TOKEN:-}" ]; then
	# The token never reaches a command line (kube_secret, lib.sh).
	# An assignment, so that dockerconfigjson refusing a value stops the role.
	ghcr_config=$(dockerconfigjson ghcr.io "$GHCR_USERNAME" "$GHCR_TOKEN")
	k3s kubectl -n "$ARTIO_ORCHESTRA_NS" delete secret ghcr --ignore-not-found >/dev/null
	kube_secret "$ARTIO_ORCHESTRA_NS" ghcr --type=kubernetes.io/dockerconfigjson .dockerconfigjson "$ghcr_config"
	unset ghcr_config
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
	# The artio-orchestra images are public, so with neither a credential nor
	# tarballs the chart pulls anonymously. An air-gapped host fails at the
	# chart's --wait, with the pods' state printed below.
	pull_secret=""
	say "no pull secret or image tarballs; pulling $image_repo:$ARTIO_ORCHESTRA_VERSION anonymously"
fi

step "database"
# The charts take their credentials from Secrets the installer creates, as
# artio-orchestra's own kind smoke does: one Postgres in the namespace, holding
# the Master's state and the Postgres bus in separate tables. PostgreSQL reads
# its password only when it initialises its data directory, so a re-install
# reuses the one already in the Secret.
kc() { k3s kubectl -n "$ARTIO_ORCHESTRA_NS" "$@"; }
# kc_secret <name> <key> <value> ...: a Secret in the namespace, its values
# never on a command line (kube_secret, lib.sh).
kc_secret() { kube_secret "$ARTIO_ORCHESTRA_NS" "$@"; }
# pods_ready <release> <seconds>: every pod of the Helm release is Ready.
# "helm --wait" is not that: a container that starts, passes its first probe
# and then crash-loops (the notification worker refusing its channels did)
# left the role saying ready.
# A pod in the phase Failed never will be: k3s evicted it, for a full disk say,
# has started another and keeps the old one listed. Waited for as well, it made
# every later install fail.
pods_ready() {
	until_ready "$2" kc wait --for=condition=Ready pod --field-selector=status.phase!=Failed -l "app.kubernetes.io/instance=$1" >/dev/null
}
# restarts <release>: the containers' restart count, summed.
restarts() {
	rs_n=$(kc get pods --field-selector=status.phase!=Failed -l "app.kubernetes.io/instance=$1" \
		-o jsonpath='{range .items[*]}{range .status.containerStatuses[*]}{.restartCount}{" "}{end}{end}') && [ -n "$rs_n" ] || return 1
	printf '%s\n' "$rs_n" | awk '{ for (i = 1; i <= NF; i++) s += $i } END { print s + 0 }'
}

# account_here: a new namespace has its account "default" some moments later, and before that the cluster takes no pod in it.
account_here() {
	ac_n=0
	until ac_said=$(kc get serviceaccount default 2>&1); do
		ac_n=$((ac_n + 1))
		[ "$ac_n" -lt "${ACCOUNT_TRIES:-120}" ] || fail "the namespace $ARTIO_ORCHESTRA_NS has no service account \"default\" after $ac_n seconds, and without it no pod starts: $(printf '%s\n' "$ac_said" | tail -n 1). What runs here was left as it is. Look at the cluster (kubectl get nodes, journalctl -u k3s), and run this again"
		sleep 1
	done
}
# image_here <image>: brings it to this host before anything that runs is touched, as the charts
# would: by a pod of its own, with the same secret. That the pod then ends in an error is no
# matter, only that the image was there. When it was not, ih_why says why: what is wrong with the
# image, or, when the pod did not get as far, what that waits for ("ih_wait=yes").
image_here() {
	ih_n=0 ih_wait=yes ih_why="the cluster did not take the pod (above)"
	kc delete pod artio-image-check --ignore-not-found --wait >/dev/null 2>&1 || true
	ih_s=""; [ -z "$pull_secret" ] || ih_s="{\"name\":\"$pull_secret\"}"
	kc run artio-image-check --image="$1" --image-pull-policy=IfNotPresent --restart=Never --overrides="{\"spec\":{\"imagePullSecrets\":[$ih_s]}}" --command -- true >/dev/null || return 1
	while [ "$ih_n" -lt "${IMAGE_TRIES:-180}" ]; do
		ih_is=$(kc get pod artio-image-check -o 'jsonpath={.status.phase}|{.status.containerStatuses[0].imageID}|{.status.containerStatuses[0].state.waiting.reason}|{.status.containerStatuses[0].state.waiting.message}|{.status.conditions[?(@.type=="PodScheduled")].message}' 2>/dev/null) || ih_is="||||the cluster does not say how it is"
		ih_placed=${ih_is##*|} ih_is=${ih_is%|*} ih_wait=no
		case $ih_is in
			Succeeded* | Failed* | Running* | "Pending|"[!\|]* ) kc delete pod artio-image-check --ignore-not-found --wait=false >/dev/null 2>&1 || true; return 0 ;;
			*"|ErrImagePull|"* | *"|ImagePullBackOff|"* | *"|InvalidImageName|"* ) ih_why=${ih_is##*|}; [ "$ih_n" -lt 12 ] || break ;; # it may only have been a moment
			* ) ih_wait=yes ih_why=${ih_is#*|*|}; ih_why=$(printf '%s' "$ih_why" | tr '|' ' ') ih_why="${ih_placed:-${ih_why:-nothing is said of it}}" ;;
		esac
		ih_n=$((ih_n + 1)); sleep "${IMAGE_PAUSE:-5}"
	done
	kc delete pod artio-image-check --ignore-not-found --wait=false >/dev/null 2>&1 || true
	return 1
}
account_here
image_here "$image_repo:$ARTIO_ORCHESTRA_VERSION" || { [ "$ih_wait" = no ] ||
	fail "the pod that looks for the image $image_repo:$ARTIO_ORCHESTRA_VERSION did not start, so whether it is here is not known. It waits for this: $ih_why. What runs here was left as it is. Look at the node (kubectl describe node), and run this again"
	fail "the image $image_repo:$ARTIO_ORCHESTRA_VERSION cannot be had on this host${ih_why:+: $ih_why}. What runs here was left as it is. Let the host reach ghcr.io, or put a docker save of the image into /opt/xogta/images as a .tar, and run this again"; }
say "the Master's image is here"

kc delete pod --field-selector=status.phase=Failed >/dev/null 2>&1 || true
# db_password: the one that the control plane's database has, or a new one when there is none. That the cluster
# did not answer is not that there is none: a new one would shut the Master out of its database.
db_password() {
	dp_has=$(kc get secret artio-orchestra-postgres-auth --ignore-not-found -o 'jsonpath={.data.password}') ||
		fail "the cluster does not say whether Orchestra's database has a password already (above). Nothing was changed. Run this again"
	if [ -n "$dp_has" ]; then db_pass=$(printf '%s' "$dp_has" | base64 -d); [ -n "$db_pass" ] || fail "the Secret artio-orchestra-postgres-auth has a password that cannot be read. Nothing was changed"
	else
		db_pass=$(rand_hex 16)
		kc_secret artio-orchestra-postgres-auth password "$db_pass"
	fi
}
# db_password_in: the database takes its password from the Secret at its first start alone. So here, when the Secret's does not
# log in, it gets that one, over the socket in its own pod, and the Master starts again with it. That cures a host
# where an earlier installer made a new one. What is sent is what Postgres keeps of it, as a statement can get into its log.
db_password_in() {
	db_password # once more, as another install may have written it meanwhile
	if printf '%s\n' "$db_pass" | kc exec -i artio-orchestra-postgres-0 -- sh -c 'IFS= read -r PGPASSWORD; export PGPASSWORD
		exec psql -h "$(hostname -i | cut -d" " -f1)" -U artio-orchestra -d artio-orchestra -Atqc "SELECT 1"' >/dev/null 2>&1; then return 0; fi
	di_v=$(pg_scram "$db_pass") || return 1
	printf "ALTER ROLE \"artio-orchestra\" PASSWORD '%s';\n" "$di_v" |
		kc exec -i artio-orchestra-postgres-0 -- psql -q -v ON_ERROR_STOP=1 -U artio-orchestra -d artio-orchestra -f - >/dev/null || return 1
	say "the database had another password than its Secret, and has that one now"
	kc rollout restart deployment -l app.kubernetes.io/instance=artio-orchestra-master >/dev/null 2>&1 || true # there is none at a first install
}
db_password
# Where alerts go: the inventory's ALERT_CHANNELS_FILE, which estate.sh checked
# and pushed here (docs/ESTATE.md, "Alerts"). Without one the delivery worker
# still refuses to start with no channel at all, so it gets one that no job
# would name, on the loopback discard port: an alert then stays in Orchestra
# as "unknown notification channel", and nothing looks configured.
alerts=/etc/xogta/alerts/channels.json
if [ -s "$alerts" ]; then
	kc_secret artio-orchestra-notification-webhooks webhooks.json "$(cat "$alerts")"
else
	kc_secret artio-orchestra-notification-webhooks webhooks.json '{"no-channel-configured":"https://127.0.0.1:9/"}'
fi

db_values=/etc/xogta/artio-orchestra-postgres-values.yaml
cat >"$db_values" <<EOF
# Written by the estate installer: the control plane's own database.
fullnameOverride: artio-orchestra-postgres
postgres:
  database: artio-orchestra
  username: artio-orchestra
  auth:
    existingSecret: artio-orchestra-postgres-auth
    passwordKey: password
  tls:
    enabled: false
  storage:
    size: ${ARTIO_ORCHESTRA_PG_SIZE:-10Gi}
  backup:
    enabled: false
  restoreTest:
    enabled: false
EOF
helm upgrade --install artio-orchestra-postgres "$CHARTS/postgres" \
	--namespace "$ARTIO_ORCHESTRA_NS" -f "$db_values" --wait --timeout 10m >/dev/null ||
	{ kc get pods; fail "the control plane's database did not become ready"; }
pods_ready artio-orchestra-postgres 600 || { kc get pods; fail "the control plane's database pods are not Ready"; }
db_password_in || fail "the control plane's database did not take its password (above). Run this again"
say "database up"

# Inside the cluster the database is reached over the pod network of this one
# host, so it runs without TLS: the chart's TLS wants a server certificate for
# a cluster DNS name, which this estate's CA does not issue. An Agent on
# another host reaches it over TLS ("agents" below).
dsn="postgresql://artio-orchestra:$db_pass@artio-orchestra-postgres-rw.$ARTIO_ORCHESTRA_NS.svc:5432/artio-orchestra?sslmode=disable"
kc_secret artio-orchestra-master-postgres dsn "$dsn"
kc_secret artio-orchestra-bus-database dsn "$dsn"
unset db_pass dsn

step "master"
# A request on a mesh address is believed about who sends it only when no host
# on the mesh runs jobs for this Master.
trusted="\"$PRIVATE_CIDR\", "
[ -z "$ORCHESTRA_AGENTS" ] || trusted=""
values=/etc/xogta/artio-orchestra-master-values.yaml
cat >"$values" <<EOF
# Written by the estate installer. The control plane for this estate: one
# replica, its state and the Postgres bus in the database above, and header
# authentication because the only thing that reaches the API is the mesh.
transport: postgres
# The control plane only. The source hosts are this estate's workload, so the
# Master Airflow the chart installs by default would be a second scheduler with
# nothing to run, and more than a control-plane host should carry.
airflow:
  enabled: false
master:
  tenantId: ${ESTATE_NAME:-xogta}
  replicas: 1
  updateStrategy: Recreate
  image:
    repository: $image_repo
    tag: "$ARTIO_ORCHESTRA_VERSION"
    pullPolicy: IfNotPresent
  api:
    port: $ARTIO_ORCHESTRA_API_PORT
  # The API is reached through a NodePort from the mesh, which the chart's
  # pod-selector NetworkPolicy would refuse. The host firewall admits the mesh
  # and nothing else, and that is the boundary here.
  networkPolicy:
    ingressEnabled: false
  auth:
    mode: header
    adminRole: ${ARTIO_ORCHESTRA_ADMIN_ROLE:-artio-orchestra-admins}
    headerRolesTrusted: true
    # A NodePort request arrives from the mesh, or from the pod network's own
    # gateway once kube-proxy has rewritten it.
    trustedProxies: [$trusted"${ARTIO_ORCHESTRA_POD_CIDR:-10.42.0.0/16}", "127.0.0.1/32"]
EOF
if [ -n "$pull_secret" ]; then
	printf '  imagePullSecrets:\n    - name: %s\n' "$pull_secret" >>"$values"
fi
# The estate's workload identity issuer (artio-ingest ADR 0004): Orchestra's
# issuer signs each reveal run's identity token, and the vaults' reveal
# policies trust its public key. estate.sh issues the key pair and sends the
# signing key to this host alone; here it becomes a Secret in Orchestra's
# namespace, and "estate.sh reveal" has Orchestra's issuer
# (artio_orchestra_identity.oidc_issuer, in the master image) sign with it in
# a pod of its own. The chart's identityExchange is not switched on: it
# exists to exchange the token with a cloud and requires a cloud profile,
# and the vaults verify the token themselves.
if [ -s /etc/xogta/reveal/issuer.key ] && [ -n "${REVEAL_ISSUER:-}" ]; then
	kc create secret generic artio-orchestra-identity-issuer \
		--from-file=signing-key.pem=/etc/xogta/reveal/issuer.key \
		--from-file=public-keys.pem=/etc/xogta/reveal/public-keys.pem \
		--dry-run=client -o yaml | kc apply -f - >/dev/null
	say "workload identity issuer $REVEAL_ISSUER: signing key in secret artio-orchestra-identity-issuer"
fi
helm upgrade --install artio-orchestra-master "$CHARTS/master" \
	--namespace "$ARTIO_ORCHESTRA_NS" -f "$values" --wait --timeout 15m >/dev/null ||
	{ kc get pods; kc logs deploy/artio-orchestra-master-control -c notification-delivery --tail=3 || true; fail "the master chart did not become ready"; }
sh "$here/alerts.sh"
pods_ready artio-orchestra-master 600 || { kc get pods; fail "the master pods are not Ready"; }

step "api over https"
# One way in, on the mesh, over TLS. The chart's Service is ClusterIP and stays
# so (an earlier estate patched it to a plain-http NodePort, which this
# removes): stunnel on this host answers https on the mesh address with the
# host's estate certificate and forwards to the Service's cluster address,
# which only this host can reach. Clients verify against the estate CA.
if [ "$(kc get service artio-orchestra-master-api -o jsonpath='{.spec.type}')" != ClusterIP ]; then
	kc patch service artio-orchestra-master-api --type=json \
		-p '[{"op":"replace","path":"/spec/type","value":"ClusterIP"},{"op":"remove","path":"/spec/ports/0/nodePort"}]' >/dev/null
fi
api_ip=$(kc get service artio-orchestra-master-api -o jsonpath='{.spec.clusterIP}')
[ -n "$api_ip" ] || fail "the master API Service has no cluster address"
stunnel_bin=$(command -v stunnel4 || command -v stunnel || true)
[ -n "$stunnel_bin" ] || fail "stunnel is not installed"
install -d -m 0755 /etc/xogta/stunnel
# mesh_front <unit name> <description> <port> <cluster address:port> [<host> ...]:
# a TLS listener on the mesh address with this host's estate certificate, in
# front of one cluster Service. With hosts named, only a client that presents
# the estate certificate of one of them is let in. Settings of the Service's
# own come on stdin.
mesh_front() {
	mf_name=$1 mf_what=$2 mf_port=$3 mf_to=$4
	shift 4
	{
		printf '; Written by the estate installer: %s.\n' "$mf_what"
		printf 'foreground = yes\npid =\n[%s]\n' "$mf_name"
		printf 'accept = %s:%s\nconnect = %s\n' "$THIS_BIND_IP" "$mf_port" "$mf_to"
		printf 'cert = %s/host.crt\nkey = %s/host.key\nsslVersionMin = TLSv1.2\n' "$TLS" "$TLS"
		cat
		if [ $# -gt 0 ]; then
			printf 'CAfile = %s/ca.pem\nverifyChain = yes\n' "$TLS"
			for mf_host in "$@"; do printf 'checkHost = %s.%s\n' "$mf_host" "$ESTATE_NAME"; done
		fi
	} >"/etc/xogta/stunnel/$mf_name.conf"
	install_unit "xogta-${mf_name#artio-}-tls.service" <<EOF
[Unit]
Description=$mf_what (stunnel)
After=network-online.target k3s.service
Wants=network-online.target

[Service]
ExecStart=$stunnel_bin /etc/xogta/stunnel/$mf_name.conf
Restart=always
RestartSec=2
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
	systemctl restart "xogta-${mf_name#artio-}-tls.service"
}
# shellcheck disable=SC2086 # empty, or this host's name: no argument, or one
mesh_front artio-orchestra-api "Artio Orchestra Master API over https on the mesh" \
	"$ARTIO_ORCHESTRA_API_TLS_PORT" "$api_ip:$ARTIO_ORCHESTRA_API_PORT" ${ORCHESTRA_AGENTS:+"$THIS_NAME"} </dev/null

step "agents"
# Each Agent has a role of its own on the bus. agent-role.sql says what it may
# do; the password is on stdin, as everything else psql is given here.
bus_sql() { kc exec -i artio-orchestra-postgres-0 -- psql -q -v ON_ERROR_STOP=1 -U artio-orchestra -d artio-orchestra -f - >/dev/null; }
for agent in $ORCHESTRA_AGENTS; do
	pass=$(sed -n "s/^ORCHESTRA_AGENT_PASS_$(printf '%s' "$agent" | tr 'a-z-' 'A-Z_')=//p" /etc/xogta/secrets.env)
	[ -n "$pass" ] || fail "secrets.env has no password for the agent $agent (estate.sh init and push write it)"
	{
		printf '\\set agent %s\n\\set agent_role agent_%s\n\\set tenant %s\n\\set password %s\n' \
			"$agent" "$agent" "$(printf '%s' "$ESTATE_NAME" | tr 'A-Z' 'a-z')" "$pass"
		sed -e "/^\\\\ir /r $here/bus-agent-grants.sql" -e '/^\\ir /d' "$here/agent-role.sql"
	} | bus_sql || fail "could not give the agent $agent its role on the bus"
done
unset pass
# An Agent taken out of the inventory can no longer log in.
bus_sql <<EOF
SELECT format('ALTER ROLE %I NOLOGIN', rolname) FROM pg_roles
WHERE left(rolname, 6) = 'agent_' AND NOT substr(rolname, 7) = ANY (string_to_array('$ORCHESTRA_AGENTS', ' '))
\gexec
EOF
if [ -n "$ORCHESTRA_AGENTS" ]; then
	bus_ip=$(kc get service artio-orchestra-postgres-rw -o jsonpath='{.spec.clusterIP}')
	# shellcheck disable=SC2086 # host names, one argument each
	echo 'protocol = pgsql' | mesh_front artio-orchestra-bus "Artio Orchestra bus over TLS on the mesh, for the Agents" \
		"$ARTIO_ORCHESTRA_BUS_TLS_PORT" "$bus_ip:5432" $ORCHESTRA_AGENTS
	say "bus on $THIS_BIND_IP:$ARTIO_ORCHESTRA_BUS_TLS_PORT for: $ORCHESTRA_AGENTS"
else
	systemctl disable --now xogta-orchestra-bus-tls.service >/dev/null 2>&1 || true
	say "none in this estate"
fi

step "metrics"
metrics_node
metrics_server

step "firewall"
# k3s needs its own traffic on the mesh; fw_apply already trusts the mesh
# interface, and the cluster's pod network is internal to this host.
fw_apply "$TRANSPORT" "$PRIVATE_CIDR" "${SSH_PORT:-22}" "$MESH_PORT"

step "ready"
# Ready means every pod is Ready and stays so (no container restarting over
# a minute), and the API answers on the mesh over https, verified against the
# estate CA.
before=$(restarts artio-orchestra-master) || fail "the cluster does not say how often the master's containers restarted. Run this again"
sleep 60
if ! pods_ready artio-orchestra-master 120 || ! pods_ready artio-orchestra-postgres 120; then
	kc get pods
	fail "a control-plane pod is not Ready"
fi
after=$(restarts artio-orchestra-master) || fail "the cluster does not say how often the master's containers restarted. Run this again"
[ "$before" = "$after" ] ||
	{ kc get pods; fail "the master's containers restarted $((after - before)) time(s) in the last minute"; }
url=https://$THIS_BIND_IP:$ARTIO_ORCHESTRA_API_TLS_PORT
if wait_http "$url/health/ready" 120 "$TLS/ca.pem" "$TLS/host.crt" "$TLS/host.key"; then
	say "artio-orchestra master ready at $url (estate CA)"
else
	kc get pods
	fail "the master API did not answer /health/ready at $url"
fi
say "done: artio-orchestra. kubeconfig at /etc/rancher/k3s/k3s.yaml"
