#!/bin/sh
# Take away what may have been put into the object store while its ports were
# open. Run by the target role as root, with the store stopped, before S3
# answers again; once, and again whenever the store has been open since.
#
#   store-close.sh check   what is there besides the installer's, by name; the
#                          store is running, nothing is changed
#   store-close.sh close   set it aside, and give the store a new signing key
#
# Up to 1.0.0.103 any host of the estate, and up to this release any user of
# the target, could write into the store's own settings (/etc in its filer).
# An administrator made there outlives an upgrade, and so does a bucket policy
# that lets everybody in. The installer writes neither: its one identity is in
# conf/s3.json. So whatever is there goes aside, and somebody who meant it can
# put it back (docs/ESTATE.md, "The object store, and who reaches it").
#
# Names are printed and logged, never a key.
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is copied beside this script in the role archive
. "$here/lib.sh"
: "${DATA:=/srv/target}" "${MASTER_PORT:=9333}" "${VOLUME_PORT:=8080}" "${S3_PORT:=9000}" "${WEED:=/usr/local/bin/weed}" "${STORE_USER:=seaweed}"
LOG=${STORE_LOG:-/var/log/xogta/object-store.log}
ASIDE=/set-aside

shell() { printf '%s\n' "$1" | timeout 20 "$WEED" shell -master "127.0.0.1:$MASTER_PORT" 2>/dev/null; }
# files: every file under the filer's /etc, one path to a line. fs.meta.save
# knows them all; fs.tree prints a drawing.
files() {
	shell "fs.tree /etc" | python3 -c '
import re, sys
path = []
for line in sys.stdin:
    m = re.match(r"^((?:│   |    )*)(?:├──|└──)(.+)$", line.rstrip("\n"))
    if m:
        depth = len(m.group(1)) // 4
        path[depth:] = [m.group(2)]
        print("/etc/" + "/".join(path))' | awk '{ all[NR] = $0 } END { for (i = 1; i <= NR; i++) if (index(all[i + 1], all[i] "/") != 1) print all[i] }'
}
# The key that encrypts objects at rest, if the store was ever asked to: moving
# it would lose them. It gives nobody access.
# A folder with nothing in it, which the drawing does not tell from a file,
# is nobody's setting.
foreign() {
	files | { grep -v -e '^/etc/s3/sse_kek' -e '^/etc/iam/sts_signing_key$' || true; } | while IFS= read -r _f; do
		shell "fs.meta.cat $_f" </dev/null | grep -q '"isDirectory": *true' || printf '%s\n' "$_f"
	done
}
buckets() { shell "s3.bucket.list" | awk 'NF && $2 ~ /^size:/ { print $1 }'; }
# settings <bucket>: the names of what is set on it.
settings() {
	shell "fs.meta.cat /buckets/$1" | python3 -c '
import json, sys
t = sys.stdin.read()
print("\n".join(sorted(json.loads(t[t.index("{"):t.rindex("}") + 1]).get("extended") or {})))' 2>/dev/null
}
# A name is whatever somebody chose, so nothing in it reaches a terminal or the
# log but letters.
tell() {
	_t=$(printf '%s' "$1" | tr -cd '[:print:]')
	say "  $_t"; printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_t" >>"$LOG"
}

case ${1:-} in
check )
	found=$(foreign)
	for b in $(buckets); do found="$found
$(settings "$b" | sed "s|^|bucket $b: |")"; done
	found=$(printf '%s\n' "$found" | sed '/^bucket [^:]*: $/d; /^$/d')
	if [ -z "$found" ]; then say "the object store has only what the installer put there"; exit 0; fi
	say "in the object store, and not from the installer:"; printf '%s\n' "$found" | sed 's/^/  /'
	exit 3 ;;
close ) ;;
* ) sed -n '2,20p' "$0"; exit 2 ;;
esac

[ -z "$(ss -ltnH "sport = :$MASTER_PORT")" ] || fail "the object store is running; stop it first"
mkdir -p "$(dirname "$LOG")"
work=$(mktemp -d); chmod 0711 "$work"
pid=""
trap '[ -z "$pid" ] || kill "$pid" 2>/dev/null || true; rm -rf -- "$work"' EXIT
admin=$(rand_hex 10) secret=$(rand_hex 24)
(umask 077; printf '{"identities":[{"name":"installer","credentials":[{"accessKey":"%s","secretKey":"%s"}],"actions":["Admin"]}]}' "$admin" "$secret" >"$work/s3.json"
	printf 'user = "%s:%s"\naws-sigv4 = "aws:amz:us-east-1:s3"\nsilent\ninsecure\nmax-time = 20\n' "$admin" "$secret" >"$work/curl")
chown "$STORE_USER" "$work/s3.json"; install -d -o "$STORE_USER" -m 0700 "$work/log"
unset secret
# The store by itself: S3 too is on loopback, where store_fence lets only root
# and the store in.
runuser -u "$STORE_USER" -- "$WEED" -logdir="$work/log" server -dir="$DATA/data" -ip=127.0.0.1 -ip.bind=127.0.0.1 \
	-master.port="$MASTER_PORT" -master.telemetry=false -volume.max=0 -volume.port="$VOLUME_PORT" -s3 -s3.port="$S3_PORT" \
	-s3.port.iceberg=0 -s3.port.lance=0 -s3.iam=false -s3.config="$work/s3.json" \
	-s3.cert.file="$DATA/conf/tls.crt" -s3.key.file="$DATA/conf/tls.key" >"$work/out" 2>&1 &
pid=$!
until=$(($(date +%s) + 120)); until [ -n "$(buckets)" ]; do
	[ "$(date +%s)" -lt "$until" ] && kill -0 "$pid" 2>/dev/null || { tail -n 5 "$work/out" >&2; fail "the object store did not start by itself to be looked through; it stays stopped"; }
	sleep 1
done
s3() { curl -K "$work/curl" -X "$1" -o "$3" -w '%{http_code}' "https://127.0.0.1:$S3_PORT/$2"; }

stamp=$(date -u +%Y%m%dT%H%M%SZ)
found=no
foreign >"$work/foreign"
if [ -s "$work/foreign" ]; then
	found=yes
	while IFS= read -r f; do tell "set aside $f, as $ASIDE/$stamp${f#/etc}"; done <"$work/foreign"
	shell "fs.mkdir $ASIDE/$stamp" >/dev/null || true
	cut -d/ -f3 "$work/foreign" | sort -u >"$work/tops"
	while IFS= read -r d; do
		case $d in s3 ) # beside a key that has to stay
			shell "fs.mkdir $ASIDE/$stamp/s3" >/dev/null || true
			grep '^/etc/s3/' "$work/foreign" >"$work/s3-files"
			while IFS= read -r f; do shell "fs.mv $f $ASIDE/$stamp/s3/${f##*/}" >/dev/null || true; done <"$work/s3-files" ;;
		* ) shell "fs.mv /etc/$d $ASIDE/$stamp/$d" >/dev/null || true ;; esac
	done <"$work/tops"
fi
# Every session it signed ends with it, and the next start makes another.
shell "fs.rm /etc/iam/sts_signing_key" >/dev/null || true
shell "fs.rm $ASIDE/$stamp/iam/sts_signing_key" >/dev/null || true
keep=$DATA/conf/set-aside/$stamp
for b in $(buckets); do
	# What lets somebody in, and what empties a bucket. Without ownershipControls
	# the store pays no heed to ACLs, on the bucket or on an object.
	for what in policy ownershipControls cors lifecycle; do
		case $what in ownershipControls ) mark=ownership ;; * ) mark=$what ;; esac
		settings "$b" | grep -qi "$mark" || continue
		[ "$(s3 GET "$b?$what" "$work/got")" = 200 ] || : >"$work/got"
		[ "$(s3 DELETE "$b?$what" /dev/null)" = 204 ] || continue
		found=yes
		install -d -o root -g root -m 0700 "$DATA/conf/set-aside" "$keep"
		install -o root -g root -m 0600 "$work/got" "$keep/$b.$what"
		tell "set aside the $what of the bucket $b, as $keep/$b.$what"
	done
	left=$(settings "$b" | grep -i -e policy -e ownership -e cors -e lifecycle | paste -sd' ' - || true)
	[ -z "$left" ] || fail "the bucket $b still has $left; the store stays stopped"
	left=$(settings "$b" | paste -sd' ' -)
	[ -z "$left" ] || tell "left as it is, on the bucket $b: $left"
done
left=$(foreign)
[ -z "$left" ] || fail "still in the store's settings: $(printf '%s' "$left" | paste -sd' ' -); it stays stopped"
kill "$pid"; wait "$pid" 2>/dev/null || true; pid=""
if [ "$found" = no ]; then tell "nothing in the object store but the installer's own; new signing key"
else warn "the object store had settings the installer did not write (above, and in $LOG). If they are not yours, somebody else had access: docs/ESTATE.md, \"The object store, and who reaches it\""; fi
