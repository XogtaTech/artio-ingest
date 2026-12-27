#!/bin/sh
# A question that fails is no answer. A pipe hides that it failed, as the shell sees only how the last command
# of it ended: "$(vault_sql ... | sort)" is empty and well when the database was not there. So in the installer
# no question to a database or a host stands before a pipe. Its answer goes into a variable or a file, is
# checked, and is worked on after that.
#
#   release/estate/test/failed-questions-test.sh [<file>...]
#
# And what the roles do when an answer fails, or is none of the form that Artio writes, with stand-ins for Vault, for
# the hosts and for the cluster. Needs python3, jq and openssl.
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
. "$HERE/cut.sh"
piece() { cut_out "$HERE/../roles/$1/setup.sh" "^$2() {"; }

# Custody. Vault's answers; a word in "down" is what it does not answer.
eval "$(piece custody vault_says; grep '^is_word() {' "$HERE/../lib.sh" || echo "echo 'FAIL is_word is gone' >&2; exit 97")"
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
eval "$(piece orchestra db_password)"; eval "$(piece orchestra db_password_in)"; eval "$(cut_out "$HERE/../lib.sh" '^pg_scram() {')"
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

# What is not root's, or comes from another host, is taken in the form that Artio writes, a line of it, and else not at all.
E=$HERE/../estate.sh L=$HERE/../lib.sh
# By a file: Linux takes no more than 128 KB in one argument, and lib.sh alone is more.
{ echo 'fail() { echo "error: $*" >&2; exit 1; }'; cat "$L"; } >"$T/with-lib"
in_lib() { printf '. "%s"\n%s\n' "$T/with-lib" "$1" >"$T/piece"; sh "$T/piece"; }
of_estate() { cut_out "$E" "^$1() {"; }
good='postgres://keyvault_app:pw@db.example:5432/keyring'
# verify's question about a login.
{ printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>%s/asked\n' "$T"; } >"$T/psql"; chmod +x "$T/psql"
sed -n '/^for f in \$DSNS/,/^done/p' "$E" | sed "s/'\"'\"'/'/g" >"$T/logins"; [ -s "$T/logins" ] || { echo "FAIL the piece about the logins is gone"; exit 1; }
logins() { : >"$T/asked"; printf "$1" >"$T/dsn"; as_a_role in_lib "PATH=$T:\$PATH; bad=0; DSNS=$T/dsn; $(cat "$T/logins"); echo bad=\$bad"; }
logins "$good\n"; grep -q "dbname=keyring user=keyvault_app" "$T/asked" && grep -qx bad=0 "$T/out" && ok "verify asks whether a login fits" || bad "verify and a login"
logins "$good\nconnect_timeout=99\n"; [ ! -s "$T/asked" ] && grep -q "is not as Artio wrote it" "$T/out" && grep -qx bad=1 "$T/out" && ok "  with a DSN of one line alone" || bad "a DSN of two lines: $(cat "$T/asked")"
at() { printf "$1" >"$T/dsn"; as_a_role in_lib "db_elsewhere $T/dsn"; }
at "$good\n"; [ $e_rc = 0 ] && grep -qx db.example:5432 "$T/out" && ok "where the database is, by its DSN" || bad "db_elsewhere"
at "postgres://keyvault_app:pw@localhost:5432/keyring\n"; [ $e_rc = 0 ] && [ ! -s "$T/out" ] && ok "  and nothing when it is here" || bad "a database that is here"
at 'postgres://keyvault_app:pw@db example;x:5432/keyring\n'; [ $e_rc != 0 ] && ! grep -q "example" "$T/out" && ok "  and no answer when that is not as Artio wrote it" || bad "a DSN that was changed"
# The primary, asked by its standby's host.
look() { : >"$T/asked"; as_a_role in_lib "PG_VERSION=17 PG_BASEBACKUP_TRIES=1; pg_data_of() { echo /d; }; pg_port_of() { echo 1; }; pg_position() { echo '1 0/5000000 0/5000000'; }; chown() { :; }
	su() { echo \"\$3\" >>$T/asked; case \$3 in *controldata* ) echo 'Database system identifier: 7' ;; *IDENTIFY* ) printf '%s\n' '7|$1|0/6000000|' ;; *TIMELINE* ) printf '%s\n' 'x|1	0/5000000	why' ;; esac; }
	pg_look keyring h 1 pw; echo fork=\$lk_fork"; }
look 2; [ $e_rc = 0 ] && grep -q "TIMELINE_HISTORY 2'" "$T/asked" && ok "a primary's history is asked for by its number" || bad "pg_look"
look '2;x'; [ $e_rc != 0 ] && ! grep -q TIMELINE "$T/asked" && grep -q "did not say which timeline" "$T/out" && ok "  and only by a number" || bad "a timeline that is no number: $(cat "$T/asked")"
mkdir -p "$T/data/pg_wal"; printf '1\t0/5000000\twhy\n2\tx;y\twhy\n' >"$T/data/pg_wal/00000003.history"
as_a_role in_lib "pg_history $T/data"; [ "$(cat "$T/out")" = "1 0/5000000" ] && ok "  and a history has positions, or none" || bad "a history"
# Vault: ids, and the versions of a key.
vault() { printf 'an-id\nanother line\n'; }
as_a_role an_id; if [ $e_rc = 0 ]; then bad "custody takes an id of two lines"; else grep -q "is no id" "$T/out" && ok "custody: an id is one line" || bad "an id of two lines"; fi
eval "$(cut_out "$HERE/../roles/custody/key-custody.sh" '^kv_versions() {')"
kv() { printf '{"data":{"versions":{"1":{"destroyed":false,"deletion_time":""},"%s":{"destroyed":false,"deletion_time":""}}}}' "$version"; }
version=2; [ "$(kv_versions dek live | paste -sd, -)" = 1,2 ] && ok "  and the versions of a key" || bad "kv_versions"
version="2/w x"; as_a_role kv_versions dek live; [ $e_rc != 0 ] && ok "  are numbers" || bad "a version that is no number"
# An Agent's key: what else its host sends with it is not kept.
if openssl genpkey -algorithm ed25519 -out "$T/key" 2>/dev/null && openssl pkey -in "$T/key" -pubout -out "$T/key.pub"; then
	eval "$(of_estate register_agents)"
	# shellcheck disable=SC2034 # read by what estate.sh has
	STATE=$T SSH_USER=root ESTATE_NAME=e; mkdir -p "$T/src"; step() { :; }; agent_names() { echo src; }; agent_public() { echo h; }; role_public() { echo o; }; orchestra_api() { :; }
	ssh() { case "$*" in *signing-key.pub.pem* ) cat "$T/key.pub"; echo "agent another"; cat "$T/key.pub" ;; * ) cat >"$T/sent" ;; esac; }
	as_a_role register_agents; [ $e_rc = 0 ] && cmp -s "$T/src/agent.pub.pem" "$T/key.pub" && [ "$(grep -c '^agent ' "$T/sent")" = 1 ] && ok "one key is taken from an Agent's host, and nothing beside it" || bad "an Agent's key: $(grep '^agent ' "$T/sent" | paste -sd' ' -)"
fi
# harvest: the name of a snapshot.
eval "$(of_estate harvest_host)"
release_lib() { :; }; has_role() { :; }; scp() { return 1; }
# shellcheck disable=SC2034 # the same
harvest() { snapshot=$1 RESULTS=$T/results SSH_USER=root; : >"$T/asked"; as_a_role harvest_host co orchestra p 10.0.0.1 "" </dev/null; }
ssh() { case "$*" in *tsdb/snapshot* ) printf '%s\n' "$snapshot" ;; * ) cat >/dev/null; printf '%s\n' "$*" >>"$T/asked" ;; esac; }
harvest 20261226T100000Z-1a2b3c; grep -q "tar czf /opt/xogta/prom-snap.tgz -C [^ ]* 20261226T100000Z-1a2b3c " "$T/asked" && ok "harvest takes the snapshot that Prometheus names" || bad "harvest and a snapshot"
harvest "2026 x"; ! grep -q prom-snap "$T/asked" && grep -q "did not give the name of a snapshot" "$T/out" && ok "  and no other word" || bad "a snapshot's name of two words"
eval "$(of_estate unpack)"
mkdir -p "$T/from/runs" "$T/into"; echo a >"$T/from/runs/a"; tar -czf "$T/plain.tgz" -C "$T/from" .; ln -s /elsewhere "$T/from/b"; tar -czf "$T/link.tgz" -C "$T/from" .
unpack "$T/plain.tgz" "$T/into" && [ "$(cat "$T/into/runs/a")" = a ] && [ ! -e "$T/into/.unpacked" ] && ok "  and unpacks what a host sends" || bad "an archive"
rm -rf "$T/into/runs"; ! unpack "$T/link.tgz" "$T/into" && [ -z "$(ls -A "$T/into")" ] && ok "  when it is files and directories" || bad "an archive with a link"
# The gate of a standby asks its primary for the history of a timeline, which is a number.
eval "$(sed -n '/^gate_check() {/,/^}/p' "$L")"
# shellcheck disable=SC2034 # read by gate_check
gate_where() { ga_data=x ga_tl=1 ga_end=0/3000000; }
gate_conf() { echo "$T/gate"; }; pg_control() { echo "Database system identifier: 77"; }
echo x >"$T/gate.pass"; echo 'GATE_HOST=h GATE_PORT=1' >"$T/gate.peer"
gate_ask() { echo "$1" >>"$T/asked"; case $1 in IDENTIFY_SYSTEM ) printf '77|%s|0/4000000|\n' "$on" ;; SHOW* ) echo off ;; * ) echo "1|0/3500000" ;; esac; }
for on in "2; x" ""; do : >"$T/asked"; gate_check keyring_standby && bad "a gate opens for a timeline that is none"; [ "$GATE_WHY" = "the primary did not say which timeline it is on" ] && ! grep -q HISTORY "$T/asked" && ok "a gate, and a primary that names a timeline '$on'" || bad "a gate and '$on': $GATE_WHY $(cat "$T/asked")"; done
on=2; : >"$T/asked"; gate_check keyring_standby || :; grep -qx "TIMELINE_HISTORY 2" "$T/asked" && ok "  and one that names a number" || bad "a gate and a number: $GATE_WHY"
[ "$fails" = 0 ]
