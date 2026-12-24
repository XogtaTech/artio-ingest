#!/bin/sh
# Alert channels, and pausing, with no host: which ALERT_CHANNELS_FILE is
# taken, where it goes, what "verify" says of the channels jobs name, and that
# pause and resume turn off and on exactly the jobs that were on. ssh is
# stubbed: the script for the orchestra host runs here, against a Master of
# the test's own.
#
#   release/estate/test/alerts-test.sh
#
# Needs sh, openssl and python3.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d); MASTER=""
trap '[ -z "$MASTER" ] || { kill "$MASTER"; wait "$MASTER" || true; } 2>/dev/null; rm -rf "$T"' EXIT
cd "$T"
estate() { sh "$HERE/../estate.sh" "$@"; }
inventory() { # inventory [<setting> ...]
	{
		printf 'ESTATE_NAME=lab\nVERSION=1.0.0\nTRANSPORT=vlan\n'
		[ $# = 0 ] || printf '%s\n' "$@"
		cat <<'INV'
HOSTS="
src1  source,agent  203.0.113.13  10.0.0.13
src2  source,agent  203.0.113.14  10.0.0.14
or    orchestra     203.0.113.15  127.0.0.1
"
INV
	} >estate.inventory
}
PYTHON=$(command -v python3)   # before a stub has its name
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }

# ------------------------------------------------------------------ the file
inventory ALERT_CHANNELS_FILE=channels.json
channels() { printf '%s' "$1" >channels.json; chmod "${2:-600}" channels.json; }
refused() { # refused <what> <words of the reason>
	if estate init >out 2>&1; then echo "FAIL $1: accepted"; fails=$((fails + 1)); else check "$1" "$(grep -c "$2" out)" 1; fi
	check "  and the address is not shown" "$(grep -c hidden-path out || true)" 0
}
channels '{"ops":"http://a.example/hidden-path"}'; refused "a channel over plain http is refused" "channel ops: url must be https://"
channels '{"ops":"https://127.0.0.1:9/hidden-path"}'; refused "so is one on the loopback, a placeholder" "channel ops: url names no other machine"
channels '{"ops":"https://u:hidden-path@a.example/"}'; refused "and a password in the address" "must not carry a user or a password"
channels '{"ops":{"type":"pagerduty","url":"https://a.example/hidden-path"}}'; refused "and a type without its key" "pagerduty needs routing_key"
channels '{"ops":{"type":"slack","url":"https://a.example/hidden-path","chanel":"x"}}'; refused "and a key misspelt" "slack takes no chanel"
channels '{"ops":"https://a.example/hidden-path","ops":"https://b.example/"}'; refused "and a channel given twice" "ops is there twice"
channels '{}'; refused "and none at all" "must be an object of channels"
channels '{"ops":"https://a.example/hidden-path"}' 644; refused "and a file others can read" "chmod 600"
channels '{"ops":"https://a.example/hidden-path"}'
printf 'x\n' >ca.pem; inventory ALERT_CHANNELS_FILE=channels.json ALERT_CA_FILE=ca.pem; refused "and a CA that is not one" "is not a certificate"
inventory ALERT_CA_FILE=ca.pem; refused "and a CA with no channels" "without ALERT_CHANNELS_FILE"
inventory ALERT_CHANNELS_FILE=channels.json
estate init >out 2>&1 || { cat out; exit 1; }
check "a good one is taken" "$(grep -c error: out || true)" 0
check "its address is in no host's configuration" "$(grep -rl hidden-path estate-state || true)" ""

# ------------------------------------------------------------------ the push
mkdir -p bin dist/1.0.0
touch dist/install.sh dist/1.0.0/SHA256SUMS
for r in source agent orchestra; do touch "dist/1.0.0/xogta-$r-1.0.0-linux-amd64.tar.gz"; done
cat >bin/ssh <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$LOG"
case $* in *channels.json.new\ */etc* ) ;; *channels.json.new* ) cat >"$LOG.channels" ;; *"python3 -"* )
	shift 2; case $1 in root@*) shift ;; esac
	sh -c "$*" ;; esac
STUB
printf '#!/bin/sh\necho "scp $*" >>"$LOG"\n' >bin/scp
printf '#!/bin/sh\nexit 0\n' >bin/ssh-keyscan
chmod +x bin/*; PATH=$T/bin:$PATH LOG=$T/log ESTATE_DIST=$T/dist HOME=$T; export PATH LOG ESTATE_DIST HOME
estate push >out 2>&1 || { cat out; exit 1; }
check "the channels go to the orchestra host, on stdin" "$(cat log.channels)" '{"ops":"https://a.example/hidden-path"}'
check "to it alone" "$(grep 'alerts' log | grep -vc 'root@203.0.113.15 ' || true)" 0
check "and are on no command line" "$(grep -c hidden-path log || true)" 0
inventory; : >log; estate push >out 2>&1
check "no longer named, they are taken away" "$(grep -c 'root@203.0.113.15 rm -rf /etc/xogta/alerts' log)" 1

# ---------------------------------------------------- a Master, and its jobs
estate init >out 2>&1; mkdir etc
cp estate-state/ca.pem estate-state/or/host.crt estate-state/or/host.key etc/
cat >master.py <<'PY'
import json, re, ssl, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

def job(name, on=True, channels=()):
    return {"job_id": name, "enabled": on, "version": 3, "name": name, "timeout_seconds": 60,
            "recovery_policy": {"restart": True, "escalation_channels": list(channels)}}
jobs = {"src1": {"a": job("a"), "off": job("off", on=False)}, "src2": {"b": job("b")}}
schedules, conflict = {"src1": [], "src2": []}, []

class Master(BaseHTTPRequestHandler):
    def answer(self, code, body):
        self.send_response(code); self.end_headers(); self.wfile.write(json.dumps(body).encode())
    def do_GET(self):
        project, rest = re.match(r"/projects/(\w+)/(.*)", self.path).groups()
        if self.headers["X-Artio-Orchestra-Project-ID"] != project: return self.answer(403, {})
        rows = [dict(j, project_id=project) for j in jobs[project].values()]
        if rest == "jobs": return self.answer(200, rows)
        if rest == "schedules": return self.answer(200, schedules[project])
        if rest.startswith("runs"): return self.answer(200, [{"job_id": "a", "run_id": "r1", "status": "RUNNING"}] if project == "src1" else [])
        for row in rows:
            if rest == "jobs/" + row["job_id"]: return self.answer(200, row)
        self.answer(404, {})
    def do_PUT(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/test": globals().update(body); return self.answer(200, {})
        project, name, version = re.match(r"/projects/(\w+)/jobs/(\w+)\?expected_version=(\d+)$", self.path).groups()
        if conflict:  # somebody else changes the job between the read and this
            conflict.pop(); jobs[project][name].update(version=jobs[project][name]["version"] + 1, timeout_seconds=99)
        if int(version) != jobs[project][name]["version"]: return self.answer(409, {"detail": "job version conflict"})
        if "version" in body or "project_id" in body: return self.answer(422, {})
        jobs[project][name] = dict(body, version=int(version) + 1); self.answer(200, {})
    def log_message(self, *a): pass

server = HTTPServer(("127.0.0.1", 0), Master)
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); tls.load_cert_chain("etc/host.crt", "etc/host.key")
server.socket = tls.wrap_socket(server.socket, server_side=True)
print(server.server_port, flush=True); server.serve_forever()
PY
python3 master.py >port 2>master.err & MASTER=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s port ] && break; sleep 1; done
ARTIO_ORCHESTRA_API_TLS_PORT=$(cat port); export ARTIO_ORCHESTRA_API_TLS_PORT
# The host's paths are the test's; its k3s hands out the Secret in secret.json.
cat >bin/python3 <<STUB
#!/bin/sh
if [ "\$1" = - ] && [ "\${3#https://127.0.0.1:}" != "\${3:-}" ]; then shift; sed 's|/etc/xogta/tls|$T/etc|g; s|/etc/xogta|$T/etc|g' >"$T/remote.py"; exec "$PYTHON" "$T/remote.py" "\$@"; fi
exec "$PYTHON" "\$@"
STUB
printf '#!/bin/sh\ncat "%s/secret.json"\n' "$T" >bin/k3s
chmod +x bin/python3 bin/k3s
secret() { printf '{"data":{"webhooks.json":"%s"}}' "$(printf '%s' "$1" | openssl base64 -A)" >secret.json; }
ask() { curl -sS --cacert etc/ca.pem "$@"; }
at=https://127.0.0.1:$ARTIO_ORCHESTRA_API_TLS_PORT
on() { for p in src1 src2; do ask -H "X-Artio-Orchestra-Project-ID: $p" "$at/projects/$p/jobs"; done | python3 -c '
import json, sys
text, d, out = sys.stdin.read(), json.JSONDecoder(), []
while text:
    rows, end = d.raw_decode(text); text = text[end:]
    out += ["%s=%s" % (r["job_id"], "on" if r["enabled"] else "off") for r in rows]
print(" ".join(out))'; }
set_master() { ask -X PUT --data "$1" "$at/test" >/dev/null; }

estate pause >out 2>&1 || cat out
check "pause turns off the jobs that are on" "$(on)" "a=off off=off b=off"
check "and says what is still running" "$(grep -c 'still running: src1 a (r1)' out)" 1
estate pause >out 2>&1
check "a second pause forgets nothing" "$(grep -c '^  src. [ab]$' out)" 2
set_master '{"conflict":[1]}'
(ONLY=src1; export ONLY; estate resume) >out 2>&1
check "resume can take one host's" "$(on)" "a=on off=off b=off"
check "and does not write over a change made meanwhile" "$(ask -H 'X-Artio-Orchestra-Project-ID: src1' "$at/projects/src1/jobs/a" | grep -c '"timeout_seconds": 99')" 1
estate resume >out 2>&1
check "the rest follow, and the job that was off stays off" "$(on)" "a=on off=off b=on"
check "nothing is left recorded" "$(ls etc/paused-jobs.json 2>/dev/null || true)" ""
estate resume >out 2>&1; check "resuming again does nothing" "$(cat out)" "nothing is paused"
estate pause >out 2>&1; set_master '{"jobs":{"src1":{},"src2":{}}}'
estate resume >out 2>&1 && check "a job deleted meanwhile is not an error" "$(grep -c '^gone since: ' out)" 2

# ------------------------------------------------------- what verify says
named() { set_master "{\"jobs\":{\"src1\":{\"a\":{\"job_id\":\"a\",\"enabled\":true,\"version\":1,\"recovery_policy\":{\"escalation_channels\":$1}}},\"src2\":{}},\"schedules\":{\"src1\":${2:-[]},\"src2\":[]}}"; }
sed "s/^VERIFY_SCRIPT='\$/VERIFY_SCRIPT='echo ok; exit; /" "$HERE/../estate.sh" >verify.sh
verify() { rc=0; sh verify.sh verify >out 2>&1 || rc=$?; echo "$rc"; }
printf '#!/bin/sh\ncase $* in *"python3 -"* ) while [ "${1#root@}" = "$1" ]; do shift; done; shift; sh -c "$*" ;; * ) cat >/dev/null; echo ok ;; esac\n' >bin/ssh
secret '{"ops":"https://a.example/hidden-path"}'
named '["ops"]'; check "a job whose channel exists passes" "$(verify)" 0
check "and the channel is named, not its address" "$(grep -c 'alert channels: ops$' out) $(grep -c hidden-path out || true)" "1 0"
named '["ops","opps"]'; check "one that does not exist fails" "$(verify)" 1
check "by name" "$(grep -c 'src1 a: its recovery policy names the channel opps, which does not exist' out)" 1
named '[]' '[{"job_id":"a","actions":[{"action_type":"NOTIFY","parameters":{"channel":"nobody"}}],"must_complete_by":"2026-01-01T00:00:00Z"}]'
check "so do an action's and a deadline's" "$(verify) $(grep -c 'an action names the channel nobody\|its deadline names the channel sla' out)" "1 2"
secret '{"estate":"https://127.0.0.1:9/notifications"}'
named '["estate"]'; check "a placeholder of an earlier install fails" "$(verify) $(grep -c 'names the channel estate, which is a placeholder' out)" "1 1"
named '[]'; check "with no job naming one, no channel is no failure" "$(verify) $(grep -c 'alert channels: none configured' out)" "0 1"
[ "$fails" = 0 ] || exit 1
