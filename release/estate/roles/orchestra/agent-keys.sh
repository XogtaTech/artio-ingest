#!/bin/sh
# Have the Master verify each Agent's evidence with that Agent's own key.
#
# estate.sh puts the public keys in /etc/xogta/agent-keys, one <agent>.pem for
# each, collected from the hosts that made them, and runs this. The Master's
# outcome consumer takes the keys as files and a map that names them
# (ARTIO_ORCHESTRA_GOVERNANCE_VERIFICATION_KEYS), which its chart has no value
# for, so its Deployment is patched; a later "helm upgrade" keeps the patch,
# because these are fields the chart does not write. The keys' digest is in the
# pod template, so a changed key restarts the consumer and an unchanged one
# does not.
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is copied beside this script in the role archive (package-estate.sh), so it is not at this path in the repo
. "$here/lib.sh"
K=/etc/xogta/agent-keys
ns=${ARTIO_ORCHESTRA_NS:-artio-orchestra}
kc() { k3s kubectl -n "$ns" "$@"; }

map=""
for f in "$K"/*.pem; do
	openssl pkey -pubin -in "$f" -noout || fail "$f is not a public key"
	agent=$(basename "$f" .pem)
	map="$map${map:+,}\"$agent\":\"/var/run/artio-orchestra/agent-keys/$agent.pem\""
done
kc create configmap artio-orchestra-agent-keys --from-file="$K" --dry-run=client -o yaml | kc apply -f - >/dev/null
digest=$(cat "$K"/*.pem | sha256sum | cut -d' ' -f1)
kc patch deployment artio-orchestra-master-outcome-consumer --type=strategic --patch-file /dev/stdin >/dev/null <<PATCH
spec:
  template:
    metadata:
      annotations:
        xogta.com/agent-keys: "$digest"
    spec:
      containers:
        - name: outcome-consumer
          env:
            - name: ARTIO_ORCHESTRA_GOVERNANCE_VERIFICATION_KEYS
              value: '{$map}'
          volumeMounts:
            - name: agent-keys
              mountPath: /var/run/artio-orchestra/agent-keys
              readOnly: true
      volumes:
        - name: agent-keys
          configMap:
            name: artio-orchestra-agent-keys
PATCH
kc rollout status deployment artio-orchestra-master-outcome-consumer --timeout=300s >/dev/null ||
	{ kc get pods; fail "the outcome consumer did not start with the Agents' keys"; }
say "the Master verifies evidence from: $(cd "$K" && ls | sed 's/\.pem$//' | paste -sd' ' -)"
