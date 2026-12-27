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
# The token that generate-root gives back is decoded from stdin, and so is the unseal key.
c=$(sed 's/^[[:space:]]*#.*//' "$ESTATE/roles/custody/setup.sh")
if printf '%s\n' "$c" | grep -E 'generate-root .*-decode=("|\$|[^-])|operator unseal .*\$' ; then echo "FAIL a root token or the unseal key is an argument"; exit 1; fi
printf '%s\n' "$c" | grep -q 'generate-root -decode=- ' || { echo "FAIL generate-root is not decoded from stdin"; exit 1; }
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

# A TMPDIR with spaces in it (iteration 17): each --from-file path is one
# argument, and the values still arrive whole.
spaced="$tmp/tmp dir with spaces"
mkdir -p "$spaced"
if (TMPDIR=$spaced; export TMPDIR; run kube_secret artio-orchestra spaced password "$pass" dsn "$dsn") &&
	[ "$(cat "$LOG/files/password")" = "$pass" ] && [ "$(cat "$LOG/files/dsn")" = "$dsn" ]; then
	ok "kube_secret works with a TMPDIR containing spaces"
else
	no "kube_secret fails with a TMPDIR containing spaces"
fi
case $(sed -n 1p "$LOG/dirs") in
	"$spaced"/*) ok "the secret directory is made in TMPDIR" ;;
	*) no "the secret directory is not in TMPDIR: $(sed -n 1p "$LOG/dirs")" ;;
esac
if grep -Fx -e "--from-file=password=$(sed -n 1p "$LOG/dirs")/1" "$LOG/argv" >/dev/null; then
	ok "each --from-file path reaches kubectl as one argument"
else
	no "a --from-file path was split"
fi
# left_in <dir>: what is left in dir, after giving a dying process up to 5 s.
left_in() {
	_li=0
	while [ "$_li" -lt 50 ] && [ -n "$(ls -A "$1")" ]; do sleep 0.1; _li=$((_li + 1)); done
	ls -A "$1"
}
if [ -z "$(left_in "$spaced")" ]; then ok "the secret directory is removed after a run"; else no "a run left $(ls -A "$spaced") in TMPDIR"; fi

# The secret directory goes on every way out (iteration 17): a refused key part
# way through the pairs, kubectl failing, and a TERM part way through the loop.
if (TMPDIR=$spaced; export TMPDIR; run kube_secret artio-orchestra bad k1 v1 k2 v2 'bad key' v3 k4 v4) >/dev/null 2>&1; then
	no "a bad key part way through was accepted"
elif [ -z "$(left_in "$spaced")" ]; then
	ok "a key refused part way through leaves no secret directory"
else
	no "a key refused part way through left $(ls -A "$spaced") in TMPDIR"
fi
cat >"$tmp/bin/k3s-fails" <<'STUB'
#!/bin/sh
exit 1
STUB
chmod +x "$tmp/bin/k3s-fails"
if (TMPDIR=$spaced; export TMPDIR; k3s() { "$tmp/bin/k3s-fails" "$@"; }; run kube_secret artio-orchestra x password "$pass") >/dev/null 2>&1; then
	no "kube_secret succeeded although kubectl failed"
elif [ -z "$(left_in "$spaced")" ]; then
	ok "kubectl failing leaves no secret directory"
else
	no "kubectl failing left $(ls -A "$spaced") in TMPDIR"
fi
# Killed mid-loop: ten pairs, with the loop held at the sixth (umask, which
# the loop calls before each write, is a function here that waits there), run
# in a session of their own so that the TERM reaches every process of it, sent
# once the fifth value is written.
rm -rf "$LOG"; mkdir -p "$LOG"
TMPDIR=$spaced python3 -I -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' \
	sh -c '. "$1/lib.sh"
		umask() { [ "$_ks_i" != 6 ] || sleep 60; command umask "$@"; }
		kube_secret artio-orchestra big k1 v1 k2 v2 k3 v3 k4 v4 k5 v5 k6 v6 k7 v7 k8 v8 k9 v9 k10 v10' sh "$ESTATE" &
victim=$!
seen="" waited=0
while [ -z "$seen" ] && [ "$waited" -lt 3000 ]; do
	for d in "$spaced"/*/; do
		[ -e "${d}5" ] && seen=$d
	done
	[ -n "$seen" ] || { sleep 0.01; waited=$((waited + 1)); }
done
# The session's process group (its id is the leader's pid): dash's kill does
# not take a negative pid after --, so Python sends it.
python3 -I -c 'import os, signal, sys; os.killpg(int(sys.argv[1]), signal.SIGTERM)' "$victim"
wait "$victim" || true
if [ -z "$seen" ]; then
	no "the killed run never wrote its fifth value; the test proves nothing"
elif [ -e "$LOG/argv" ]; then
	no "the run reached kubectl before it was killed; the test proves nothing"
elif [ -z "$(left_in "$spaced")" ]; then
	ok "a kube_secret killed with TERM mid-loop removes its secret directory"
else
	no "a kube_secret killed with TERM mid-loop left $(ls -A "$spaced") in TMPDIR"
fi

# dockerconfigjson refuses a control character in the registry, username or
# password, naming which and never printing the value (iteration 17).
esc=$(printf '\033') tab=$(printf '\t') del=$(printf '\177') nl='
'
for c in "$nl" "$tab" "$esc" "$del"; do
	for which in registry username password; do
		r=ghcr.io u=$user p=$token
		case $which in
			registry ) r="ghcr.io${c}evil" ;;
			username ) u="estate${c}bot" ;;
			password ) p="${token}${c}x" ;;
		esac
		if err=$( (dockerconfigjson "$r" "$u" "$p" >/dev/null) 2>&1); then
			no "dockerconfigjson accepted a control character ($(printf '%s' "$c" | od -An -c | tr -d ' ')) in the $which"
		elif case $err in *"the $which contains a control character"*) false ;; *) true ;; esac; then
			no "dockerconfigjson's refusal does not name the $which: $err"
		elif printf '%s' "$err" | grep -F -e "$token" -e evil -e estate >/dev/null; then
			no "dockerconfigjson's refusal echoes the value"
		else
			ok "dockerconfigjson refuses a control character in the $which ($(printf '%s' "$c" | od -An -c | tr -d ' ')), naming it, value not shown"
		fi
	done
done

# No program gets a password as an argument, to put it into a file or to log in with it.
argv=$(for f in "$ESTATE"/lib.sh "$ESTATE"/estate.sh "$ESTATE"/install.sh "$ESTATE"/roles/*/*.sh; do
	# lk_pass is the name of a file.
	sed -e 's/^[[:space:]]*#.*//' -e 's/\$lk_pass//g' "$f" | grep -nE '(^|[^[:alnum:]_/.-])(sed|awk|grep|tr|cut|perl|python3|openssl|env|psql|curl|jq)[[:space:]][^|)]*\$\{?([a-z_]*(pass|passwd|password|token|dsn|pw)|[A-Z0-9_]*(PASS|PASSWORD|TOKEN|DSN|SECRET))([^A-Za-z0-9_]|$)' | sed "s#^#${f#"$ESTATE"/}:#"
done)
if [ -z "$argv" ]; then ok "no program is given a password or a DSN as an argument"; else no "a password or a DSN is an argument: $argv"; fi
# And as it runs: the file of a service gets its new password.
mkdir -p "$tmp/spy"; for p in sed awk grep perl cat stat; do printf '#!/bin/sh\necho "%s $*" >>"%s/spied"\nexec %s "$@"\n' "$p" "$tmp" "$(command -v $p)" >"$tmp/spy/$p"; done; chmod +x "$tmp"/spy/*
echo 'postgres://tok_app:old@localhost:5432/tokenization?sslmode=verify-full&x=a@b' >"$tmp/a-dsn"
(PATH=$tmp/spy:$PATH; put_file() { cat >"$1.new"; }; local_db() { :; }; export PASS_IS_NEW=yes; pg_password_new 5432 tok_app "$pass" "$tmp/a-dsn") >/dev/null 2>&1
if [ "$(cat "$tmp/a-dsn.new")" = "postgres://tok_app:$pass@localhost:5432/tokenization?sslmode=verify-full&sslrootcert=/etc/xogta/tls/ca.pem" ] && [ -s "$tmp/spied" ] && ! grep -qF -e "$pass" "$tmp/spied"; then ok "a service's DSN gets its new password, and no program sees it"
else no "a new password in a DSN: $(cat "$tmp/spied")"; fi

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
