#!/bin/sh
# Secrets the estate gives kubectl never appear on a command line, and the
# reveal's clear output is the owner's alone.
#
#   release/estate/test/secrets-off-argv-test.sh
#
# A process's argument list is readable by every user on the host (ps,
# /proc/<pid>/cmdline). kube_secret (lib.sh) is run against a stub k3s that
# records every argument it is given and what the --from-file files hold:
# no secret value may be among the arguments, each value must arrive whole in
# a 0600 file, and the files must be gone afterwards. The orchestra role must
# create its Secrets only through it, and no script in the repository may use
# --from-literal or --docker-password for a Secret. reveal.sh --pipeline-only must leave its
# output directory 0700 and its files 0600 under a permissive umask.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ESTATE=$HERE/..
# shellcheck disable=SC1091 # lib.sh is found at run time from this script's directory ($ESTATE); CI lints without -x
. "$ESTATE/lib.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
# k3s kubectl: each call's arguments go to $LOG/argv, one per line; for a
# create, each --from-file=<key>=<path> is checked (mode 0600, directory 0700)
# and copied to $LOG/files/<key>, and a manifest naming the files is printed;
# apply reads its manifest from stdin.
cat >"$tmp/bin/k3s" <<'STUB'
#!/bin/sh
[ "$1" = kubectl ] || { echo "stub k3s: $*" >&2; exit 2; }
shift
for a in "$@"; do printf '%s\n' "$a" >>"$LOG/argv"; done
case " $* " in
	*" create secret "* )
		for a in "$@"; do
			case $a in
				--from-file=* )
					kv=${a#--from-file=}; key=${kv%%=*}; path=${kv#*=}
					mode=$(stat -c %a "$path" 2>/dev/null || stat -f %Lp "$path")
					dmode=$(stat -c %a "${path%/*}" 2>/dev/null || stat -f %Lp "${path%/*}")
					[ "$mode" = 600 ] || { echo "stub k3s: $path is $mode, not 600" >&2; exit 3; }
					[ "$dmode" = 700 ] || { echo "stub k3s: ${path%/*} is $dmode, not 700" >&2; exit 3; }
					mkdir -p "$LOG/files"; cp "$path" "$LOG/files/$key"
					printf '%s\n' "${path%/*}" >>"$LOG/dirs" ;;
			esac
		done
		echo "kind: Secret" ;;
	*" apply -f - "* ) cat >>"$LOG/applied" ;;
	* ) echo "stub k3s: kubectl $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$tmp/bin/k3s"
PATH=$tmp/bin:$PATH
LOG=$tmp/log
export PATH LOG

fails=0
ok() { printf 'ok   %s\n' "$*"; }
no() { printf 'FAIL %s\n' "$*"; fails=$((fails + 1)); }

# Values shaped like the role's: a password, a DSN carrying it, and a registry
# token, each with characters a shell or kubectl could mangle.
# shellcheck disable=SC2016 # a literal password with shell metacharacters, unexpanded on purpose
pass='pw-3f9a c$x*`q'"'"'z'
dsn="postgresql://artio-orchestra:$pass@db.ns.svc:5432/artio-orchestra?sslmode=disable"
user=estate-bot
token='ghp_TOKENVALUE0123456789abcdefABCDEF'

run() { rm -rf "$LOG"; mkdir -p "$LOG"; umask 022; "$@"; }

run kube_secret artio-orchestra pg-auth password "$pass"
if grep -F -e "$pass" "$LOG/argv" >/dev/null; then no "the password is on kubectl's command line"; else ok "the password is not on kubectl's command line"; fi
if [ "$(cat "$LOG/files/password")" = "$pass" ]; then ok "the password reaches kubectl whole, from a 0600 file"; else no "the password kubectl read is not the value given"; fi
if [ -e "$(sed -n 1p "$LOG/dirs")" ]; then no "the secret files are left behind"; else ok "the secret files are removed after"; fi
if grep -Fx 'kind: Secret' "$LOG/applied" >/dev/null; then ok "the manifest goes to kubectl apply on stdin"; else no "nothing was applied"; fi

run kube_secret artio-orchestra master-postgres dsn "$dsn"
if grep -F -e "$pass" "$LOG/argv" >/dev/null; then no "the DSN's password is on kubectl's command line"; else ok "the DSN is not on kubectl's command line"; fi
if [ "$(cat "$LOG/files/dsn")" = "$dsn" ]; then ok "the DSN reaches kubectl whole"; else no "the DSN kubectl read is not the value given"; fi

run kube_secret artio-orchestra ghcr --type=kubernetes.io/dockerconfigjson \
	.dockerconfigjson "$(dockerconfigjson ghcr.io "$user" "$token")"
if grep -F -e "$token" "$LOG/argv" >/dev/null; then no "the registry token is on kubectl's command line"; else ok "the registry token is not on kubectl's command line"; fi
if grep -Fx -e '--type=kubernetes.io/dockerconfigjson' "$LOG/argv" >/dev/null; then ok "the pull secret is a dockerconfigjson Secret"; else no "the pull secret's type is not dockerconfigjson"; fi
if python3 -I - "$LOG/files/.dockerconfigjson" "$user" "$token" <<'PY'
import base64, json, sys
a = json.load(open(sys.argv[1]))["auths"]["ghcr.io"]
u, t = sys.argv[2], sys.argv[3]
assert a["username"] == u and a["password"] == t, "username/password"
assert base64.b64decode(a["auth"]).decode() == f"{u}:{t}", "auth"
PY
then ok "the dockerconfigjson carries the registry credential"; else no "the dockerconfigjson is not the registry credential"; fi

if (run kube_secret artio-orchestra bad 'a key' v) >/dev/null 2>&1; then no "a key with a space was accepted"; else ok "a key outside [A-Za-z0-9._-] is refused"; fi
if (run kube_secret artio-orchestra bad password) >/dev/null 2>&1; then no "a key without a value was accepted"; else ok "a key without a value is refused"; fi

# The orchestra role creates its Secrets only through kube_secret.
setup=$ESTATE/roles/orchestra/setup.sh
if grep -n -e '--from-literal' -e '--docker-password' -e 'create secret docker-registry' "$setup"; then
	no "roles/orchestra/setup.sh passes a secret on kubectl's command line (above)"
else
	ok "roles/orchestra/setup.sh passes no secret on kubectl's command line"
fi

# No shell script in the repository creates a Secret with a value on kubectl's
# command line: a logical line (continuations joined) naming "create secret"
# with --from-literal or --docker-password. The demo's cloud scripts write the
# manifest to kubectl on stdin (put_secret, cloud/artio/daemon.sh's secret).
repo=$(CDPATH='' cd -- "$ESTATE/../.." && pwd)
found=$(find "$repo" -name '*.sh' -not -path '*/vendor/*' -not -path '*/node_modules/*' -not -path '*/.git/*' -not -name "${0##*/}" \
	-exec awk '
		/\\$/ { line = line substr($0, 1, length($0) - 1); next }
		{ line = line $0
		  if (line !~ /^[ \t]*#/ && line ~ /create secret/ && line ~ /--from-literal|--docker-password/) print FILENAME ": " line
		  line = "" }' {} +)
if [ -n "$found" ]; then
	no "a script puts a secret value on kubectl's command line:"
	printf '%s\n' "$found"
else
	ok "no script in the repository creates a Secret with --from-literal or --docker-password"
fi

# The demo's put_secret, in each script that carries it, against a stub
# kubectl: the value is not among kubectl's arguments and arrives whole in the
# manifest on stdin.
cat >"$tmp/bin/kubectl" <<'STUB'
#!/bin/sh
for a in "$@"; do printf '%s\n' "$a" >>"$LOG/argv"; done
cat >"$LOG/manifest"
STUB
chmod +x "$tmp/bin/kubectl"
for f in deploy/platform-demo/cloud/azure/deploy.sh deploy/platform-demo/cloud/aws/deploy.sh \
	deploy/platform-demo/cloud/aws/bus-agent-secrets.sh deploy/platform-demo/scale-gcp/gke/up.sh; do
	rm -rf "$LOG"; mkdir -p "$LOG"
	sed -n '/^put_secret() {$/,/^}$/p' "$repo/$f" >"$tmp/put_secret.sh"
	[ -s "$tmp/put_secret.sh" ] || { no "$f has no put_secret"; continue; }
	# shellcheck disable=SC1091 # extracted above
	(. "$tmp/put_secret.sh"; put_secret demo dsn="$dsn" ca.crt="line one
line two")
	if grep -F -e "$pass" "$LOG/argv" >/dev/null; then
		no "$f: put_secret puts the value on kubectl's command line"
	elif python3 -I - "$LOG/manifest" "$dsn" <<'PY'
import base64, sys
lines = open(sys.argv[1]).read().splitlines()
assert "kind: Secret" in lines and "  name: demo" in lines
d = dict(l.strip().split(": ", 1) for l in lines[lines.index("data:") + 1:])
assert base64.b64decode(d["dsn"]).decode() == sys.argv[2]
assert base64.b64decode(d["ca.crt"]).decode() == "line one\nline two"
PY
	then ok "$f: put_secret sends the values on stdin, whole"
	else no "$f: put_secret's manifest does not carry the values"
	fi
done

# reveal.sh: the clear output directory 0700, its files 0600, under umask 022.
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
dir=$tmp/reveal
mkdir -p "$dir/out"
chmod 0755 "$dir/out"
(umask 022; sh "$ESTATE/roles/target/reveal.sh" --pipeline-only "$dir" bench.wide ci both)
if [ "$(mode_of "$dir/out")" = 700 ]; then ok "reveal's clear output directory is 0700"; else no "reveal's clear output directory is $(mode_of "$dir/out"), not 700"; fi
for f in connections.json catalogs.json reveal.pipeline.json; do
	if [ "$(mode_of "$dir/$f")" = 600 ]; then ok "reveal's $f is 0600"; else no "reveal's $f is $(mode_of "$dir/$f"), not 600"; fi
done
# The engine's output inherits reveal.sh's umask.
if grep -Fx 'umask 077' "$ESTATE/roles/target/reveal.sh" >/dev/null; then ok "reveal.sh runs under umask 077"; else no "reveal.sh does not set umask 077"; fi

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo "secrets stay off command lines; the reveal's output is the owner's alone"
