#!/bin/sh
# Take away what may have been put into the object store while its ports were
# open. Run by the target role as root, with the store stopped, before S3
# answers again; once, and again whenever the store has been open since.
#
#   store-close.sh check   what is there besides the installer's, by name; the
#                          store is running, nothing is changed
#   store-close.sh close   set it aside, and give the store a new signing key
#
# Up to 1.0.0.103 any host of the estate, and any user of the target, could
# write into the store's own settings (/etc in its filer). An administrator made
# there outlives an upgrade, and so does a bucket policy that lets everybody
# in. The installer writes neither: its one identity is in conf/s3.json.
#
# So nothing is searched for: /etc goes aside whole, in one move that depends
# on no name in it, and only the key that encrypts objects at rest comes back.
# Then the filer has to answer, completely, that nothing else is there. If it
# does not answer, or not to the end, this fails and the store stays stopped.
# Somebody who meant a setting can put it back (docs/ESTATE.md, "The object
# store, and who reaches it").
#
# Names are printed and logged, never a key.
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is copied beside this script in the role archive
. "$here/lib.sh"
: "${DATA:=/srv/target}" "${MASTER_PORT:=9333}" "${VOLUME_PORT:=8080}" "${S3_PORT:=9000}" "${WEED:=/usr/local/bin/weed}" "${STORE_USER:=seaweed}"
LOG=${STORE_LOG:-/var/log/xogta/object-store.log}

case ${1:-} in
check | close ) ;;
* ) sed -n '2,24p' "$0"; exit 2 ;;
esac

work=$(mktemp -d); chmod 0711 "$work"
pid=""
trap '[ -z "$pid" ] || kill "$pid" 2>/dev/null || true; rm -rf -- "$work"' EXIT

cat >"$work/store.py" <<'PY'
import base64, http.client, json, os, re, subprocess, sys, time
from urllib.parse import quote, urlencode

DIR = 1 << 31                       # Go's os.ModeDir
KEK = "/etc/s3/sse_kek"
SIGNING = "/etc/iam/sts_signing_key"
SHOWN = 50
MOVING, SETTLED = "moving /etc of the store aside, as ", "moved /etc of the store aside"
# The exact names the store reads from a bucket (weed 4.57). Its marker
# Seaweed-X-Amz-Ownership-Deleted says that there is none, and stays.
SETTINGS = {
    "policy": {"s3-bucket-policy"},
    "ownershipControls": {"Seaweed-X-Amz-Ownership"},
    "lifecycle": {"s3-bucket-lifecycle-configuration-xml", "s3-bucket-lifecycle-transition-default-minimum-object-size"},
}
BLOCK = "Seaweed-X-Amz-Public-Access-Block"


class Unanswered(Exception):
    pass


def shown(name):
    """A name is whatever somebody chose: only plain letters of it reach a terminal or the log."""
    return "".join(c if " " <= c <= "~" and c != "\\" else c.encode("unicode_escape", "backslashreplace").decode() for c in name)


def ask(method, path, want, **query):
    url = quote(path) + ("?" + urlencode({k.replace("_", "."): v for k, v in query.items()}) if query else "")
    try:
        c = http.client.HTTPConnection("127.0.0.1", 8888, timeout=600)
        c.request(method, url, headers={"Accept": "application/json"})
        r = c.getresponse()
        body = r.read()
        c.close()
    except (OSError, http.client.HTTPException) as e:
        raise Unanswered(f"{method} {shown(path)}: {e}")
    if r.status not in want:
        raise Unanswered(f"{method} {shown(path)}: {r.status} {shown(body[:200].decode('utf-8', 'replace'))}")
    return r.status, body


def listing(path):
    """Every entry of a folder, page by page. An answer that is no whole listing is none."""
    last, out = "", []
    while True:
        _, body = ask("GET", path, {200}, limit=1000, lastFileName=last)
        try:
            page = json.loads(body)
            if (page["Path"] or "/") != path:
                raise ValueError("it is about " + shown(str(page["Path"])))
            entries, more = page["Entries"] or [], page["ShouldDisplayLoadMore"]
            for e in entries:
                e["name"] = e["FullPath"][len(path.rstrip("/")) + 1:]
                e["dir"] = bool(e["Mode"] & DIR)
            if more and (not entries or entries[-1]["name"] == last or "�" in entries[-1]["name"]):
                raise ValueError("it does not go on")
        except (ValueError, KeyError, TypeError) as e:
            raise Unanswered(f"the list of {shown(path)}: {e}")
        out += entries
        if not more:
            return out
        last = entries[-1]["name"]


def files(top):
    """Every path under a folder that is no folder."""
    todo = [top]
    while todo:
        here = todo.pop()
        for e in listing(here):
            if e["dir"]:
                todo.append(here + "/" + e["name"])
            else:
                yield here + "/" + e["name"]


def has(path):
    folder, name = path.rsplit("/", 1)
    return any(e["name"] == name for e in listing(folder or "/"))


def isfile(path):
    status, body = ask("GET", path, {200, 404}, metadata="true")
    if status == 404:
        return False
    try:
        return not json.loads(body)["Mode"] & DIR
    except (ValueError, KeyError, TypeError) as e:
        raise Unanswered(f"what {path} is: {e}")


def buckets():
    return [e for e in listing("/buckets") if e["dir"]] if has("/buckets") else []


def tell(line):
    print("  " + line, flush=True)
    with open(os.environ["LOG"], "a") as f:
        f.write(time.strftime("%Y-%m-%dT%H:%M:%SZ ", time.gmtime()) + line + "\n")
        f.flush()
        os.fsync(f.fileno())


def refuse(line):
    sys.exit(line + "; the object store stays stopped")


def check():
    found = [f for f in (files("/etc") if has("/etc") else []) if f not in (KEK, SIGNING)]
    for b in buckets():
        at = "bucket " + b["name"] + ": "
        ext = b["Extended"] or {}
        found += [at + k for k in sorted(ext) if not (k == BLOCK and ignores_acls(ext))]
        if b["Content"]:
            found.append(at + "CORS rules, tags or an encryption default")
    if not found:
        print("the object store has only what the installer put there")
        return 0
    print("in the object store, and not from the installer:")
    for f in found:
        print("  " + shown(f))
    return 3


def ignores_acls(ext):
    return b"<IgnorePublicAcls>true</IgnorePublicAcls>" in base64.b64decode(ext.get(BLOCK) or "")


def s3(method, bucket, what, out=os.devnull, body=None):
    cmd = ["curl", "-K", os.environ["CURL"], "-X", method, "-o", out, "-w", "%{http_code}",
           f"https://127.0.0.1:{os.environ['S3_PORT']}/{quote(bucket)}?{what}"]
    if body:
        cmd += ["--data-binary", body, "-H", "Content-Type: application/xml"]
    return subprocess.run(cmd, stdout=subprocess.PIPE, text=True).stdout


def cut_off():
    """The folders of runs that were cut off between moving /etc and putting the
    key back, by this script's own log. A folder of such a name in the store
    says nothing: anybody may have made it while the ports were open."""
    left = []
    if os.path.exists(os.environ["LOG"]):
        with open(os.environ["LOG"], errors="replace") as f:
            for line in f:
                said = line.rstrip("\n").partition(" ")[2]
                if re.fullmatch(re.escape(MOVING) + r"/set-aside-\d{8}T\d{6}Z", said):
                    left.append(said[len(MOVING):])
                elif said == SETTLED:
                    left = []
    return left


def settings_aside(folder, keep):
    """The /etc of the filer, whole. True if there was more in it than the installer's."""
    left = cut_off()
    if has("/etc"):
        tell(MOVING + folder)
        ask("POST", folder, {204}, mv_from="/etc")
        left.append(folder)
    for old in reversed(left):
        if isfile(old + "/s3/sse_kek"):
            ask("POST", KEK, {204}, mv_from=old + "/s3/sse_kek")
            tell(f"kept {KEK}, the key that encrypts objects at rest. Neither the installer nor the store makes one: "
                 "if nobody here put it there, somebody else knows what new objects are encrypted with")
            break
    else:
        for e in listing("/"):
            if e["dir"] and e["name"].startswith("set-aside-") and isfile(f"/{e['name']}/s3/sse_kek"):
                tell(f"not taken as the key for objects at rest: /{shown(e['name'])}/s3/sse_kek, which this did not put there")
    if left:
        tell(SETTLED)
    if not has(folder):
        return False
    # Every session it signed ends with it, and the next start makes another.
    ask("DELETE", folder + SIGNING[len("/etc"):], {204})
    try:
        names = [f[len(folder):] for f in files(folder)]
    except Unanswered as e:         # it is aside all the same
        tell(f"set aside /etc, as {folder}, which cannot be listed whole ({e})")
        return True
    if not names:
        ask("DELETE", folder, {204}, recursive="true")
        return False
    names.sort(key=lambda n: not n.startswith("/iam/"))     # who had access, first
    for n in names[:SHOWN]:
        tell(f"set aside /etc{shown(n)}, as {folder}{shown(n)}")
    if len(names) > SHOWN:
        os.makedirs(keep, 0o700, exist_ok=True)
        with open(keep + "/files", "w") as f:
            f.writelines(shown(n) + "\n" for n in names)
        tell(f"set aside {len(names) - SHOWN} more, as {folder}; all their names are in {keep}/files")
    return True


def bucket_settings(b, keep):
    """What lets somebody in, and what empties a bucket."""
    name, at, found = b["name"], shown(b["name"]), False
    ext = b["Extended"] or {}
    # An ACL lets anybody read, on a bucket whatever its ownership says, and on
    # an object where none is set. This has the store ignore them all.
    code = s3("PUT", name, "publicAccessBlock", body="<PublicAccessBlockConfiguration>" + "".join(
        f"<{k}>true</{k}>" for k in ("BlockPublicAcls", "IgnorePublicAcls", "BlockPublicPolicy", "RestrictPublicBuckets")) + "</PublicAccessBlockConfiguration>")
    if code in ("400", "404"):
        if name != ".system":        # its own, for its housekeeping
            tell(f"left as it is: /buckets/{at}, which S3 does not serve as a bucket ({code})")
        return False
    if code != "200":
        refuse(f"the bucket {at} took no public access block ({code})")
    for what in ("policy", "ownershipControls", "lifecycle", "cors"):
        if what in SETTINGS and not SETTINGS[what] & set(ext):
            continue
        got = os.environ["WORK"] + "/got"
        code = s3("GET", name, what, got)
        if what == "cors" and code == "404":
            continue
        gone = s3("DELETE", name, what)
        if code != "200" or gone != "204":
            # Something it cannot read back is still taken away, or this ends below.
            tell(f"the {what} of the bucket {at}: read {code}, removed {gone}")
            if what == "cors" and gone != "204":
                refuse(f"the CORS rules of the bucket {at} did not go")
        found = True
        if code == "200":
            os.makedirs(keep, 0o700, exist_ok=True)
            to = keep + "/" + quote(name, safe="") + "." + what
            with open(got, "rb") as f, open(to, "wb") as t:
                t.write(f.read())
            tell(f"set aside the {what} of the bucket {at}, as {to}")
    return found


def close():
    stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
    keep = f"{os.environ['DATA']}/conf/set-aside/{stamp}"
    found = settings_aside(f"/set-aside-{stamp}", keep)
    for b in buckets():
        found = bucket_settings(b, keep) or found
    # The proof: asked again, of everything, and answered to the end.
    for b in buckets():
        ext, at = b["Extended"] or {}, shown(b["name"])
        left = sorted(set(ext) & set().union(*SETTINGS.values()))
        if left:
            refuse(f"the bucket {at} still has {', '.join(left)}")
        if not ignores_acls(ext) and s3("GET", b["name"], "location") == "200":
            refuse(f"the bucket {at} has no public access block")
        others = [shown(k) for k in sorted(ext) if k != BLOCK]
        if others:
            tell(f"left as it is, on the bucket {at}: {' '.join(others)}")
    if has("/etc"):
        left = set(files("/etc"))
        if SIGNING in left:         # this start of the store made it
            ask("DELETE", SIGNING, {204})
            left = set(files("/etc"))
        if left - {KEK}:
            refuse("still in the store's settings: " + " ".join(shown(f) for f in sorted(left - {KEK})[:SHOWN]))
    if not found:
        tell("nothing in the object store but the installer's own; new signing key")
    return 3 if found else 0


os.umask(0o077)
try:
    sys.exit(check() if sys.argv[1] == "check" else close())
except Unanswered as e:
    sys.exit(f"the object store did not say what is in it ({e})" + ("" if sys.argv[1] == "check" else "; it stays stopped"))
PY
export DATA S3_PORT LOG WORK="$work" CURL="$work/curl"
if [ "$1" = check ]; then python3 -I "$work/store.py" check; exit $?; fi

for p in "$MASTER_PORT" "$VOLUME_PORT" "$S3_PORT" 8888; do
	[ -z "$(ss -ltnH "sport = :$p")" ] || fail "something listens on port $p: the object store is running; stop it first"
done
mkdir -p "$(dirname "$LOG")"
admin=$(rand_hex 10) secret=$(rand_hex 24)
(umask 077; printf '{"identities":[{"name":"installer","credentials":[{"accessKey":"%s","secretKey":"%s"}],"actions":["Admin"]}]}' "$admin" "$secret" >"$work/s3.json"
	printf 'user = "%s:%s"\naws-sigv4 = "aws:amz:us-east-1:s3"\nsilent\ninsecure\nmax-time = 60\n' "$admin" "$secret" >"$work/curl")
chown "$STORE_USER" "$work/s3.json"; install -d -o "$STORE_USER" -m 0700 "$work/log"
unset secret
# The store by itself: S3 too is on loopback, where store_fence lets only root
# and the store in.
(umask 077; exec runuser -u "$STORE_USER" -- "$WEED" -logdir="$work/log" server -dir="$DATA/data" -ip=127.0.0.1 -ip.bind=127.0.0.1 \
	-master.port="$MASTER_PORT" -master.telemetry=false -volume.max=0 -volume.port="$VOLUME_PORT" -s3 -s3.port="$S3_PORT" \
	-s3.port.iceberg=0 -s3.port.lance=0 -s3.iam=false -s3.config="$work/s3.json" \
	-s3.cert.file="$DATA/conf/tls.crt" -s3.key.file="$DATA/conf/tls.key") >"$work/out" 2>&1 &
pid=$!
until=$(($(date +%s) + 120))
until [ "$(curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1:8888/)" = 200 ] &&
	[ "$(curl -K "$work/curl" -o /dev/null -w '%{http_code}' "https://127.0.0.1:$S3_PORT/")" = 200 ]; do
	[ "$(date +%s)" -lt "$until" ] && kill -0 "$pid" 2>/dev/null || { tail -n 5 "$work/out" >&2; fail "the object store did not start by itself to be looked through; it stays stopped"; }
	sleep 1
done
rc=0; python3 -I "$work/store.py" close || rc=$?
kill -0 "$pid" 2>/dev/null || fail "the object store ended while it was looked through; it stays stopped"
kill "$pid"; wait "$pid" 2>/dev/null || true; pid=""
case $rc in
0 ) ;;
3 ) warn "the object store had settings the installer did not write (above, and in $LOG). If they are not yours, somebody else had access: docs/ESTATE.md, \"The object store, and who reaches it\"" ;;
* ) exit 1 ;;
esac
