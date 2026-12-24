#!/bin/sh
# Give the Master's delivery worker the alert channels it has now, and the CA
# their receivers' certificates chain to.
#
# The worker reads its channels once, when it starts, so a changed file has to
# restart it: the channels' digest is in the pod template, as the Agents' keys
# are (agent-keys.sh), and the same file restarts nothing. The image trusts the
# public CAs and the chart has no value for another, so ALERT_CA_FILE is
# mounted beside them, in a directory of OpenSSL's own kind (SSL_CERT_DIR, a
# certificate per file, named by its subject's hash). Only this worker gets it.
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is copied beside this script in the role archive (package-estate.sh), so it is not at this path in the repo
. "$here/lib.sh"
A=/etc/xogta/alerts
ns=${ARTIO_ORCHESTRA_NS:-artio-orchestra}
kc() { k3s kubectl -n "$ns" "$@"; }
dep=artio-orchestra-master-control

digest=$(cat "$A/channels.json" "$A/ca.pem" 2>/dev/null | sha256sum | cut -d' ' -f1)
if [ -s "$A/ca.pem" ]; then
	d=$(mktemp -d); trap 'rm -rf -- "$d"' EXIT
	mkdir "$d/ca"
	awk -v d="$d" '/-----BEGIN CERTIFICATE-----/ { n++; on = 1 } on { print >(d "/" n ".pem") } /-----END CERTIFICATE-----/ { on = 0 }' "$A/ca.pem"
	for f in "$d"/*.pem; do
		h=$(openssl x509 -in "$f" -noout -subject_hash) || fail "ALERT_CA_FILE holds something that is not a certificate"
		i=0; while [ -e "$d/ca/$h.$i" ]; do i=$((i + 1)); done
		mv "$f" "$d/ca/$h.$i"
	done
	kc create configmap artio-orchestra-alert-ca --from-file="$d/ca" --dry-run=client -o yaml | kc apply -f - >/dev/null
	env='{"name":"SSL_CERT_DIR","value":"/var/run/artio-orchestra/alert-ca"}'
	mount='{"name":"alert-ca","mountPath":"/var/run/artio-orchestra/alert-ca","readOnly":true}'
	volume='{"name":"alert-ca","configMap":{"name":"artio-orchestra-alert-ca"}}'
else
	env='{"name":"SSL_CERT_DIR","$patch":"delete"}'
	mount='{"mountPath":"/var/run/artio-orchestra/alert-ca","$patch":"delete"}'
	volume='{"name":"alert-ca","$patch":"delete"}'
fi
kc patch deployment "$dep" --type=strategic --patch-file /dev/stdin >/dev/null <<PATCH
{"spec":{"template":{"metadata":{"annotations":{"xogta.com/alerts":"$digest"}},
 "spec":{"containers":[{"name":"notification-delivery","env":[$env],"volumeMounts":[$mount]}],"volumes":[$volume]}}}}
PATCH
kc rollout status deployment "$dep" --timeout=300s >/dev/null || {
	kc logs "deploy/$dep" -c notification-delivery --tail=3 || true
	fail "the Master did not start with these alert channels"
}
[ -s "$A/ca.pem" ] || kc delete configmap artio-orchestra-alert-ca --ignore-not-found >/dev/null
if [ -s "$A/channels.json" ]; then say "alerts: the channels of ALERT_CHANNELS_FILE"; else say "alerts: no channel configured; they stay in Orchestra"; fi
