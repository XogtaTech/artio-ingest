#!/bin/sh
# What estate.sh does about Agents, with no host: which inventories it takes,
# which host gets which credential, and what "api" and "job" ask of a host,
# with ssh stubbed.
#
#   release/estate/test/agent-estate-test.sh
#
# Needs sh and openssl.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
cd "$T"
estate() { sh "$HERE/../estate.sh" "$@"; }
inventory() { # inventory <src1's roles> [<src1's name>] [<orch's roles>]
	cat >estate.inventory <<INV
ESTATE_NAME=lab
VERSION=1.0.0
TRANSPORT=vlan
HOSTS="
kr    keyring   203.0.113.11  10.0.0.11
cu    custody   203.0.113.12  10.0.0.12
${2:-src-1} $1  203.0.113.13  10.0.0.13
src2  source    203.0.113.14  10.0.0.14  SOURCE_KIND=postgres
or    ${3:-orchestra} 203.0.113.15  10.0.0.15
"
INV
}
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
refused() { if estate init >out 2>&1; then echo "FAIL $1: accepted"; fails=$((fails + 1)); else check "$1" "$(grep -c "$2" out)" 1; fi; }
names() { sed -n 's/^\([A-Z_0-9]*\)=.*/\1/p' "estate-state/$1/secrets.env" | grep AGENT | paste -sd' ' - || true; }

inventory agent; refused "an Agent without a source is refused" "give the host the source role too"
inventory source,agent src-1 target; refused "an Agent without Orchestra is refused" "no host has the orchestra role"
inventory source,agent Src_1; refused "a name the bus cannot carry is refused" "lower-case letters"

# An estate from before Agents, then one that gains an Agent.
inventory source; estate init >out 2>&1 || { cat out; exit 1; }
before=$(cat estate-state/secrets.env)
check "no Agent, no Agent's password" "$(grep -c AGENT estate-state/secrets.env || true)" 0
check "and Orchestra is told of none" "$(grep ORCHESTRA_AGENTS estate-state/or/estate.conf)" "ORCHESTRA_AGENTS=''"
inventory source,agent; estate init >out 2>&1 || { cat out; exit 1; }
check "the credentials it had are kept" "$(grep -v AGENT estate-state/secrets.env)" "$before"
check "the Agent's host gets its password" "$(names src-1)" ORCHESTRA_AGENT_PASS_SRC_1
check "so does Orchestra's" "$(names or)" ORCHESTRA_AGENT_PASS_SRC_1
check "no other source does" "$(names src2)" ""
check "nor a vault" "$(names kr)$(names cu)" ""
check "Orchestra is told of it" "$(grep ORCHESTRA_AGENTS estate-state/or/estate.conf)" "ORCHESTRA_AGENTS='src-1'"
estate init >out 2>&1
check "a second init keeps the password" "$(grep -c '^ORCHESTRA_AGENT_PASS_SRC_1=' estate-state/secrets.env)" 1

# Another tag for the Orchestra images: the hosts that run one are told, and a
# host's own line wins.
check "no tag named, none passed" "$(grep -l IMAGE_TAG estate-state/*/estate.conf || true)" ""
# shellcheck disable=SC1090 # written by estate.sh above
tag() { (. "./estate-state/$1/estate.conf"; echo "${ARTIO_ORCHESTRA_IMAGE_TAG:-}"); }
sed '1a\
ARTIO_ORCHESTRA_IMAGE_TAG=9.9.9
' estate.inventory >tagged; cp tagged estate.inventory; estate init >out 2>&1 || { cat out; exit 1; }
check "Orchestra and the Agent's host get the tag at the top" "$(tag or) $(tag src-1)" "9.9.9 9.9.9"
check "no other host does" "$(tag kr)$(tag cu)$(tag src2)" ""
sed '/^src-1 /s/$/  ARTIO_ORCHESTRA_IMAGE_TAG=8.8.8/' tagged >estate.inventory; estate init >out 2>&1 || { cat out; exit 1; }
check "a host's own line wins" "$(tag or) $(tag src-1)" "9.9.9 8.8.8"
inventory source,agent; estate init >out 2>&1 || { cat out; exit 1; }

# ssh: what was asked goes to a file; the Master has no such job, and what the
# host would register is what it was told.
mkdir bin
cat >bin/ssh <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$SSH_LOG"
case $* in
	*job.sh* ) echo '{"dataset_id": "raw.cards"}'; printf 'pair for '; cat ;;
	*"-X 'GET'"*datasets* ) exit 22 ;;
	*"-X 'POST'"*datasets* ) cat >"$SSH_LOG.dataset" ;;
	*"-X 'GET'"* ) echo '{"job":null,"schedule":null}' ;;
	*"-X 'PUT'"* ) cat >"$SSH_LOG.put" ;;
	* ) cat >/dev/null ;;
esac
STUB
chmod +x bin/ssh; PATH=$T/bin:$PATH; SSH_LOG=$T/ssh.log; export PATH SSH_LOG
printf 'contract: 1\nname: cards\n' >c.yaml
estate job src-1 c.yaml '0 6 * * 1-5' >out
check "a job is registered in the host's own project" "$(grep -c "root@203.0.113.15 .*-X 'PUT'.*Project-ID: src-1.*10.0.0.15:30443/projects/src-1/jobs/cards/registration'" ssh.log)" 1
check "the call presents the orchestra host's certificate" "$(grep -c -- "-X 'PUT'.*--cert /etc/xogta/tls/host.crt" ssh.log)" 1
check "the host is told what is registered, and answers what to" "$(cat ssh.log.put)" 'pair for {"job":null,"schedule":null}'
check "the dataset it writes is registered first" "$(cat ssh.log.dataset)" '{"dataset_id": "raw.cards"}'
check "and when it runs" "$(grep -c "root@203.0.113.13 .*job.sh 'cards' '.*' '0 6 \* \* 1-5'" ssh.log)" 1
: >ssh.log
if estate job src2 c.yaml >out 2>&1; then echo "FAIL a job for a host with no Agent was taken"; fails=$((fails + 1)); else echo "ok   a job for a host with no Agent is refused"; fi
printf "name: x'; reboot #\n" >bad.yaml
if estate job src-1 bad.yaml >out 2>&1 || estate job src-1 c.yaml "0'; reboot" >out 2>&1 || estate api GET "/projects/x'; reboot" >out 2>&1; then
	echo "FAIL a quote reached a command line"; fails=$((fails + 1)); else echo "ok   a name, a time or a path with a quote is refused"; fi
check "none of which reached a host" "$(wc -l <ssh.log | tr -d ' ')" 0
[ "$fails" = 0 ] || exit 1
