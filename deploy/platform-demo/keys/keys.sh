#!/bin/sh
# Key management between business days, on the estate as it runs:
#
#   1. Artio Custody: the key that seals card numbers in the vault is rotated.
#      Every card is re-encrypted under the new key online, and the old key is
#      retired; the next day's card feed tokenises as before.
#   2. Artio Keyring: one customer asks to be erased (GDPR Article 17). Their
#      key is destroyed, so their names, birth date and address, in every copy
#      of every table that holds them, can no longer be read: crypto-shredding.
#      Nothing is searched for and no file is rewritten. The same person is
#      known to a second system by another identifier, linked to the first, and
#      is erased there with it. The bank removes them from its core system too,
#      so the next day's load no longer carries them.
#   3. Artio Keyring: the KEK that wraps every customer's key is rotated, on
#      the authority of an approved change, and the old KEK retired. A customer
#      who is still live reads as before; the erased one stays erased.
#
#   ./keys/keys.sh                  ARTIO_DEMO_ERASE=<customer id> picks who is erased (97)
#
# run-all.sh runs it after day 1. Each part prints what it did and what it
# checked; the link's record lands in evidence/keyring/links/, the erasure's
# attestation in evidence/keyring/erasure/, the rotation's approval record in
# evidence/keyring/rotation/.
set -eu
cd "$(dirname "$0")/.."
D=$(pwd)
. ./env.sh
ST="$D/.state"
BIN="${ARTIO_BIN:-$HOME/.artio/bin}"
WHO=${ARTIO_DEMO_ERASE:-97}
WITNESS=$((WHO + 1))
ALIAS="cards:$WHO"   # the same person, as a second system knows them
case $ARTIO_CORE_DB in postgres) CORE_SVC=src-pg ;; *) CORE_SVC=oracle ;; esac

say() { printf '\n== %s\n' "$*"; }
ok()  { printf '   %s\n' "$*"; }

./estate.sh up custody keyring "$CORE_SVC" >/dev/null

# ------------------------------------------------------------- 1. Custody --
say "1. Artio Custody: rotate the key that seals card numbers"
CUSTODY=$(cd ../../../artio-custody && pwd)
[ -f "$CUSTODY/.testenv/approle.env" ] || CUSTODY="$HOME/.artio/src/artio-custody"
(cd "$CUSTODY" && ROTATE_OPERATOR=platform-demo bash deploy/testenv/rotate-dek.sh) > "$ST/keys-custody.log" 2>&1 || true
sed 's/\x1b\[[0-9;]*m//g' "$ST/keys-custody.log" |
  grep -E 'dek is now|vault rows by DEK|DEK rotation to|come back unchanged|RESULT' | sed 's/^ *//; s/^/   /'
grep -q 'every card preserved' "$ST/keys-custody.log" ||
  { echo "keys: the card-number key rotation did not finish; $ST/keys-custody.log has its output" >&2; exit 1; }

# ------------------------------------------------------------- 2. Erasure --
# The operator's CLI reads its credentials from owner-only files.
CLI="$ST/keyring-cli"; (umask 077; mkdir -p "$CLI")
sed -n 's/^ARTIO_KEYRING_API_TOKEN=//p' "$ST/keyring.env" | tr -d '\n' > "$CLI/api-token"
sed -n 's/^ARTIO_KEYRING_RESTRICTED_CAPABILITY=//p' "$ST/keyring.env" | tr -d '\n' > "$CLI/capability"
chmod 600 "$CLI/api-token" "$CLI/capability"
export ARTIO_KEYRING_URI="http://127.0.0.1:$ARTIO_KEYRING_PORT"
export ARTIO_KEYRING_API_TOKEN_FILE="$CLI/api-token" ARTIO_KEYRING_RESTRICTED_CAPABILITY_FILE="$CLI/capability"
keyring() { "$BIN/artio-keyring" "$@"; }
# The daemon made again with the KEKs keyring.env now holds; its start-up log
# is kept, and shown only if it does not come up.
restart_keyring() {
  docker rm -f artio-keyringd >/dev/null
  ./estate.sh up keyring >/dev/null 2>"$ST/keys-keyring.log" || { cat "$ST/keys-keyring.log" >&2; exit 1; }
}

# seal <out.json>: a value sealed for each of the two customers, the way the
# KYC contract seals their names; read <in.json> <label>: open them again.
seal() {
  python3 - "$1" <<PY
import json, sys, urllib.request
req = urllib.request.Request("$ARTIO_KEYRING_URI/v1/encrypt", method="POST",
    data=json.dumps({"dataset": "customer-profile-kyc", "subjects": ["customer:$WHO", "customer:$WITNESS"],
                     "values": ["SAMPLE-NAME-$WHO", "SAMPLE-NAME-$WITNESS"]}).encode(),
    headers={"Authorization": "Bearer " + open("$CLI/api-token").read(), "Content-Type": "application/json"})
json.dump(json.load(urllib.request.urlopen(req))["values"], open(sys.argv[1], "w"))
PY
}
read_back() {
  python3 - "$1" "$2" <<PY
import json, sys, urllib.request, urllib.error
ct = json.load(open(sys.argv[1]))
for subject, value in (("customer:$WHO", ct[0]), ("customer:$WITNESS", ct[1])):
    req = urllib.request.Request("$ARTIO_KEYRING_URI/v1/decrypt", method="POST",
        data=json.dumps({"subjects": [subject], "values": [value]}).encode(),
        headers={"Authorization": "Bearer " + open("$CLI/api-token").read(),
                 "x-restricted-capability": open("$CLI/capability").read(), "Content-Type": "application/json"})
    try:
        out = json.load(urllib.request.urlopen(req))["values"][0]
        print(f"   {sys.argv[2]}: {subject} reads as {out}")
    except urllib.error.HTTPError as e:
        print(f"   {sys.argv[2]}: {subject} cannot be read ({e.code}: {json.load(e).get('error', '')})")
PY
}

# seal_alias <value> <out.json>: a value written under the person's other
# identifier. expect_person <status> <file>...: every value in the files is
# answered with that status, whichever of the person's names asks for it.
seal_alias() {
  python3 - "$1" "$2" <<PY
import json, sys, urllib.request
req = urllib.request.Request("$ARTIO_KEYRING_URI/v1/encrypt", method="POST",
    data=json.dumps({"dataset": "customer-profile-kyc", "subjects": ["$ALIAS"], "values": [sys.argv[1]]}).encode(),
    headers={"Authorization": "Bearer " + open("$CLI/api-token").read(), "Content-Type": "application/json"})
json.dump([[sys.argv[1], json.load(urllib.request.urlopen(req))["values"][0]]], open(sys.argv[2], "w"))
PY
}
expect_person() {
  python3 - "$@" <<PY
import json, sys, urllib.request, urllib.error
want, n = int(sys.argv[1]), 0
for path in sys.argv[2:]:
    for plain, ct in json.load(open(path)):
        for name in ("customer:$WHO", "$ALIAS"):
            req = urllib.request.Request("$ARTIO_KEYRING_URI/v1/decrypt", method="POST",
                data=json.dumps({"subjects": [name], "values": [ct]}).encode(),
                headers={"Authorization": "Bearer " + open("$CLI/api-token").read(),
                         "x-restricted-capability": open("$CLI/capability").read(), "Content-Type": "application/json"})
            try:
                got, out = 200, json.load(urllib.request.urlopen(req))["values"][0]
            except urllib.error.HTTPError as e:
                got, out = e.code, ""
            if got != want or (want == 200 and out != plain):
                sys.exit(f"keys: {plain} asked for as {name}: {got} {out}, expected {want}")
            n += 1
print(f"   {n} reads of the linked person's values, by either name: all {want}")
PY
}

say "2. Artio Keyring: customer $WHO asks to be erased (GDPR Article 17)"
keyring status -subject "customer:$WHO" | sed 's/^/   /'
seal "$ST/keys-sample.json"
read_back "$ST/keys-sample.json" "before"
# The same on what the day's load wrote: look.py takes the customer's name from
# the lake and asks for it, now and after the erasure. run-all.sh shows it at its end.
look() { [ ! -f "$ST/look.json" ] || "$D/ehr/.venv/bin/python" look.py "$@"; }
look lake
look read before
mkdir -p evidence/keyring/erasure evidence/keyring/links
# The person's record in a second system: one value from before the two
# identifiers were linked, one from after.
seal_alias "SAMPLE-CARDS-$WHO-BEFORE-LINK" "$ST/keys-alias-1.json"
keyring link -subject "$ALIAS" -master "customer:$WHO" -authority MDM -reference "MDM-DEMO-$WHO" \
  -evidence-dir evidence/keyring/links | sed 's/^/   /'
seal_alias "SAMPLE-CARDS-$WHO-AFTER-LINK" "$ST/keys-alias-2.json"
expect_person 200 "$ST/keys-alias-1.json" "$ST/keys-alias-2.json"
keyring erase -subject "customer:$WHO" -reason "GDPR Art. 17 erasure request DSR-DEMO-$WHO (platform demo)" \
  -requested "$(date -u +%Y-%m-%d)" -evidence-dir evidence/keyring/erasure | sed 's/^/   /'
keyring status -subject "customer:$WHO" | sed 's/^/   /'
read_back "$ST/keys-sample.json" "after"
look read after
expect_person 410 "$ST/keys-alias-1.json" "$ST/keys-alias-2.json"
rm -f "$ST/keys-alias-1.json" "$ST/keys-alias-2.json"
case $ARTIO_CORE_DB in
  postgres) docker exec -i -e PGOPTIONS=-cclient_min_messages=warning artio-src-pg psql -q -v ON_ERROR_STOP=1 -U artio -d sourcedb \
              -c "DELETE FROM kyc.customer_profile WHERE \"CUSTOMER_ID\" = $WHO" ;;
  *) . oracle/.state/kyc.env
     docker exec -i artio-src-oracle bash -c "sqlplus -s kyc/$KYC_PASSWORD@//localhost:1521/FREEPDB1" >/dev/null <<SQL
WHENEVER SQLERROR EXIT FAILURE
DELETE FROM KYC.CUSTOMER_PROFILE WHERE CUSTOMER_ID = $WHO;
COMMIT;
SQL
     ;;
esac
ok "the bank's core system no longer holds customer $WHO: the next load does not carry them"

# ------------------------------------------------------- 3. KEK rotation --
say "3. Artio Keyring: rotate the KEK that wraps every customer's key"
FROM=$(cat "$ST/keyring-kek-version" 2>/dev/null || echo 1); TO=$((FROM + 1))
OLD=$(sed -n 's/^ARTIO_KEYRING_KEK=//p' "$ST/keyring.env")
# keyring.env stays the one place the KEKs are kept: the new one current, the
# old one as a prior version until nothing is wrapped under it.
(umask 077
 grep -v -E '^ARTIO_KEYRING_KEK=|^ARTIO_KEYRING_KEK_PRIOR=' "$ST/keyring.env" > "$ST/keyring.env.new"
 echo "ARTIO_KEYRING_KEK=$(openssl rand -hex 32)" >> "$ST/keyring.env.new"
 echo "ARTIO_KEYRING_KEK_PRIOR=$FROM:$OLD" >> "$ST/keyring.env.new"
 mv "$ST/keyring.env.new" "$ST/keyring.env")
echo "$TO" > "$ST/keyring-kek-version"
restart_keyring
ok "the vault now holds KEK v$TO, and v$FROM as prior"
keyring rotation | sed 's/^/   /' || true

# The approval. A KEK rotation runs on the authority of a merged pull request
# with two reviewers who are not its author, all of them on the commit that
# merged; the vault checks that record before it moves a key. This is the
# demo's stand-in for that record, named as one (its file name says
# demo-approval, and its repository and people are examples); a deployment
# hands over the one its forge produced. artio-keyring reads the record
# strictly and refuses any key it does not know, so it carries nothing else.
mkdir -p evidence/keyring/rotation
AUTH="evidence/keyring/rotation/kek-v$FROM-to-v$TO.demo-approval.json"
COMMIT=$(openssl rand -hex 20); NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cat > "$AUTH" <<JSON
{
  "Request": {"Vault": "", "From": $FROM, "To": $TO},
  "Repository": "example/key-ceremonies", "PullRequest": $TO,
  "Requester": "demo-operator", "Merged": true, "MergeCommit": "$COMMIT",
  "Approvals": [
    {"Reviewer": "demo-reviewer-a", "Commit": "$COMMIT", "At": "$NOW"},
    {"Reviewer": "demo-reviewer-b", "Commit": "$COMMIT", "At": "$NOW"}
  ]
}
JSON
# A refused rotation stops here: retiring v$FROM below would leave the vault
# unable to open every key still wrapped under it.
if ! keyring rotate -from "$FROM" -authorization "$AUTH" > "$ST/keys-rotate.log" 2>&1; then
  sed 's/^/   /' "$ST/keys-rotate.log" >&2
  echo "keys: the KEK rotation was refused; v$FROM stays the vault's prior version" >&2
  exit 1
fi
sed 's/^/   /' "$ST/keys-rotate.log"
keyring rotation | sed 's/^/   /'

say "retire KEK v$FROM: the vault restarted with v$TO alone"
(umask 077; grep -v '^ARTIO_KEYRING_KEK_PRIOR=' "$ST/keyring.env" > "$ST/keyring.env.new"; mv "$ST/keyring.env.new" "$ST/keyring.env")
restart_keyring
keyring rotation | sed 's/^/   /'
read_back "$ST/keys-sample.json" "after the KEK rotation"
keyring status -subject "customer:$WHO" | sed 's/^/   /'
rm -f "$ST/keys-sample.json"
echo
echo "keys: card-number key rotated, customer $WHO erased, KEK v$FROM retired for v$TO"
