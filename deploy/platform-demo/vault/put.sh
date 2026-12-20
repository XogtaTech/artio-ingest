#!/bin/sh
# Write one secret's keys to secret/artio/<path>, prompted and never echoed.
#
#   vault/put.sh cloud/aws AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION ARTIO_CLOUD_BUCKET ARTIO_GLUE_DATABASE
#   vault/put.sh kyc dsn
#
# Nothing typed here reaches the shell history, a file in the repo or a chat:
# the values go from the terminal to Vault and nowhere else.
set -eu
D=$(cd "$(dirname "$0")/.." && pwd); ST="$D/.state/vault"
[ $# -ge 2 ] || { echo "usage: vault/put.sh <path under secret/artio/> <key> [<key>...]" >&2; exit 2; }
p="$1"; shift
. "$ST/root.env"
# The terminal's line editor holds at most 1024 characters of one line (macOS
# MAX_CANON), which a pasted service-account key exceeds: the line is cut and
# Return never arrives. The prompt therefore reads the terminal itself with
# canonical mode and echo off — any length, nothing shown, Backspace honoured,
# Ctrl-C still Ctrl-C — and restores the terminal when done.
readsecret() {
  python3 -c '
import sys, termios
f = open("/dev/tty", "rb+", buffering=0); fd = f.fileno()
old = termios.tcgetattr(fd); new = termios.tcgetattr(fd)
new[3] = new[3] & ~(termios.ECHO | termios.ICANON)
termios.tcsetattr(fd, termios.TCSANOW, new)
buf = b""
try:
    while True:
        c = f.read(1)
        if not c or c in (b"\n", b"\r"): break
        if c in (b"\x7f", b"\x08"): buf = buf[:-1]; continue
        buf += c
finally:
    termios.tcsetattr(fd, termios.TCSANOW, old)
sys.stdout.write(buf.decode())'
}
# The values travel as one JSON object on stdin (vault kv put ... -): each
# stays whole whatever it holds (a DSN's spaces, a glob character), and none
# is on a command line where ps would show it.
json='{}'
for k in "$@"; do
  printf '%s: ' "$k" >&2; v=$(readsecret); printf '\n' >&2
  json=$(J=$json K=$k V=$v python3 -c 'import json, os; d = json.loads(os.environ["J"]); d[os.environ["K"]] = os.environ["V"]; print(json.dumps(d))')
done
printf '%s' "$json" | VAULT_TOKEN=$VAULT_ROOT_TOKEN docker exec -i -e VAULT_ADDR=http://127.0.0.1:8200 -e VAULT_TOKEN artio-vault vault kv put -mount=secret "artio/$p" - >/dev/null
echo "secret/artio/$p written: $*"
