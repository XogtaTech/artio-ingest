#!/bin/sh
# A question that fails is no answer. A pipe hides that it failed, as the shell sees only how the last command
# of it ended: "$(vault_sql ... | sort)" is empty and well when the database was not there. So in the installer
# no question to a database or a host stands before a pipe. Its answer goes into a variable or a file, is
# checked, and is worked on after that.
#
#   release/estate/test/failed-questions-test.sh [<file>...]
#
# And what the roles do when an answer fails, with stand-ins for Vault and for the cluster. Needs python3 and jq.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
[ $# != 0 ] && only=yes || only=no
[ $# != 0 ] || set -- "$HERE"/../*.sh "$HERE"/../roles/*/*.sh
python3 -I - "$@" <<'PY'
import re
import sys

ASKS = "vault|vault_says|kc|helm|kd_q|kd_rows|kd_targets|kd_other|kd_su|kd_ask|kd_ask_vault|vault_sql|local_db|cus_db|vault_db|ask_side|side|answer|q|psql|said|promote_on|pg_facts|facts"
# What stands before a pipe all the same, and why that is no harm.
MAY = {
    "vault status -format=json": "it ends with 2 when the Vault is sealed, so what it says is what counts, and jq -e fails on nothing",
    "generate-root -init": "without its nonce no root token comes out, which is looked at after it",
    'generate-root -nonce="$nonce"': "the same",
    'vault secrets list -format=json | jq -e': "without an answer it is made, which fails when it is there or when Vault is not",
    'vault auth list -format=json | jq -e': "the same",
    'views=$(vault_sql': "for a message alone: the install ends either way",
    "--dry-run=client -o yaml | kc apply": "nothing is asked of the cluster, and apply fails on nothing",
    'q "SHOW listen_addresses" | tr': "without an answer the setting is written that is wanted",
    "ACT=facts | grep -qx kind=standby": "without an answer nothing is turned back, and it says how to go on",
    "echo xogta-answer; cut -d' ' -f1 $(lent)/owner": "the lock is known by its checksum, which is asked for before and checked",
}
asked = re.compile(r"(?:^|[;&|({!]|\$\(|\bif|\bwhile|\buntil|\bthen|\bdo|\belse)\s*(?:" + ASKS + r")(?=\s)")


def pipes(line):
    """The commands of a line that are followed by a pipe, from where each begins."""
    start, quote, i, stack = 0, "", 0, []
    while i < len(line):
        c = line[i]
        if c == "\\":
            i += 2
            continue
        if line.startswith("$(", i) and quote != "'":
            stack.append((start, quote))
            start, quote = i + 2, ""
            i += 2
            continue
        if not quote and c == ")" and stack:
            start, quote = stack.pop()
        elif quote:
            if c == quote:
                quote = ""
        elif c in "\"'":
            quote = c
        elif line.startswith("||", i) or line.startswith("&&", i):
            start = i + 2
            i += 2
            continue
        elif c == "|":
            yield line[start:i]
            start = i + 1
        elif c in ";{(":
            start = i + 1
        i += 1


bad = 0
for name in sys.argv[1:]:
    with open(name, encoding="utf-8") as text:
        for number, line in enumerate(text, 1):
            if line.lstrip().startswith("#"):
                continue
            for command in pipes(line.rstrip("\n")):
                if asked.search(command) and not any(m in line for m in MAY):
                    print(f"FAIL {'/'.join(name.rsplit('/', 2)[1:])}:{number}: a question before a pipe: {command.strip()[:140]}")
                    bad += 1
if bad:
    sys.exit(1)
print("ok   no question to a database or a host stands before a pipe")
PY
# The login of a vault owns its database, and what is in it, its search_path too. So the superuser says there what its own
# is, or the vault's login asks. In every line, also of what goes to another host, and in the guide.
python3 -I - "$@" "$HERE/../../../docs/ESTATE.md" <<'PY'
import re
import sys

SUPER = re.compile(r"(?:\bsu postgres -c|\brunuser -u postgres --).*?\b(?:psql|pg_dump|pg_restore|vacuumdb|reindexdb)\b(.*)")
# What does it all the same, and why that is no harm.
MAY = {
    "schema_in() {": "custody's schema, in public, where nobody but postgres makes anything (custody_rights, before it)",
    "pg_restore -l": "reads a file",
}
bad = 0
for name in sys.argv[1:]:
    with open(name, encoding="utf-8") as text:
        for number, line in enumerate(text, 1):
            if name.endswith(".sh") and line.lstrip().startswith("#"):
                continue
            for part in re.split(r"(?=\bsu postgres -c|\brunuser -u postgres --)", line):
                run = SUPER.search(part)
                if not run:
                    continue
                to = re.search(r"(?:\s-d\s*|\bdbname=)[\"\\]*([\w$({]+)", run.group(1))
                if not to or to.group(1) == "postgres" or "replication=true" in part:
                    continue
                if re.search(r"\s-U\s", run.group(1)) or "search_path=pg_catalog" in part or any(m in line for m in MAY):
                    continue
                print(f"FAIL {'/'.join(name.rsplit('/', 2)[1:])}:{number}: the superuser in a vault's database, by a search_path that its login can set: {part.strip()[:140]}")
                bad += 1
if bad:
    sys.exit(1)
print("ok   the superuser goes into a vault's database by a search_path of its own")
PY
[ "$only" = no ] || exit 0
fails=0; ok() { echo "ok   $1"; }; bad() { echo "FAIL $1: $(tail -n 3 "$T/out")"; fails=$((fails + 1)); }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail() { echo "error: $*" >&2; exit 1; }; warn() { echo "warning: $*" >&2; }; say() { :; }; logger() { :; }
# as_a_role <command>...: how it ends in e_rc, when a command that fails ends it as in a role. Never as a condition: there the
# shell goes on after a failure.
as_a_role() { set +e; (set -e; "$@") >"$T/out" 2>&1; e_rc=$?; set -e; }
piece() { sed -n "/^$2() {/,/^}/p" "$HERE/../roles/$1/setup.sh"; }

# Custody. Vault's answers; a word in "down" is what it does not answer.
eval "$(piece custody vault_says)"
vault() {
	echo "$*" >>"$T/asked"
	case "$*" in *"$(cat "$T/down")"* ) echo "Error: connection refused" >&2; return 2 ;; esac
	case "$*" in
		"token lookup -format=json" ) echo '{"data":{"accessor":"mine"}}' ;;
		"list "* ) echo '["mine","older","gone","ended","other"]' ;;
		*"-accessor older"* ) echo '{"data":{"policies":["root"]}}' ;;
		*"-accessor gone"* ) echo "dial tcp: connection refused" >&2; return 2 ;;
		*"-accessor ended"* ) printf 'Code: 400. Errors:\n\n* 1 error occurred:\n\t* invalid accessor\n' >&2; return 2 ;;
		*"-accessor other"* ) echo '{"data":{"policies":["tok-hmac"]}}' ;;
		*"-field="* ) printf 'an-id\r\n' ;;
	esac
}
echo nothing >"$T/down"
[ "$(vault_says read -field=role_id x)" = an-id ] && ok "custody: an id that Vault gives" || bad "vault_says"
echo "read -field" >"$T/down"
an_id() { id=$(vault_says read -field=role_id x); echo "went on with '$id'"; }
as_a_role an_id; if [ $e_rc = 0 ]; then bad "custody goes on without an id"; else grep -q "Vault did not answer" "$T/out" && ok "  and one that it does not give ends the install" || bad "an id that is missing"; fi
sed -n '/^	it_says=$(vault_says token lookup/,/^	done/p' "$HERE/../roles/custody/setup.sh" >"$T/tokens"; [ "$(wc -l <"$T/tokens")" -gt 9 ] || { echo "FAIL the piece about old root tokens is gone"; exit 1; }
tokens() { : >"$T/asked"; echo "$1" >"$T/down"; as_a_role . "$T/tokens"; }
tokens nothing; [ $e_rc = 0 ] && [ "$(grep '^token revoke' "$T/asked")" = "token revoke -accessor older" ] && grep -q "accessor gone may do could not be asked" "$T/out" && ! grep -q "accessor ended" "$T/out" && ok "custody: an older root token is revoked, no other, and one that cannot be asked about is named" || bad "older root tokens"
tokens "list "; if [ $e_rc = 0 ]; then bad "custody goes on without the list of tokens"; else [ -z "$(grep '^token revoke' "$T/asked")" ] && ok "  and without the list the install ends" || bad "the list of tokens"; fi

# Orchestra. The cluster's answers.
eval "$(piece orchestra db_password)"; eval "$(piece orchestra db_password_in)"; eval "$(sed -n '/^pg_scram() {/,/^}/p' "$HERE/../lib.sh")"
rand_hex() { echo made-anew; }; kc_secret() { echo "secret $*" >>"$T/asked"; }
kc() {
	case $1 in get ) [ "$cluster" != down ] || { echo "The connection to the server was refused" >&2; return 1; }; printf '%s' "$secret" ;; rollout ) echo "again $*" >>"$T/asked" ;;
		exec ) case "$*" in *PGPASSWORD* ) IFS= read -r said; [ "$said" = "$database" ] ;; * ) cat >"$T/sql" ;; esac ;; esac
}
password() { : >"$T/asked"; rm -f "$T/sql"; cluster=$1 secret=$2 database=${3:-}; as_a_role all_of_it; }
# shellcheck disable=SC2154 # set by db_password
all_of_it() { db_pass=""; db_password; echo "=$db_pass"; db_password_in; }
password up "$(printf the-one | base64)" the-one; [ $e_rc = 0 ] && grep -qx "=the-one" "$T/out" && [ ! -s "$T/asked" ] && [ ! -e "$T/sql" ] && ok "orchestra: the password that is there stays, and a database that has it is left alone" || bad "a password that is there"
password up "$(printf the-one | base64)" another; [ $e_rc = 0 ] && grep -q "PASSWORD 'SCRAM-SHA-256[$]4096:" "$T/sql" && ! grep -q the-one "$T/sql" && grep -q "^again rollout restart deployment" "$T/asked" && ok "  one that has another gets it, not in the clear, and the Master starts again" || bad "a database with another password"
password up ""; [ $e_rc = 0 ] && grep -qx "=made-anew" "$T/out" && grep -q "^secret artio-orchestra-postgres-auth password made-anew" "$T/asked" && ok "  a new one is made when there is none" || bad "no password yet"
password down ""; if [ $e_rc = 0 ]; then bad "orchestra makes a new password though the cluster did not answer"; else [ ! -s "$T/asked" ] && grep -q "Nothing was changed" "$T/out" && ok "  and not when the cluster does not answer" || bad "a cluster that does not answer"; fi
[ "$fails" = 0 ]
