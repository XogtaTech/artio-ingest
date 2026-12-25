#!/bin/sh
# Bring up an estate across several hosts, from this machine.
#
#   sh estate.sh init      issue the CA, the certificates, the keys, the config
#   sh estate.sh push      copy each host its release and its configuration
#   sh estate.sh install   run install.sh on each host, in dependency order
#   sh estate.sh status    ask each host what it is running
#   sh estate.sh verify    check each host holds only its roles' secrets
#   sh estate.sh unseal    unseal the custody host's Vault (VAULT_UNSEAL=manual)
#   sh estate.sh harvest   copy every log, metric and artifact to this machine
#   sh estate.sh promote custody|keyring [--old-primary-is-down=powered-off|isolated]
#                          fail a vault's database over to its standby (see
#                          "promote" below); run it again to fail back
#   sh estate.sh restore custody|keyring
#                          give a replaced vault host back what it needs, before
#                          its install (docs/ESTATE.md, "Losing a vault host")
#   sh estate.sh rejoin custody|keyring
#                          rebuild the side the vault does not use as its
#                          synchronous standby (after a forced promote)
#   sh estate.sh replication custody|keyring
#                          pg_stat_replication as the vault's primary sees it
#   sh estate.sh key-custody custody|keyring move|check|forget|back
#                          move a vault's keys into the estate's KMS, check them
#                          on the primary and the standby, destroy the old copies
#                          (see "key custody" below)
#   sh estate.sh reveal <host> <namespace.table> <label> [both|card|subject|none]
#                          read a protected Iceberg table back to clear values
#                          under the estate's reveal grant, and match the run to
#                          the vaults' audit (see "reveal" below)
#   sh estate.sh reveal-upstream <batch> <concurrency>
#                          the custody gateway's fetches per reveal request
#   sh estate.sh job <host> <contract.yaml> ["<cron, UTC>"]
#                          register a contract as a job of the Agent on a host
#   sh estate.sh pause     stop Orchestra starting jobs, for an upgrade
#   sh estate.sh resume    let the jobs that pause stopped start again
#   sh estate.sh api <method> <path> [json file]
#                          call the Orchestra Master's API (see "agents" below)
#   sh estate.sh signed-bundle <host> <run id>
#                          one run's signed evidence bundle, on stdout
#
# Any of these takes ONLY="name name" to act on some hosts and not others:
#
#   ONLY="src1 tgt" sh estate.sh harvest
#   sh estate.sh watch     harvest on a loop, so a lost box loses minutes
#   sh estate.sh up        init, push, install, status and verify, in order
#
# It reads an inventory — ./estate.inventory by default — whose HOSTS block is
# one line per machine: a name, a role, a public address, a private address,
# and any settings that belong to that host alone.
#
#   ESTATE_NAME=lab
#   VERSION=0.1.0
#   SSH_USER=root
#   TRANSPORT=vlan                 # or wireguard, for hosts with no private network
#   PRIVATE_CIDR=10.0.0.0/24
#   HOSTS="
#   kr      keyring         203.0.113.11  10.0.0.11
#   kr-sb   standby,orchestra   203.0.113.12  10.0.0.12  STANDBY_OF=keyring
#   cu      custody         203.0.113.13  10.0.0.13
#   cu-sb   standby         203.0.113.14  10.0.0.14  STANDBY_OF=custody
#   src1    source,agent    203.0.113.15  10.0.0.15  SOURCE_KIND=ebcdic
#   src2    source          203.0.113.16  10.0.0.16  SOURCE_KIND=postgres
#   src3    source          203.0.113.17  10.0.0.17  SOURCE_KIND=kafka
#   src4    source          203.0.113.19  10.0.0.19  SOURCE_KIND=db2
#   tgt     target          203.0.113.18  10.0.0.18
#   "
#
# A host may carry more than one role — "standby,orchestra" above — and each is
# installed in turn, into its own directory. "agent" goes with source: it has
# the estate's Orchestra run that host's jobs.
#
# Several source hosts are the point of allowing more than one: a vault that is
# fast for one caller and slow for five is a vault nobody has measured. Source
# is the role that repeats — estate.inventory.11box has six — and standby
# appears once per vault. keyring, custody, target and orchestra are looked up by
# role, so each may appear once; load_inventory refuses an inventory that
# repeats one, or a name or private address, rather than quietly using the
# first. Lines in HOSTS starting with # are comments.
#
# ./estate-state holds the CA key, every host key and every shared credential.
# It is the most sensitive directory on this machine, and nothing in it is ever
# copied anywhere but the host it belongs to. A host gets only the credentials
# its roles use (role_secret_names): a source host never holds a replication
# password, a target never the keyring's token. The custody host's Vault
# unseal key and installer credential come back here (<host>/vault-operator.env)
# and go to that host only for the length of an install.
#
# Why the CA lives here and not on a host: a host that issues its own
# certificate proves nothing to the others. One CA, off the estate, is what
# makes "this is the source system" a statement the vaults can check.
set -eu

INVENTORY=${INVENTORY:-./estate.inventory}
STATE=${ESTATE_STATE:-./estate-state}
DIST=${ESTATE_DIST:-./dist-estate}
KMS_DIR=${KMS_DIR:-./estate-kms}

say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
# harvest_host calls warn; it was never defined here, so the first host whose
# journalctl wrote to stderr ended that harvest loop with "warn: not found".
warn() { printf 'warning: %s\n' "$*" >&2; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

# hosts_lines prints the HOSTS block without blank lines or # comments. Every
# loop and lookup over the inventory reads it through here: a commented-out
# box must not get a certificate, a WireGuard peer, a scrape target, or be
# returned by role_addr.
hosts_lines() {
	printf '%s\n' "$HOSTS" | awk 'NF && $1 !~ /^#/'
}

# check_inventory refuses an inventory that would be silently misread. Names
# key the certificate directory and ONLY; private addresses key the firewall
# and pg_hba; and keyring, custody, target and orchestra are found by role_addr,
# which takes the first match — a second one would be installed and never
# used. source may repeat, each with its SOURCE_KIND; standby repeats once per
# vault, each with its own STANDBY_OF.
check_inventory() {
	hosts_lines | awk -v db2_license="${DB2_LICENSE:-}" -v orchestra="$(role_addr orchestra)" '
		{
			if (NF < 4) { printf "host %s: need name, role, public and private address\n", $1; bad = 1 }
			if (seen_name[$1]++) { printf "host name %s appears twice\n", $1; bad = 1 }
			if (seen_ip[$4]++)   { printf "private address %s appears twice\n", $4; bad = 1 }
			n = split($2, r, ",")
			for (i = 1; i <= n; i++) {
				role = r[i]
				if (role !~ /^(keyring|custody|standby|source|target|orchestra|agent)$/) {
					printf "host %s: unknown role %s\n", $1, role; bad = 1
				}
				if (role ~ /^(keyring|custody|target|orchestra)$/ && count[role]++) {
					printf "role %s appears on more than one host (%s); it is looked up by role, so only the first would be used\n", role, $1; bad = 1
				}
				if (role == "agent") {
					if (("," $2 ",") !~ /,source,/) { printf "agent %s: an Agent runs a source host\047s jobs; give the host the source role too\n", $1; bad = 1 }
					if (orchestra == "") { printf "agent %s: no host has the orchestra role, and an Agent takes its work from there\n", $1; bad = 1 }
					# Its name is its project on the bus, part of a topic and of
					# a database role.
					if ($1 !~ /^[a-z0-9][a-z0-9-]*$/) { printf "agent %s: the host name must be lower-case letters, digits and hyphens\n", $1; bad = 1 }
				}
				if (role == "source") {
					kind = ""
					for (j = 5; j <= NF; j++) if ($j ~ /^SOURCE_KIND=/) kind = substr($j, 13)
					# Absent means ebcdic, as the source role defaults it.
					if (kind != "" && kind !~ /^(ebcdic|postgres|kafka|db2)$/) {
						printf "source %s: SOURCE_KIND must be ebcdic, postgres, kafka or db2\n", $1; bad = 1
					}
					# The IBM licence, accepted at the top of the inventory or
					# on the line of the host: refused here, before any push.
					if (kind == "db2") {
						lic = db2_license
						for (j = 5; j <= NF; j++) if ($j ~ /^DB2_LICENSE=/) lic = substr($j, 13)
						if (lic != "accept") { printf "source %s: SOURCE_KIND=db2 needs DB2_LICENSE=accept (IBM Db2 Community Edition and IBM\047s CLI driver are under IBM\047s licence)\n", $1; bad = 1 }
					}
					sources++
				}
				if (role == "standby") {
					of = ""
					for (j = 5; j <= NF; j++) if ($j ~ /^STANDBY_OF=/) of = substr($j, 12)
					if (of !~ /^(keyring|custody)$/) { printf "standby %s: STANDBY_OF must be keyring or custody\n", $1; bad = 1 }
					else if (standby_of[of]++) { printf "two standbys for %s; a vault has one\n", of; bad = 1 }
				}
			}
		}
		END { exit bad }' >&2 || fail "inventory $INVENTORY has the problems above"
}

load_inventory() {
	[ -r "$INVENTORY" ] || fail "no inventory at $INVENTORY (see the header of this script)"
	# shellcheck disable=SC1090 # $INVENTORY is the operator's inventory file (INVENTORY, default ./estate.inventory), named at run time
	. "$INVENTORY"
	: "${ESTATE_NAME:?inventory must set ESTATE_NAME}"
	: "${VERSION:?inventory must set VERSION}"
	: "${HOSTS:?inventory must set HOSTS}"
	SSH_USER=${SSH_USER:-root}
	TRANSPORT=${TRANSPORT:-wireguard}
	PRIVATE_CIDR=${PRIVATE_CIDR:-10.77.0.0/24}
	MESH_PORT=${MESH_PORT:-51820}
	ARCH=${ARCH:-amd64}
	VAULT_UNSEAL=${VAULT_UNSEAL:-local}
	case $VAULT_UNSEAL in
		local | manual ) ;;
		* ) fail "VAULT_UNSEAL must be local or manual, not '$VAULT_UNSEAL'" ;;
	esac
	check_inventory
}

# check_alerts: ALERT_CHANNELS_FILE, the alert channels as Orchestra takes them
# ({"ops": "https://...", "pager": {"type": "pagerduty", ...}}), and
# ALERT_CA_FILE, the CA of receivers that no public one signs. Refused here,
# before any host has it. What is wrong is said by channel and never with the
# address, which for some services is the credential.
check_alerts() {
	[ -n "${ALERT_CHANNELS_FILE:-}${ALERT_CA_FILE:-}" ] || return 0
	[ -n "${ALERT_CHANNELS_FILE:-}" ] || fail "ALERT_CA_FILE is set without ALERT_CHANNELS_FILE"
	[ -n "$(role_addr orchestra)" ] || fail "ALERT_CHANNELS_FILE is set, and no host has the orchestra role"
	python3 - "$ALERT_CHANNELS_FILE" <<'PY' || fail "ALERT_CHANNELS_FILE cannot be used (above)"
import ipaddress, json, os, re, sys
from urllib.parse import urlsplit

KEYS = {"webhook": {"type", "url"}, "slack": {"type", "url"},
        "pagerduty": {"type", "url", "routing_key", "severity"}, "email": {"type", "url", "to", "from"}}
NEEDS = {"pagerduty": "routing_key", "email": "to"}


def once(pairs):
    names = [k for k, _ in pairs]
    for name in names:
        if names.count(name) > 1:
            raise ValueError("%s is there twice" % name)
    return dict(pairs)


def problem(route):
    if isinstance(route, str):
        route = {"type": "webhook", "url": route}
    if not isinstance(route, dict) or not all(isinstance(v, str) for v in route.values()):
        return "must be an address, or an object of strings"
    kind = route.get("type")
    if kind not in KEYS:
        return "type must be one of " + ", ".join(sorted(KEYS))
    if set(route) - KEYS[kind]:
        return "%s takes no %s" % (kind, ", ".join(sorted(set(route) - KEYS[kind])))
    if kind in NEEDS and not route.get(NEEDS[kind], "").strip():
        return "%s needs %s" % (kind, NEEDS[kind])
    try:
        url = urlsplit(route.get("url", ""))
        host, _ = url.hostname, url.port
    except ValueError:
        return "url is not an address"
    if url.scheme != "https" or not host:
        return "url must be https://"
    if "@" in url.netloc:
        return "url must not carry a user or a password"
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        address = None
    if host == "localhost" or host.endswith(".localhost") or address and (
            address.is_loopback or address.is_unspecified or address.is_link_local):
        return "url names no other machine: Orchestra would be calling itself"


path = sys.argv[1]
try:
    if os.stat(path).st_mode & 0o077:
        sys.exit("error: %s can be read by others on this machine, and it may hold credentials: chmod 600 it" % path)
    with open(path, encoding="utf-8") as f:
        channels = json.load(f, object_pairs_hook=once)
except OSError as e:
    sys.exit("error: %s: %s" % (path, e.strerror))
except ValueError as e:
    # A JSON error's own text has a position in it and no value.
    sys.exit("error: %s is not JSON: %s" % (path, e))
if not isinstance(channels, dict) or not channels:
    sys.exit('error: %s must be an object of channels: {"ops": "https://..."}' % path)
bad = 0
for name, route in channels.items():
    why = problem(route) if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name) else "a channel's name is letters, digits, dots, hyphens and underscores"
    if why:
        bad = 1
        print("error: %s: channel %s: %s" % (path, name, why), file=sys.stderr)
sys.exit(bad)
PY
	[ -n "${ALERT_CA_FILE:-}" ] || return 0
	openssl x509 -in "$ALERT_CA_FILE" -noout 2>/dev/null || fail "ALERT_CA_FILE: $ALERT_CA_FILE is not a certificate in PEM"
	! grep -q 'PRIVATE KEY' "$ALERT_CA_FILE" || fail "ALERT_CA_FILE: $ALERT_CA_FILE has a private key in it; give the certificate alone"
}

# known_hosts_prime learns every host's key once, sequentially.
#
# Without it, the parallel phases race: several ssh processes append to
# known_hosts at the same time and the file loses entries, so a host that was
# verified a moment ago fails verification. Priming also means the parallel
# phases never have to write the file at all.
known_hosts_prime() {
	mkdir -p "$HOME/.ssh"
	touch "$HOME/.ssh/known_hosts"
	hosts_lines | while read -r name roles public private extras; do
		[ -n "${name:-}" ] || continue
		ssh-keygen -F "$public" >/dev/null 2>&1 && continue
		ssh-keyscan -T 10 -H "$public" 2>/dev/null >>"$HOME/.ssh/known_hosts" ||
			say "  could not learn $name's host key yet ($public)"
	done
}

# hosts_each <function>: call it with name, role, public, private, extras.
hosts_each() {
	fn=$1
	hosts_lines | while read -r name role public private extras; do
		[ -n "${name:-}" ] || continue
		# ONLY names the hosts this run touches, space separated. One agent
		# owns each box, and "harvest my box" with no way to say which box
		# means either harvesting all eleven or not harvesting at all.
		if [ -n "${ONLY:-}" ]; then
			skip=yes
			for want in $ONLY; do
				case $name in "$want" ) skip=no ;; esac
			done
			[ "$skip" = no ] || continue
		fi
		[ -n "$private" ] || fail "host $name has no private address"
		# ssh reads stdin, and the host list is on stdin: without this the
		# first host swallows the rest and the loop runs once.
		"$fn" "$name" "$role" "$public" "$private" "$extras" </dev/null
	done
}

# The address of the host with a given role. Roles that may repeat (source,
# standby) are never looked up this way, and check_inventory refuses a repeat
# of the ones that are, so "first" is also "only".
role_addr() {
	hosts_lines | awk -v want="$1" \
		'{ n = split($2, r, ","); for (i = 1; i <= n; i++) if (r[i] == want) { print $4; exit } }'
}
# The private address of the standby host belonging to a vault, if any.
standby_addr_of() {
	hosts_lines | awk -v want="STANDBY_OF=$1" \
		'$2 ~ /(^|,)standby(,|$)/ { for (i = 5; i <= NF; i++) if ($i == want) { print $4; exit } }'
}
# The names of the hosts with the agent role, on one line.
agent_names() { hosts_lines | awk '$2 ~ /(^|,)agent(,|$)/ { print $1 }' | paste -sd' ' -; }
# agent_pass_name <host>: the secrets.env name of an Agent's password on the bus.
agent_pass_name() { printf 'ORCHESTRA_AGENT_PASS_%s' "$(printf '%s' "$1" | tr 'a-z-' 'A-Z_')"; }
has_role() { case ",$1," in *",$2,"* ) return 0 ;; esac; return 1; }
primary_addr_of() { role_addr "$1"; }

# role_secret_names <host> <roles> <extras>: the secrets.env names a host with these
# roles is given, one per line, sorted. This is the whole of what each role's
# setup.sh reads from secrets.env:
#
#   keyring    the API token it serves, its pair's replication password
#   custody    the source systems' gateway credential, its replication password
#   standby    the replication password of the vault it follows, and no other
#   source     the keyring token and the gateway credential it presents, and
#              the object store's keys when the estate has a target
#   target     the object store's keys it serves
#   orchestra  the registry pull credentials, when the inventory gives them,
#              and the password of each Agent's role on the bus
#   agent      its own password on the bus
#
# push writes each host a secrets.env of exactly these, and verify checks it.
role_secret_names() {
	for r in $(printf '%s' "$2" | tr ',' ' '); do
		case $r in
			keyring ) printf '%s\n' ARTIO_KEYRING_API_TOKEN KEYRING_REPL_PASS ;;
			custody ) printf '%s\n' CUSTODY_SOURCE_CREDENTIAL CUSTODY_REPL_PASS ;;
			standby )
				case " $3 " in
					*" STANDBY_OF=keyring "* ) echo KEYRING_REPL_PASS ;;
					*" STANDBY_OF=custody "* ) echo CUSTODY_REPL_PASS ;;
				esac ;;
			source )
				printf '%s\n' ARTIO_KEYRING_API_TOKEN CUSTODY_SOURCE_CREDENTIAL
				[ -n "$(role_addr target)" ] && printf '%s\n' S3_ACCESS_KEY S3_SECRET_KEY ;;
			target ) printf '%s\n' S3_ACCESS_KEY S3_SECRET_KEY ;;
			orchestra )
				# Only those secrets.env actually has: the pull secret is optional.
				for k in GHCR_USERNAME GHCR_TOKEN; do
					grep -q "^$k=" "$STATE/secrets.env" 2>/dev/null && echo "$k"
				done
				for k in $(agent_names); do agent_pass_name "$k"; echo; done ;;
			agent ) agent_pass_name "$1"; echo ;;
		esac
	done | sort -u
}

# write_host_secrets: $STATE/<name>/secrets.env, the lines of the estate's
# secrets.env that this host's roles use. Rewritten on every init, so a host
# whose roles change gets the new set on its next push.
write_host_secrets() {
	name=$1 role=$2 public=$3 private=$4 extras=$5
	names=$(role_secret_names "$name" "$role" "$extras")
	{
		printf '# Written by estate.sh for %s (%s): only what its roles read.\n' "$name" "$role"
		for k in $names; do
			grep "^$k=" "$STATE/secrets.env" || fail "$STATE/secrets.env has no $k, which $name ($role) needs"
		done
	} >"$STATE/$name/secrets.env"
	chmod 600 "$STATE/$name/secrets.env"
}

# ---------------------------------------------------------------------- init

issue_host() {
	name=$1 role=$2 public=$3 private=$4 extras=$5
	d="$STATE/$name"
	mkdir -p "$d"
	cat >"$d/ext.cnf.new" <<EOF
basicConstraints = CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth, clientAuth
subjectAltName = DNS:$name.$ESTATE_NAME, DNS:localhost, IP:$private, IP:127.0.0.1
EOF
	# A host whose private address changed in the inventory keeps its old
	# certificate otherwise, and every peer refuses the new address. The
	# extensions file is the certificate's description, so a change in it is
	# what reissues one.
	if [ -r "$d/host.crt" ] && ! cmp -s "$d/ext.cnf.new" "$d/ext.cnf"; then
		say "$name: names or address changed; reissuing its certificate"
		rm -f "$d/host.crt"
	fi
	mv -f "$d/ext.cnf.new" "$d/ext.cnf"
	if [ ! -r "$d/host.crt" ]; then
		openssl req -newkey rsa:2048 -sha256 -nodes \
			-keyout "$d/host.key" -out "$d/host.csr" \
			-subj "/O=xogtatech/OU=$ESTATE_NAME/CN=$name.$ESTATE_NAME" >/dev/null 2>&1
		openssl x509 -req -in "$d/host.csr" -CA "$STATE/ca.pem" -CAkey "$STATE/ca.key" \
			-CAcreateserial -out "$d/host.crt" -days 365 -sha256 -extfile "$d/ext.cnf" >/dev/null 2>&1
		rm -f "$d/host.csr"
		say "$name ($role): certificate for $private"
	fi
	if [ "$TRANSPORT" = wireguard ] && { [ ! -s "$d/wg.key" ] || [ ! -s "$d/wg.pub" ]; }; then
		if command -v wg >/dev/null 2>&1; then
			wg genkey >"$d/wg.key"; wg pubkey <"$d/wg.key" >"$d/wg.pub"
		else
			# A WireGuard key pair is an X25519 pair in base64, so openssl can
			# make one and this machine needs no wireguard-tools.
			openssl genpkey -algorithm X25519 -out "$d/wg.pem" >/dev/null 2>&1
			openssl pkey -in "$d/wg.pem" -outform DER | tail -c 32 | openssl base64 >"$d/wg.key"
			openssl pkey -in "$d/wg.pem" -pubout -outform DER | tail -c 32 | openssl base64 >"$d/wg.pub"
			rm -f "$d/wg.pem"
		fi
		chmod 600 "$d/wg.key"
	fi
}

write_host_conf() {
	name=$1 role=$2 public=$3 private=$4 extras=$5
	d="$STATE/$name"
	{
		printf '# Written by estate.sh for %s (%s) of the %s estate.\n' "$name" "$role" "$ESTATE_NAME"
		printf 'ESTATE_NAME=%s\nTHIS_NAME=%s\nTHIS_ROLE=%s\nTHIS_BIND_IP=%s\n' "$ESTATE_NAME" "$name" "$role" "$private"
		printf 'TRANSPORT=%s\nPRIVATE_CIDR=%s\nMESH_PORT=%s\n' "$TRANSPORT" "$PRIVATE_CIDR" "$MESH_PORT"
		[ "$TRANSPORT" = wireguard ] && printf 'MESH_IF=%s\nMESH_PREFIX=%s\n' "${MESH_IF:-wg0}" "${MESH_PREFIX:-24}"
		# Where the other services are. A source host needs both vaults; a
		# vault needs to know whether its standby is elsewhere.
		kr=$(role_addr keyring); cu=$(role_addr custody); ra=$(role_addr orchestra)
		[ -n "$kr" ] && printf 'KEYRING_BIND_IP=%s\n' "$kr"
		[ -n "$cu" ] && printf 'CUSTODY_BIND_IP=%s\n' "$cu"
		[ -n "$ra" ] && printf 'ARTIO_ORCHESTRA_BIND_IP=%s\n' "$ra"
		has_role "$role" keyring && { sb=$(standby_addr_of keyring); [ -n "$sb" ] && printf 'KEYRING_STANDBY_IP=%s\n' "$sb"; }
		has_role "$role" custody && { sb=$(standby_addr_of custody); [ -n "$sb" ] && printf 'CUSTODY_STANDBY_IP=%s\n' "$sb"; }
		# How the custody host's Vault is unsealed after a restart (roles/
		# custody/setup.sh, "unseal"): local, from a key encrypted to the host,
		# or manual, by an operator with "sh estate.sh unseal".
		has_role "$role" custody && printf 'VAULT_UNSEAL=%s\n' "$VAULT_UNSEAL"
		# The KMS that keeps a vault's keys, if one does ("key custody" below).
		# key-custody moves them into it; this only says which.
		if [ "${KEY_CUSTODY:-files}" != files ]; then
			names="KEY_CUSTODY"
			has_role "$role" keyring && names="$names KMS_KEY_KEYRING KMS_KEY_KEYRING_RESTRICTED"
			has_role "$role" custody && names="$names KMS_KEY_CUSTODY_INDEX KMS_KEY_CUSTODY_DEK"
			if [ "$names" != KEY_CUSTODY ]; then
				for k in $names; do
					eval "v=\${$k:-}"
					[ -n "$v" ] || fail "KEY_CUSTODY=$KEY_CUSTODY needs $k in the inventory"
					printf '%s=%s\n' "$k" "$v"
				done
			fi
		fi
		if has_role "$role" standby; then
			of=$(printf '%s' "$extras" | tr ' ' '\n' | sed -n 's/^STANDBY_OF=//p')
			[ -n "$of" ] || fail "$name is a standby with no STANDBY_OF=..."
			printf 'STANDBY_OF=%s\nSTANDBY_PRIMARY_IP=%s\n' "$of" "$(primary_addr_of "$of")"
		fi
		tgt=$(role_addr target); [ -n "$tgt" ] && printf 'TARGET_BIND_IP=%s\n' "$tgt"
		# The workload identity the vaults' reveal routes accept (see
		# reveal_init): who issues it and the audience it names.
		if reveal_enabled; then
			printf 'REVEAL_ISSUER=%s\nREVEAL_AUDIENCE=%s\n' "$(reveal_issuer)" "$(reveal_audience)"
			if has_role "$role" custody; then
				for k in REVEAL_FETCH_MAX REVEAL_UPSTREAM_BATCH REVEAL_UPSTREAM_CONCURRENCY; do
					eval "v=\${$k:-}"
					[ -n "$v" ] && printf '%s=%s\n' "$k" "$v"
				done
			fi
		fi
		[ -n "${PARTITIONS:-}" ] && printf 'PARTITIONS=%s\n' "$PARTITIONS"
		[ -n "${PG_VERSION:-}" ] && printf 'PG_VERSION=%s\n' "$PG_VERSION"
		[ -n "${PG_DATA_ROOT:-}" ] && printf 'PG_DATA_ROOT=%s\n' "$PG_DATA_ROOT"
		[ -n "${SOURCE_WORK_DIR:-}" ] && printf 'SOURCE_WORK_DIR=%s\n' "$SOURCE_WORK_DIR"
		# Where a source host gets Kafka (roles/source/setup.sh, "kafka
		# tarball"): the operator's mirror, a tarball already on the hosts, a
		# release other than the default, its digest for an air-gapped host.
		if has_role "$role" source; then
			# And Db2's (the same role, "db2"): the licence, the image or a
			# docker save of it, and IBM's CLI driver.
			for k in APACHE_MIRROR KAFKA_TGZ KAFKA_VERSION KAFKA_SHA512 \
				DB2_LICENSE DB2_IMAGE DB2_IMAGE_TAR DB2_CLIDRIVER_TGZ DB2_CLIDRIVER_URL \
				DB2_CLIDRIVER_SHA256; do
				eval "v=\${$k:-}"
				[ -n "$v" ] && printf '%s=%s\n' "$k" "$v"
			done
		fi
		# Where the control host gets k3s, helm and Prometheus when not from
		# the pinned upstream releases (roles/orchestra/setup.sh): each URL
		# or version comes with the sha256 the download must match.
		if has_role "$role" orchestra; then
			printf "ORCHESTRA_AGENTS='%s'\n" "$(agent_names)"
			for k in K3S_BINARY_URL K3S_BINARY_SHA256 K3S_INSTALL_SCRIPT_URL K3S_INSTALL_SCRIPT_SHA256 \
				HELM_URL HELM_SHA256 PROMETHEUS_VERSION PROMETHEUS_SHA256; do
				eval "v=\${$k:-}"
				[ -n "$v" ] && printf '%s=%s\n' "$k" "$v"
			done
		fi
		# The Orchestra images' tag, when not the one the archives name
		# (roles/orchestra/setup.sh, roles/agent/setup.sh).
		if has_role "$role" orchestra || has_role "$role" agent; then
			[ -n "${ARTIO_ORCHESTRA_IMAGE_TAG:-}" ] && printf 'ARTIO_ORCHESTRA_IMAGE_TAG=%s\n' "$ARTIO_ORCHESTRA_IMAGE_TAG"
		fi
		# And the object store's (roles/target/setup.sh): a SeaweedFS release
		# other than the pinned one, with its sha256.
		if has_role "$role" target; then
			for k in SEAWEEDFS_VERSION SEAWEEDFS_SHA256; do
				eval "v=\${$k:-}"
				[ -n "$v" ] && printf '%s=%s\n' "$k" "$v"
			done
		fi
		# Anything after the private address that is not a role setting above
		# is passed through, so one host can differ without a new option here.
		for kv in $extras; do
			case $kv in STANDBY_OF=* ) ;; *=* ) printf '%s\n' "$kv" ;; esac
		done
	} >"$d/estate.conf"

	if [ "$TRANSPORT" = wireguard ]; then
		: >"$d/wg.peers"
		hosts_lines | while read -r pname _ ppublic pprivate _; do
			[ -n "${pname:-}" ] || continue
			[ "$pname" = "$name" ] && continue
			printf '%s %s/32 %s:%s\n' "$(cat "$STATE/$pname/wg.pub")" "$pprivate" "$ppublic" "$MESH_PORT"
		done >>"$d/wg.peers"
	fi
}

cmd_init() {
	load_inventory
	check_alerts
	mkdir -p "$STATE"; chmod 700 "$STATE"; umask 077

	step "certificate authority"
	if [ -r "$STATE/ca.pem" ]; then
		say "keeping the CA already in $STATE (delete it to start a new estate)"
	else
		openssl req -x509 -newkey rsa:4096 -sha256 -days 365 -nodes \
			-keyout "$STATE/ca.key" -out "$STATE/ca.pem" \
			-subj "/O=xogtatech/CN=$ESTATE_NAME estate CA" >/dev/null 2>&1
		say "issued the estate CA, valid for a year"
	fi

	step "host certificates and keys"
	hosts_each issue_host

	step "shared secrets"
	# The credentials two hosts must agree on. A replication password is here
	# because a standby on another host needs the same one its primary has, and
	# only this machine talks to both.
	if [ -r "$STATE/secrets.env" ]; then
		say "keeping the credentials already in $STATE/secrets.env"
	else
		{
			printf '# Credentials shared between hosts, generated once.\n'
			printf 'ARTIO_KEYRING_API_TOKEN=%s\n' "$(openssl rand -hex 32)"
			printf 'CUSTODY_SOURCE_CREDENTIAL=%s\n' "$(openssl rand -hex 24)"
			printf 'KEYRING_REPL_PASS=%s\n' "$(openssl rand -hex 24)"
			printf 'CUSTODY_REPL_PASS=%s\n' "$(openssl rand -hex 24)"
			# The object store's credentials: the target serves them, the
			# sources present them. Generated here so both ends agree.
			printf 'S3_ACCESS_KEY=%s\n' "$(openssl rand -hex 10)"
			printf 'S3_SECRET_KEY=%s\n' "$(openssl rand -hex 24)"
			[ -n "${GHCR_USERNAME:-}" ] && printf 'GHCR_USERNAME=%s\n' "$GHCR_USERNAME"
			[ -n "${GHCR_TOKEN:-}" ] && printf 'GHCR_TOKEN=%s\n' "$GHCR_TOKEN"
		} >"$STATE/secrets.env"
		chmod 600 "$STATE/secrets.env"
		say "issued the vault credentials and replication passwords"
	fi
	# An Agent can join an estate that has its credentials already.
	for a in $(agent_names); do
		k=$(agent_pass_name "$a")
		grep -q "^$k=" "$STATE/secrets.env" || printf '%s=%s\n' "$k" "$(openssl rand -hex 24)" >>"$STATE/secrets.env"
	done

	step "workload identity and reveal grants"
	reveal_init

	step "per-host configuration"
	hosts_each write_host_conf
	hosts_each write_host_secrets
	say "wrote estate.conf and a secrets.env of its roles' credentials for each host"

	step "scrape configuration"
	write_prometheus_config
	say "wrote $STATE/prometheus.yml"
}

# write_prometheus_config builds the scrape list from the inventory: every host
# has a node exporter, every database host an exporter of its own, and each
# service its admin listener. Generated rather than written by hand, because a
# target list kept apart from the estate it describes goes stale the first time
# a box moves.
write_prometheus_config() {
	{
		printf 'global:\n  scrape_interval: 15s\n  external_labels:\n    estate: %s\n\n' "$ESTATE_NAME"
		printf 'scrape_configs:\n'

		printf '  - job_name: node\n    static_configs:\n'
		hosts_lines | while read -r name roles public private extras; do
			[ -n "${name:-}" ] || continue
			printf '      - targets: ["%s:9100"]\n        labels: {host: "%s", roles: "%s"}\n' \
				"$private" "$name" "$roles"
		done

		printf '  - job_name: postgres\n    static_configs:\n'
		hosts_lines | while read -r name roles public private extras; do
			[ -n "${name:-}" ] || continue
			case $roles in
				*keyring* | *custody* | *standby* )
					printf '      - targets: ["%s:9187"]\n        labels: {host: "%s", roles: "%s"}\n' \
						"$private" "$name" "$roles" ;;
			esac
		done

		kr=$(role_addr keyring); cu=$(role_addr custody)
		if [ -n "$kr" ]; then
			printf '  - job_name: artio-keyringd\n    static_configs:\n'
			printf '      - targets: ["%s:18091"]\n' "$kr"
		fi
		if [ -n "$cu" ]; then
			# gateway, vaultsvc and tokenize, each on its own admin port.
			printf '  - job_name: custody\n    static_configs:\n'
			for pair in 9464:gateway 9465:vaultsvc 9466:tokenize; do
				printf '      - targets: ["%s:%s"]\n        labels: {service: "%s"}\n' \
					"$cu" "${pair%%:*}" "${pair#*:}"
			done
		fi
		tgt=$(role_addr target)
		if [ -n "$tgt" ]; then
			# seaweedfs exports on its own metrics port, in plain http on the
			# private network — the S3 endpoint itself is the TLS one.
			printf '  - job_name: objectstore\n    static_configs:\n'
			printf '      - targets: ["%s:9327"]\n' "$tgt"
		fi
	} >"$STATE/prometheus.yml"
	sync # the keys and certificates made here are the only ones
}

# ---------------------------------------------------------------------- push

push_host() {
	name=$1 roles=$2 public=$3 private=$4 extras=$5
	say "  $name ($roles) -> $public"
	ssh -o StrictHostKeyChecking=accept-new "$SSH_USER@$public" \
		"install -d -m 0755 /etc/xogta /etc/xogta/tls && install -d -m 0755 /opt/xogta/release" || fail "$name unreachable"
	scp -q -o StrictHostKeyChecking=accept-new \
		"$STATE/ca.pem" "$STATE/$name/host.crt" "$STATE/$name/host.key" \
		"$SSH_USER@$public:/etc/xogta/tls/"
	scp -q "$STATE/$name/estate.conf" "$SSH_USER@$public:/etc/xogta/estate.conf"
	# This host's credentials, not the estate's: replacing the file also takes
	# away whatever an earlier push (which sent every host everything) left.
	[ -r "$STATE/$name/secrets.env" ] || fail "no $STATE/$name/secrets.env; run: sh estate.sh init"
	scp -q "$STATE/$name/secrets.env" "$SSH_USER@$public:/etc/xogta/secrets.env"
	[ "$TRANSPORT" = wireguard ] && scp -q "$STATE/$name/wg.key" "$STATE/$name/wg.peers" \
		"$SSH_USER@$public:/etc/xogta/"
	true
	for role in $(printf '%s' "$roles" | tr ',' ' '); do
		archive="xogta-$role-$VERSION-linux-$ARCH.tar.gz"
		[ -r "$DIST/$VERSION/$archive" ] || fail "missing $DIST/$VERSION/$archive"
		scp -q "$DIST/$VERSION/$archive" "$SSH_USER@$public:/opt/xogta/release/"
	done
	scp -q "$DIST/$VERSION/SHA256SUMS" "$DIST/install.sh" "$SSH_USER@$public:/opt/xogta/release/"
	# The control host also carries the scrape configuration, which is written
	# from the inventory rather than by hand: a target list maintained
	# separately from the estate it describes is a target list that goes stale.
	[ -r "$STATE/prometheus.yml" ] && has_role "$roles" orchestra &&
		scp -q "$STATE/prometheus.yml" "$SSH_USER@$public:/etc/xogta/prometheus.yml"
	push_reveal "$name" "$roles" "$public"
	push_kms "$name" "$roles" "$public"
	push_alerts "$name" "$roles" "$public"
	# lib.sh's address_before_interface, for a host installed by a release
	# without it: this restarts nothing, and an install restarts the database.
	ssh "$SSH_USER@$public" "printf '# Written by the Artio estate installer: listen on the estate address before its interface is up.\nnet.ipv4.ip_nonlocal_bind = 1\n' \
		>/etc/sysctl.d/62-xogta-address.conf && sysctl -q -w net.ipv4.ip_nonlocal_bind=1" ||
		fail "$name: net.ipv4.ip_nonlocal_bind cannot be set; after a restart its services would miss the estate address"
	ssh "$SSH_USER@$public" "chmod 600 /etc/xogta/secrets.env /etc/xogta/tls/host.key; \
		[ -f /etc/xogta/wg.key ] && chmod 600 /etc/xogta/wg.key; sync"
}

# push_kms <name> <roles> <public>: each service's KMS identity, to the host that
# runs it. The custodian's and rotate's are never pushed: "key-custody move" lends
# them for as long as it runs.
push_kms() {
	[ "${KEY_CUSTODY:-files}" != files ] || return 0
	ids=""
	has_role "$2" keyring && ids="$ids keyring"
	has_role "$2" custody && ids="$ids custody-hmac custody-vault"
	for i in $ids; do
		[ -s "$KMS_DIR/$i/kms.env" ] || fail "no $KMS_DIR/$i/kms.env: the KMS identity of $i"
		send_dir "$KMS_DIR/$i" "$3" "/etc/xogta/kms.pushed/$i"
	done
}

# send_dir <directory> <public> <remote directory>: its files, over ssh's stdin,
# readable by root alone until a role gives them to a service.
send_dir() {
	COPYFILE_DISABLE=1 tar -C "$1" --exclude='._*' -cf - . | ssh "$SSH_USER@$2" "
		umask 077 && mkdir -p '$3' && tar -C '$3' --no-same-owner -xf - && chmod 0700 '$3' && find '$3' -type f -exec chmod 0400 {} +" ||
		fail "could not send $1"
}

# push_alerts <host> <roles> <public>: the alert channels, on the orchestra host
# and no other. An inventory that no longer names a file takes them away.
push_alerts() {
	has_role "$2" orchestra || return 0
	if [ -z "${ALERT_CHANNELS_FILE:-}" ]; then
		ssh "$SSH_USER@$3" "rm -rf /etc/xogta/alerts"
		return 0
	fi
	ssh "$SSH_USER@$3" "install -d -m 0700 /etc/xogta/alerts && rm -f /etc/xogta/alerts/ca.pem && umask 077 && cat >/etc/xogta/alerts/channels.json.new" <"$ALERT_CHANNELS_FILE" &&
		{ [ -z "${ALERT_CA_FILE:-}" ] || scp -q "$ALERT_CA_FILE" "$SSH_USER@$3:/etc/xogta/alerts/ca.pem"; } &&
		ssh "$SSH_USER@$3" "mv -f /etc/xogta/alerts/channels.json.new /etc/xogta/alerts/channels.json" ||
		fail "$1: could not push the alert channels"
}

cmd_push() {
	load_inventory
	check_alerts
	[ -d "$STATE" ] || fail "no $STATE; run: sh estate.sh init"
	[ -d "$DIST/$VERSION" ] ||
		fail "no release at $DIST/$VERSION; run: XOGTA_VERSION=$VERSION sh release/estate/package-estate.sh $DIST"
	step "host keys"
	known_hosts_prime

	step "push"
	hosts_each push_host
}

# ------------------------------------------------------------------- install

install_one() {
	name=$1 roles=$2 public=$3
	for role in $(printf '%s' "$roles" | tr ',' ' '); do
		archive="xogta-$role-$VERSION-linux-$ARCH.tar.gz"
		# The custody role needs what this machine keeps of its Vault — the
		# installer's AppRole and the unseal key — for the length of the
		# install and no longer. It goes over ssh's stdin into /run (memory,
		# gone at reboot), and the remote command removes it however the
		# install ends. Every other role gets nothing on stdin.
		opfile=/dev/null
		prelude=""
		if [ "$role" = custody ]; then
			[ -r "$STATE/$name/vault-operator.env" ] && opfile="$STATE/$name/vault-operator.env"
			prelude="install -d -m 0700 /run/xogta && (umask 077; cat >/run/xogta/vault-operator.env) &&"
		fi
		# The exit status is written to a file because it would otherwise be
		# lost to the pipe: sed's status is the pipeline's, so a role that
		# failed used to leave "estate.sh install" reporting success.
		{
			rc=0
			ssh -o StrictHostKeyChecking=accept-new "$SSH_USER@$public" \
				"$prelude sh /opt/xogta/release/install.sh --role $role \
				 --archive /opt/xogta/release/$archive \
				 --checksums /opt/xogta/release/SHA256SUMS; rc=\$?; \
				 rm -f /run/xogta/vault-operator.env; sync; exit \$rc" <"$opfile" 2>&1 || rc=$?
			echo "$rc" >"$STATE/.install-rc.$name.$role"
		} | sed "s/^/[$name $role] /"
		# Collected even when the install failed: a Vault initialised by a
		# run that then stopped has its only unseal key in the handoff.
		if [ "$role" = custody ]; then collect_vault_handoff "$name" "$public"; fi
	done
}

# collect_vault_handoff <name> <public>: what the custody role hands the
# operator (Vault's unseal key, and the installer AppRole it issued before
# revoking the root token) moved from the host's /run into
# $STATE/<name>/vault-operator.env, and removed from the host.
collect_vault_handoff() {
	h=/run/xogta/vault-handoff.env
	ssh "$SSH_USER@$public" "test -s $h" 2>/dev/null || return 0
	kept="$STATE/$1/vault-operator.env"
	if ! (
		umask 077
		ssh "$SSH_USER@$public" "cat $h" >"$kept.handoff" || exit 1
		# A key the handoff names replaces the one kept; the rest stay.
		{
			if [ -r "$kept" ]; then
				for k in $(sed -n 's/^\([A-Z_][A-Z0-9_]*\)=.*/\1/p' "$kept"); do
					grep -q "^$k=" "$kept.handoff" || grep "^$k=" "$kept"
				done
			fi
			cat "$kept.handoff"
		} >"$kept.new"
		grep -q '^VAULT_UNSEAL_KEY=' "$kept.new" && grep -q '^VAULT_INSTALLER_SECRET_ID=' "$kept.new"
	); then
		rm -f "$kept.handoff" "$kept.new"
		warn "$1: could not collect $h; it is still on the host. Copy it to $kept before the host restarts"
		return 0
	fi
	# On this machine's disk before the host's copy goes: there is no other.
	sync "$kept.new"
	mv -f "$kept.new" "$kept"
	rm -f "$kept.handoff"
	sync "$STATE/$1"
	ssh "$SSH_USER@$public" "rm -f $h" || true
	say "[$1 custody] Vault's unseal key and installer credential are in $kept."
	say "[$1 custody] Move a copy to your secure store: without the key nobody can unseal this vault."
}

# install_failed lists the host/role pairs whose install exited non-zero.
install_failed() {
	for f in "$STATE"/.install-rc.*; do
		[ -r "$f" ] || continue
		[ "$(cat "$f")" = 0 ] || printf ' %s' "${f#"$STATE"/.install-rc.}"
	done
}

# install_lines: hosts_lines narrowed to ONLY, when it is set. install walks
# the inventory by role rather than through hosts_each, and so used to ignore
# ONLY and reinstall every host.
install_lines() {
	if [ -z "${ONLY:-}" ]; then hosts_lines; return; fi
	hosts_lines | awk -v only=" $ONLY " 'index(only, " " $1 " ")'
}

# vault_data <public> <cluster>: what a host holds of a vault, by its files, so a
# database that is down counts: none, primary or standby. A clone of ours that was cut
# short is none (pg_unfinished in lib.sh). Nothing when the host does not say, or
# cannot: a cluster whose files are not there, one of another Postgres version than the
# estate's, or two of the name.
# shellcheck disable=SC2016 # expanded on the host
VAULT_DATA='
	command -v pg_lsclusters >/dev/null 2>&1 || { echo none; exit; }
	PG_VERSION=; [ ! -r /etc/xogta/estate.conf ] || . /etc/xogta/estate.conf
	list=$(pg_lsclusters -h | awk -v c="$1" "\$2 == c { print \$1, \$6 }")
	[ -n "$list" ] || { echo none; exit; }
	[ "$(printf "%s\n" "$list" | wc -l)" -eq 1 ] && [ "${list%% *}" = "${PG_VERSION:-17}" ] || exit 1
	d=${list#* }
	[ -d "$d" ] || exit 1
	if [ -e "/etc/xogta/cloning-$1" ]; then
		[ -e "$d/global/pg_control" ] || { echo none; exit; }
		theirs=$(for o in "$d"/base/*; do echo "${o##*/}"; done | awk "/^[0-9]+\$/ && \$1 >= 16384" | head -n 1)
		[ -n "$theirs" ] || { echo none; exit; }
	fi
	[ -e "$d/PG_VERSION" ] || exit 1
	if [ -e "$d/standby.signal" ]; then echo standby; else echo primary; fi
'
vault_data() {
	printf '%s' "$VAULT_DATA" | ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_USER@$1" "sh -s $2" 2>/dev/null
}

# vaults_in_place: ends an install that would put a vault's database at risk, before
# any host is touched. An install makes the vault host's cluster the primary and
# clones the standby from it, so it is for a pair that is that way round, for hosts
# that hold nothing yet, and for a vault host that says its database is on the other
# one: after a failover, or a restore. Those go in $following: there the vault host's
# cluster is the standby, and it is the other side that waits for it.
vaults_in_place() {
	following=""
	for v in keyring custody; do
		[ -n "$(role_addr "$v")" ] || continue
		promote_sides "$v"
		[ -n "$(install_lines | awk -v a="$A_NAME" -v b="$B_NAME" '$1 == a || $1 == b')" ] || continue
		a=$(vault_data "$A_PUB" "$A_CL") || a=""
		b=$(vault_data "$B_PUB" "$B_CL") || b=""
		there=$(ssh "$SSH_USER@$A_PUB" "sed -n 's#.*@\([^/@]*\)/.*#\1#p' ${DSN_FILES%% *} 2>/dev/null" </dev/null 2>/dev/null) || there=""
		[ "$B_PUB" = "$A_PUB" ] || [ "$there" != "$B_IP:$B_PORT" ] || there=B
		case ${a:-unknown}/${b:-unknown} in
			none/none )
				kept=$(find "$STATE/$A_NAME" -maxdepth 1 -name "copy-$v*" 2>/dev/null | sort | tail -n 1)
				[ -z "$kept" ] ||
					fail "$v: $A_NAME holds no vault, and $kept is of one it had. Nothing has been installed. If that vault is to come back, its database has to: bring $B_NAME back, or see docs/ESTATE.md. For a new vault, move every $STATE/$A_NAME/copy-$v* away" ;;
			primary/none | primary/standby ) ;;
			standby/primary | none/primary )
				if [ "$there" = B ]; then following="$following $v"
				elif [ "$a" = none ]; then
					fail "$v: $A_NAME holds no vault and $B_NAME is the primary of one. Nothing has been installed: an install would put an empty vault in its place. Run estate.sh restore $v, and then this again"
				else
					fail "$v: $B_NAME is the primary, and the vault on $A_NAME uses ${there:-no database}. Nothing has been installed. Run estate.sh promote $v first"
				fi ;;
			*unknown* ) fail "$v: $([ -n "$a" ] && echo "$B_NAME" || echo "$A_NAME") does not say what it holds of the vault. Nothing has been installed: it may hold the vault's primary. Bring it up, with its disks mounted and one cluster of that name, or leave $A_NAME and $B_NAME out with ONLY" ;;
			none/standby ) fail "$v: $A_NAME holds no vault and $B_NAME is the standby of one. Nothing has been installed: an install would put an empty vault in its place. Run estate.sh promote $v --old-primary-is-down=powered-off, then estate.sh restore $v, and then this again" ;;
			* ) fail "$v: $A_NAME holds a $a and $B_NAME a $b. Nothing has been installed. Run estate.sh promote $v, or rejoin, first" ;;
		esac
	done
}

cmd_install() {
	load_inventory
	known_hosts_prime
	vaults_in_place
	rm -f "$STATE"/.install-rc.*

	# A vault primary waits for its standby to attach, and the standby waits
	# for the primary to be listening. They are installed together, in the
	# background, and both are given the time to find each other. A host that
	# also carries orchestra gets that role later, once its database is up.
	#
	# The wait is inside the pipeline, in the same subshell as the jobs. The
	# loop on the right of a pipe runs in a subshell, so jobs it starts are
	# not children of this shell and "wait <pid>" out here returns at once:
	# the target, orchestra and source installs used to start while the vaults
	# were still coming up, and with six sources that is six installs failing
	# their vault reachability check.
	step "vaults and their standbys"
	for v in $following; do
		(
			promote_sides "$v"
			# A host being installed from nothing takes a while to attach.
			for _ in 1 2 3 4; do
				promote_on "$B_PUB" ACT=sync CL="$B_CL" PORT="$B_PORT" >"$STATE/.install-sync.$v" 2>&1 && break
			done
		) &
	done
	install_lines | awk '$2 ~ /(^|,)(keyring|custody|standby)(,|$)/' | {
		while read -r name roles public private extras; do
			[ -n "${name:-}" ] || continue
			vault_roles=$(printf '%s' "$roles" | tr ',' '\n' |
				grep -E '^(keyring|custody|standby)$' | paste -sd, -)
			install_one "$name" "$vault_roles" "$public" </dev/null &
		done
		wait
	}

	[ -z "$following" ] || wait
	for v in $following; do
		promote_sides "$v"
		sed "s/^/[$B_NAME] /" "$STATE/.install-sync.$v"; rm -f "$STATE/.install-sync.$v"
	done
	# What each vault host would need back if it were lost, kept with the estate's
	# state. Not a reason to fail an install.
	for v in keyring custody; do
		[ -n "$(install_lines | awk -v r="$v" '{ n = split($2, a, ","); for (i = 1; i <= n; i++) if (a[i] == r) print $1 }')" ] || continue
		promote_sides "$v"
		[ "$(cat "$STATE/.install-rc.$A_NAME.$v" 2>/dev/null)" = 0 ] || continue
		(keep_copy) || warn "$v: no copy was kept"
	done

	step "target"
	install_lines | awk '$2 ~ /(^|,)target(,|$)/' |
		while read -r name roles public private extras; do
			[ -n "${name:-}" ] || continue
			install_one "$name" target "$public" </dev/null
		done

	step "control plane"
	install_lines | awk '$2 ~ /(^|,)orchestra(,|$)/' |
		while read -r name roles public private extras; do
			[ -n "${name:-}" ] || continue
			install_one "$name" orchestra "$public" </dev/null
		done

	# The source hosts check both vaults at the end of their own install, so
	# they go last. They are independent of each other and run together.
	step "source systems"
	install_lines | awk '$2 ~ /(^|,)source(,|$)/' | {
		while read -r name roles public private extras; do
			[ -n "${name:-}" ] || continue
			install_one "$name" source "$public" </dev/null &
		done
		wait
	}

	# An Agent reads what the source role on its host wrote, and connects to
	# the Master, so it comes after both.
	if [ -n "$(agent_names)" ]; then
		step "agents"
		install_lines | awk '$2 ~ /(^|,)agent(,|$)/' | {
			while read -r name roles public private extras; do
				[ -n "${name:-}" ] || continue
				install_one "$name" agent "$public" </dev/null &
			done
			wait
		}
	fi
	rm -f "$STATE/.install.pids"
	failed=$(install_failed)
	rm -f "$STATE"/.install-rc.*
	if [ -z "$failed" ] && [ -n "$(install_lines | awk '$2 ~ /(^|,)(agent|orchestra)(,|$)/')" ]; then register_agents; fi
	[ -z "$failed" ] || fail "install failed on:$failed (host.role; see the output above)"
	say "every role installed"
}

# -------------------------------------------------------------------- agents
#
# An Agent runs its source host's jobs for the one Master. Each is a project
# of its own in Orchestra, an environment and an Agent, all three under the
# host's name: the bus names what a host may read by its project, so one host
# never sees another's jobs.
#
# With Agents in the estate, whoever can call the Master's API decides what
# runs on the source hosts, so the API answers the orchestra host alone. "api"
# makes a call from there: the operator's ssh key is what lets them.

role_public() { hosts_lines | awk -v want="$1" '{ n = split($2, r, ","); for (i = 1; i <= n; i++) if (r[i] == want) { print $3; exit } }'; }
agent_public() { hosts_lines | awk -v want="$1" '$1 == want && $2 ~ /(^|,)agent(,|$)/ { print $3 }'; }

# orchestra_api <method> <path> [json]: the answer on stdout; not 2xx is a
# failure, with the answer still printed. The body goes over ssh's stdin.
orchestra_api() {
	case $2 in
		*[!A-Za-z0-9/_.?=\&%:-]* | [!/]* ) fail "api: '$2' is not a path" ;;
	esac
	oa_project=$(printf '%s' "$2" | sed -n 's|^/projects/\([^/?]*\).*|\1|p')
	# shellcheck disable=SC2029 # every value is expanded here on purpose, into the command for the operator's own orchestra host
	printf '%s' "${3:-}" | ssh -o ConnectTimeout=10 "$SSH_USER@$(role_public orchestra)" "curl -sS --fail-with-body --max-time 60 -X '$1' \
		--cacert /etc/xogta/tls/ca.pem --cert /etc/xogta/tls/host.crt --key /etc/xogta/tls/host.key \
		-H 'X-Artio-Orchestra-Project-ID: $oa_project' -H 'X-Artio-Orchestra-Operator-ID: $(operator_id)' \
		-H 'X-Artio-Orchestra-Operator-Roles: ${ARTIO_ORCHESTRA_ADMIN_ROLE:-artio-orchestra-admins}' \
		-H 'Content-Type: application/json' ${3:+--data-binary @-} \
		'https://$(role_addr orchestra):${ARTIO_ORCHESTRA_API_TLS_PORT:-30443}$2'"
}
# Who the Master's audit log and a job's evidence name: OPERATOR, or this login.
operator_id() { printf '%s' "${OPERATOR:-$(id -un)}" | tr -cd 'A-Za-z0-9@._-'; }

# register_agents: collect the public key each Agent's host made, give them to
# the Master to verify evidence with, and register each host as a place jobs
# run. The keys come over ssh from the hosts themselves and are kept here
# ($STATE/<host>/agent.pub.pem): that copy is the one to check an exported
# bundle with. A host that is down keeps the key collected before.
register_agents() {
	[ -n "$(agent_names)" ] || return 0
	step "agents and the Master"
	ra_orch="$SSH_USER@$(role_public orchestra)"
	set --
	for a in $(agent_names); do
		pub="$STATE/$a/agent.pub.pem"
		if ssh -o ConnectTimeout=10 "$SSH_USER@$(agent_public "$a")" "cat /etc/xogta/agent/signing-key.pub.pem" >"$pub.new" 2>/dev/null </dev/null &&
			openssl pkey -pubin -in "$pub.new" -noout 2>/dev/null; then
			[ ! -s "$pub" ] || cmp -s "$pub" "$pub.new" || warn "$a signs with a new key; the last is kept as $pub.old"
			[ ! -s "$pub" ] || cmp -s "$pub" "$pub.new" || mv -f "$pub" "$pub.old"
			mv -f "$pub.new" "$pub"
		else
			rm -f "$pub.new"
			if [ ! -s "$pub" ]; then warn "$a has no signing key yet; install its agent role, then run install again"; continue; fi
			warn "$a cannot be asked for its public key; using the one collected before"
		fi
		set -- "$@" "$a"
	done
	[ $# -gt 0 ] || return 0
	for a in "$@"; do printf 'agent %s\n' "$a"; cat "$STATE/$a/agent.pub.pem"; done |
		ssh "$ra_orch" 'd=/etc/xogta/agent-keys; rm -rf "$d"; install -d -m 0755 "$d"
			awk -v d="$d" "\$1 == \"agent\" { f = d \"/\" \$2 \".pem\"; next } { print >f }"
			sh /opt/xogta/orchestra/current/role/agent-keys.sh' || fail "the Master did not take the Agents' keys"
	for a in "$@"; do
		if orchestra_api GET "/projects/$a/environments/$a" >/dev/null 2>&1; then continue; fi
		orchestra_api POST "/projects/$a/environments" "$(printf '{"environment_id":"%s","name":"Source host %s","kind":"K8S_CLUSTER","region":"%s","runtime_identity_ref":"spiffe://%s/source/%s","serving_agents":["%s"]}' \
			"$a" "$a" "$ESTATE_NAME" "$ESTATE_NAME" "$a" "$a")" >/dev/null || fail "could not register $a with the Master"
		say "registered $a: jobs in project $a run on that host"
	done
}

cmd_api() {
	[ $# -ge 2 ] || fail "usage: sh estate.sh api <method> <path> [json file]"
	load_inventory
	if [ $# -gt 2 ]; then ca_body=$(cat "$3") || fail "cannot read $3"; fi
	orchestra_api "$1" "$2" "${ca_body:-}"
	echo
}

# cmd_job <host> <contract.yaml> [cron]: put the contract on the host, where
# only root can change it, and register the job that runs it. Run again after
# editing the contract; the job is updated and its schedule kept.
cmd_job() {
	{ [ $# -ge 2 ] && [ $# -le 3 ]; } || fail 'usage: sh estate.sh job <host> <contract.yaml> ["<cron, UTC>"]'
	load_inventory
	cj_pub=$(agent_public "$1")
	[ -n "$cj_pub" ] || fail "$1 is not a host with the agent role"
	[ -r "$2" ] || fail "cannot read $2"
	case ${3:-} in *[!A-Za-z0-9\ ,*/-]* ) fail "'$3' is not a cron line" ;; esac
	cj_name=$(sed -n "s/^name:[ \"']*\([a-z0-9][a-z0-9._-]*\)[ \"']*\$/\1/p" "$2" | sed -n 1p)
	[ -n "$cj_name" ] || fail "$2 has no name: of lower-case letters, digits, dots, hyphens and underscores"
	cj_path=/projects/$1/jobs/$cj_name
	cj_now=$(orchestra_api GET "$cj_path/registration") || fail "the Master did not say what it has registered as $cj_name"
	ssh "$SSH_USER@$cj_pub" "cat >'/etc/xogta/contracts/$cj_name.yaml'" <"$2" || fail "$1: could not put $2 on the host"
	cj_new=$(printf '%s' "$cj_now" | ssh "$SSH_USER@$cj_pub" "sh /opt/xogta/agent/current/role/job.sh '$cj_name' '$(operator_id)' '${3:-}'") ||
		fail "$1 cannot run $2 (see above); nothing was registered"
	cj_set=$(printf '%s\n' "$cj_new" | sed -n 1p)
	cj_id=$(printf '%s' "$cj_set" | sed -n 's/^{"dataset_id": "\([^"]*\)".*/\1/p')
	if ! orchestra_api GET "/projects/$1/datasets/$cj_id" >/dev/null 2>&1; then
		cj_said=$(orchestra_api POST "/projects/$1/datasets" "$cj_set") || fail "the Master refused the dataset $cj_id: $cj_said"
		say "dataset $cj_id registered, owned by $(operator_id)"
	fi
	cj_said=$(orchestra_api PUT "$cj_path/registration" "$(printf '%s\n' "$cj_new" | sed 1d)") || fail "the Master refused the job: $cj_said"
	say "job $cj_name registered for $1. Run it now with:  sh estate.sh api POST $cj_path/runs"
}

# orchestra_jobs channels|pause|resume <project> ...: what "verify", "pause" and
# "resume" ask of the Master, in one script sent to the orchestra host, where
# its API answers.
orchestra_jobs() {
	oj_what=$1; shift
	# shellcheck disable=SC2029 # every value is expanded here on purpose, into the command for the operator's own orchestra host
	ssh -o ConnectTimeout=10 "$SSH_USER@$(role_public orchestra)" "python3 - '$oj_what' 'https://$(role_addr orchestra):${ARTIO_ORCHESTRA_API_TLS_PORT:-30443}' \
		'${ARTIO_ORCHESTRA_NS:-artio-orchestra}' '$(operator_id)' '${ARTIO_ORCHESTRA_ADMIN_ROLE:-artio-orchestra-admins}' $*" <<'PY'
import base64, json, os, ssl, subprocess, sys, urllib.error, urllib.request
from urllib.parse import quote, urlsplit

what, master, namespace, operator, role, *projects = sys.argv[1:]
tls = ssl.create_default_context(cafile="/etc/xogta/tls/ca.pem")
# The chain, the name and the dates are verified. Python 3.13 also refuses a
# certificate with no key identifier, which the estate's do not carry.
tls.verify_flags &= ~ssl.VERIFY_X509_STRICT
tls.load_cert_chain("/etc/xogta/tls/host.crt", "/etc/xogta/tls/host.key")
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPSHandler(context=tls))
# The jobs that pause turned off, as [project, job]. It is on this host, beside
# the Master, so any operator can resume.
PAUSED = "/etc/xogta/paused-jobs.json"


def call(method, project, path, body=None):
    request = urllib.request.Request(
        master + "/projects/" + quote(project, safe="") + path, method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={"Content-Type": "application/json", "X-Artio-Orchestra-Project-ID": project,
                 "X-Artio-Orchestra-Operator-ID": operator, "X-Artio-Orchestra-Operator-Roles": role})
    with opener.open(request, timeout=60) as answer:
        return json.load(answer)


def recorded():
    try:
        with open(PAUSED, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return []


def record(jobs):
    if not jobs:
        if os.path.exists(PAUSED):
            os.unlink(PAUSED)
        return
    with open(PAUSED + ".new", "w", encoding="utf-8") as f:
        json.dump(jobs, f)
        f.flush()
        os.fsync(f.fileno())
    os.replace(PAUSED + ".new", PAUSED)


def switch(project, name, on):
    """Turn one job on or off: its enabled flag and nothing else, at the version
    read, so a change somebody makes meanwhile is not written over. Its schedule
    is not sent, so it cannot change. False when there is no such job."""
    path = "/jobs/" + quote(name, safe="")
    for attempt in range(5):
        try:
            job = call("GET", project, path)
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return False
            raise
        if job["enabled"] == on:
            return True
        version = job.pop("version")
        job.pop("project_id")
        job["enabled"] = on
        try:
            call("PUT", project, path + "?expected_version=%d" % version, job)
            return True
        except urllib.error.HTTPError as error:
            if error.code != 409 or attempt == 4:
                raise


def pause():
    done = recorded()
    for project in projects:
        for job in call("GET", project, "/jobs"):
            if job["enabled"]:
                # Written down first: a job is never off with nobody knowing.
                entry = [project, job["job_id"]]
                if entry not in done:
                    done.append(entry)
                    record(done)
                switch(project, job["job_id"], False)
    held = [entry for entry in done if entry[0] in projects]
    print("paused: %d job(s)%s" % (len(held), "".join("\n  %s %s" % tuple(entry) for entry in held)))
    busy = [(project, run["job_id"], run["run_id"]) for project in projects
            for run in call("GET", project, "/runs?limit=1000") if run["status"] == "RUNNING"]
    for project, job, run in busy:
        print("still running: %s %s (%s)" % (project, job, run))
    if busy:
        print("run pause again until none is")


def resume():
    left = recorded()
    mine = [entry for entry in left if entry[0] in projects]
    for entry in mine:
        there = switch(entry[0], entry[1], True)
        print("resumed: %s %s" % tuple(entry) if there else "gone since: %s %s" % tuple(entry))
        left.remove(entry)
        record(left)
    if not mine:
        print("nothing is paused")


def channels():
    secret = json.loads(subprocess.run(
        ["k3s", "kubectl", "-n", namespace, "get", "secret", "artio-orchestra-notification-webhooks", "-o", "json"],
        check=True, stdout=subprocess.PIPE).stdout)["data"]["webhooks.json"]
    real, placeholder = [], []
    for name, route in json.loads(base64.b64decode(secret)).items():
        url = route if isinstance(route, str) else route["url"]
        (placeholder if urlsplit(url).hostname == "127.0.0.1" else real).append(name)
    print("  alert channels: " + (" ".join(sorted(real)) or "none configured (ALERT_CHANNELS_FILE); alerts stay in Orchestra"))
    bad = False
    for project in projects:
        named = [(job["job_id"], channel, "its recovery policy") for job in call("GET", project, "/jobs")
                 for channel in job["recovery_policy"]["escalation_channels"]]
        for schedule in call("GET", project, "/schedules"):
            named += [(schedule["job_id"], action["parameters"].get("channel", ""), "an action")
                      for action in schedule["actions"] if action["action_type"] == "NOTIFY"]
            if schedule.get("must_complete_by"):
                named.append((schedule["job_id"], "sla", "its deadline"))
        for job, channel, by in sorted(set(named)):
            if channel not in real:
                bad = True
                print("  FAIL %s %s: %s names the channel %s, which %s: its alerts reach nobody" % (
                    project, job, by, channel, "is a placeholder" if channel in placeholder else "does not exist"))
    sys.exit(3 if bad else 0)


try:
    {"pause": pause, "resume": resume, "channels": channels}[what]()
except (OSError, subprocess.CalledProcessError) as error:
    detail = ""
    if isinstance(error, urllib.error.HTTPError):
        detail = ": " + error.read(500).decode("utf-8", "replace")
    sys.exit("error: the Master did not answer as expected: %s%s" % (error, detail))
PY
}

# cmd_pause pause|resume: turn off every job of the estate's Agents that is on,
# and turn those same jobs on again. It is the job's enabled flag in the
# Master: no schedule is touched, no Agent's host is asked, and a job that was
# off already stays off through both. Either can be run again after it stopped
# part-way. ONLY limits it to some hosts' jobs.
cmd_pause() {
	load_inventory
	cp_names=""
	for a in $(agent_names); do
		if [ -n "${ONLY:-}" ]; then case " $ONLY " in *" $a "* ) ;; * ) continue ;; esac; fi
		cp_names="$cp_names $a"
	done
	[ -n "$cp_names" ] || fail "$1: no host here has the agent role"
	# shellcheck disable=SC2086 # host names, one argument each
	orchestra_jobs "$1" $cp_names || fail "$1 did not finish; run it again"
}

# cmd_signed_bundle <host> <run id>: artio-orchestra's own export, run where
# the Master's database is. Check the file offline with
#   artio-orchestra signed-bundle verify <file> --public-key $STATE/<host>/agent.pub.pem
cmd_signed_bundle() {
	[ $# -eq 2 ] || fail "usage: sh estate.sh signed-bundle <host> <run id> > run.signed-bundle.json"
	load_inventory
	case $1$2 in *[!A-Za-z0-9._:-]* ) fail "signed-bundle: '$1' or '$2' is not a host or a run id" ;; esac
	# shellcheck disable=SC2029 # the host and the run id, checked above, are expanded here on purpose
	ssh "$SSH_USER@$(role_public orchestra)" "k3s kubectl -n ${ARTIO_ORCHESTRA_NS:-artio-orchestra} exec deploy/artio-orchestra-master-outcome-consumer -- \
		artio-orchestra signed-bundle export --project-id '$1' --run-id '$2'" </dev/null
}

# ------------------------------------------------------------------- harvest
#
# These boxes are leased. At the end of the session they are returned and
# everything on them is gone, so anything that might answer a question later
# has to be on this machine before then — and harvesting only at the end is a
# plan that fails the moment a box dies at hour seven.
#
# So it is incremental and repeatable: each run takes what is new since the
# last one, and "sh estate.sh harvest" can be run as often as you like. The
# final one before teardown is the same command.
#
# What it never takes: keys, passwords, tokens. Environment files are copied
# with their values replaced, so the shape of the configuration survives and
# the secrets do not leave the host that generated them.

RESULTS=${ESTATE_RESULTS:-./estate-results}

harvest_host() {
	name=$1 roles=$2 public=$3 private=$4 extras=$5
	dest="$RESULTS/$name"
	mkdir -p "$dest/logs" "$dest/facts" "$dest/config" "$dest/runs"

	# Journald since the last harvest, by cursor, so nothing is copied twice
	# and nothing in between is missed.
	# A cursor is single-quoted for the remote shell because it contains
	# semicolons: s=...;i=...;b=...;m=...;t=...;x=... . Unquoted, the remote
	# shell reads them as command separators, journalctl runs with a truncated
	# cursor, fails into /dev/null, and the empty file is deleted below — so
	# every harvest after the first silently collected nothing and never
	# advanced the cursor. Nine harvests over seven hours kept only the first
	# increment; 5.5 hours of logs existed nowhere but on hosts about to be
	# returned. Cursors are hex, '=' and ';' only, so single quotes are safe.
	cursor=""
	if [ -r "$dest/.journal-cursor" ]; then
		cursor="--after-cursor='$(cat "$dest/.journal-cursor")'"
	fi
	stamp=$(date -u +%Y%m%dT%H%M%SZ)
	ssh -o StrictHostKeyChecking=accept-new "$SSH_USER@$public" \
		"journalctl --no-pager -o short-iso --show-cursor $cursor" \
		>"$dest/logs/journal-$stamp.log" 2>"$dest/logs/journal-$stamp.err" || true
	# A harvest that collected nothing must say so rather than look like a
	# quiet success: the error text is what would have caught the bug above.
	if [ -s "$dest/logs/journal-$stamp.err" ]; then
		warn "$name: journalctl said: $(head -1 "$dest/logs/journal-$stamp.err")"
	else
		rm -f "$dest/logs/journal-$stamp.err"
	fi
	# The last line of --show-cursor output is the cursor itself.
	if tail -1 "$dest/logs/journal-$stamp.log" | grep -q '^-- cursor:'; then
		tail -1 "$dest/logs/journal-$stamp.log" | sed 's/^-- cursor: //' >"$dest/.journal-cursor"
		sed -i.bak '$d' "$dest/logs/journal-$stamp.log" && rm -f "$dest/logs/journal-$stamp.log.bak"
	fi
	[ -s "$dest/logs/journal-$stamp.log" ] || rm -f "$dest/logs/journal-$stamp.log"

	# Everything else in one remote tar: facts that describe the machine, the
	# configuration as installed (redacted), Postgres's own logs, and whatever
	# the runs have written so far.
	ssh "$SSH_USER@$public" '
		set -u
		t=$(mktemp -d)
		{
			echo "== uname"; uname -a
			echo "== lscpu"; lscpu
			echo "== memory"; free -h; cat /proc/meminfo | head -20
			echo "== numa"; numactl --hardware 2>/dev/null || true
			echo "== disks"; lsblk; df -h; cat /proc/mounts | grep -v cgroup
			echo "== network"; ip -brief addr; ip route
			echo "== firewall"; nft list ruleset 2>/dev/null || true
			echo "== wireguard"; wg show 2>/dev/null || true
			echo "== packages"; dpkg -l | awk "/^ii/ {print \$2, \$3}"
			echo "== units"; systemctl list-units --no-legend --no-pager | sed "s/^ *//"
			echo "== sysctl"; sysctl -a 2>/dev/null | grep -E "^(vm|net.core|net.ipv4.tcp)\." 
			echo "== thp"; cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null
			echo "== versions"
			# Compiled programs only. Every file here used to be run with
			# -version, and /usr/local/bin also holds scripts that ignore
			# their arguments: k3s-uninstall.sh took "-version" as a request
			# and removed the control plane during a harvest.
			for b in /usr/local/bin/*; do
				[ -f "$b" ] && [ -x "$b" ] || continue
				[ "$(od -An -tx1 -N4 "$b" 2>/dev/null | tr -d " \n")" = 7f454c46 ] || continue
				printf "%s: " "$b"; ("$b" -version 2>/dev/null || "$b" --version 2>/dev/null || echo "(no version flag)") | head -2
			done
		} >"$t/facts.txt" 2>&1
		mkdir -p "$t/config" "$t/pglogs" "$t/runs" "$t/pgstats"
		# Configuration as installed, with every value of every secret removed.
		for f in /etc/xogta/*.conf /etc/xogta/*.yml /etc/xogta/*.yaml /etc/xogta/*.properties /etc/xogta/*.json; do
			[ -r "$f" ] && cp "$f" "$t/config/" 2>/dev/null
		done
		for f in /etc/xogta/*.env; do
			[ -r "$f" ] && sed "s/=.*/=<redacted>/" "$f" >"$t/config/$(basename "$f").redacted" 2>/dev/null
		done
		cp /etc/systemd/system/xogta-*.service "$t/config/" 2>/dev/null
		cp /etc/vault.d/vault.hcl "$t/config/" 2>/dev/null
		for d in /etc/postgresql/*/*/; do
			[ -d "$d" ] && mkdir -p "$t/config/pg/$(basename $(dirname $d))-$(basename $d)" &&
				cp "$d"postgresql.conf "$d"pg_hba.conf "$t/config/pg/$(basename $(dirname $d))-$(basename $d)/" 2>/dev/null
			[ -d "$d/conf.d" ] && cp "$d"conf.d/*.conf "$t/config/pg/$(basename $(dirname $d))-$(basename $d)/" 2>/dev/null
		done
		# Postgres logs and the statistics that explain a run.
		for d in /srv/pg/postgresql/*/*/log /var/lib/postgresql/*/*/log; do
			[ -d "$d" ] && cp -r "$d" "$t/pglogs/$(echo "$d" | tr / _)" 2>/dev/null
		done
		for c in $(pg_lsclusters -h 2>/dev/null | awk "{print \$1, \$2, \$3}" | tr " " ":"); do
			v=${c%%:*}; rest=${c#*:}; cl=${rest%%:*}; port=${rest##*:}
			su postgres -c "psql -p $port -d postgres -qAtc \"SELECT name||chr(9)||setting FROM pg_settings\"" >"$t/pgstats/$cl-settings.tsv" 2>/dev/null
			su postgres -c "psql -p $port -d postgres -qAtc \"SELECT * FROM pg_stat_replication\"" >"$t/pgstats/$cl-replication.tsv" 2>/dev/null
			for db in keyring tokenization cards; do
				su postgres -c "psql -p $port -d $db -qAtc \"SELECT relname||chr(9)||n_live_tup||chr(9)||pg_total_relation_size(relid) FROM pg_stat_user_tables\"" >"$t/pgstats/$cl-$db-tables.tsv" 2>/dev/null
				su postgres -c "psql -p $port -d $db -qAtc \"SELECT calls||chr(9)||total_exec_time||chr(9)||rows||chr(9)||left(query, 200) FROM pg_stat_statements ORDER BY total_exec_time DESC LIMIT 200\"" >"$t/pgstats/$cl-$db-statements.tsv" 2>/dev/null
			done
		done
		# Whatever the runs wrote: manifests, timings, stage output.
		[ -d /srv/xogta/results ] && cp -r /srv/xogta/results/. "$t/runs/" 2>/dev/null
		[ -d /srv/target/results ] && cp -r /srv/target/results/. "$t/runs/" 2>/dev/null
		tar czf /tmp/harvest.tgz -C "$t" . 2>/dev/null
		rm -rf "$t"
	' 2>/dev/null || true
	scp -q "$SSH_USER@$public:/tmp/harvest.tgz" "$dest/harvest-$stamp.tgz" 2>/dev/null &&
		tar xzf "$dest/harvest-$stamp.tgz" -C "$dest" 2>/dev/null &&
		rm -f "$dest/harvest-$stamp.tgz"
	ssh "$SSH_USER@$public" "rm -f /tmp/harvest.tgz" 2>/dev/null || true

	# The control host also carries the metric series themselves. A snapshot is
	# consistent and small; scraping the API for every series would not be.
	if has_role "$roles" orchestra; then
		snap=$(ssh "$SSH_USER@$public" \
			"curl -s -XPOST http://$private:9090/api/v1/admin/tsdb/snapshot 2>/dev/null | sed -n 's/.*\"name\":\"\([^\"]*\)\".*/\1/p'" 2>/dev/null || true)
		if [ -n "$snap" ]; then
			ssh "$SSH_USER@$public" "tar czf /tmp/prom-snap.tgz -C /var/lib/prometheus/snapshots $snap 2>/dev/null || tar czf /tmp/prom-snap.tgz -C /var/lib/prometheus/metrics2/snapshots $snap 2>/dev/null" || true
			scp -q "$SSH_USER@$public:/tmp/prom-snap.tgz" "$dest/prometheus-$stamp.tgz" 2>/dev/null || true
			ssh "$SSH_USER@$public" "rm -f /tmp/prom-snap.tgz" 2>/dev/null || true
			say "  $name: metrics snapshot $snap"
		fi
	fi
	printf '  %-8s %s\n' "$name" "$(du -sh "$dest" 2>/dev/null | cut -f1) collected"
}

cmd_harvest() {
	load_inventory
	mkdir -p "$RESULTS"
	step "harvest to $RESULTS"
	hosts_each harvest_host
	{
		printf 'estate: %s\nversion: %s\nharvested: %s\n\n' "$ESTATE_NAME" "$VERSION" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
		printf 'hosts:\n'
		hosts_lines | while read -r n r _ priv _; do
			[ -n "${n:-}" ] && printf '  %-8s %-16s %s\n' "$n" "$r" "$priv"
		done
	} >"$RESULTS/MANIFEST.txt"
	say "$(du -sh "$RESULTS" | cut -f1) in $RESULTS"
}

# watch: harvest every interval, so losing a box loses minutes rather than
# everything it had to say.
cmd_watch() {
	interval=${1:-900}
	while true; do
		cmd_harvest
		say "next harvest in ${interval}s"
		sleep "$interval"
	done
}

# -------------------------------------------------------------------- reveal
#
# Authorised reads (artio-ingest ADR 0004). A job that needs clear values back
# presents a short-lived workload identity token, and each vault answers only
# what a grant in its reveal policy allows: Custody's gateway detokenises card
# numbers, Keyring opens values sealed under a subject's key. Every request is
# one "reveal" line on the vault's own log.
#
# What init sets up, in $STATE/reveal:
#
#   issuer.key       the workload identity issuer's RSA signing key. With
#                    Orchestra in the estate it goes to the orchestra host
#                    alone and becomes Orchestra's per-run issuer; without, it
#                    stays here and estate.sh signs the token itself. A vault
#                    host never holds it (verify checks).
#   jwks.json        its public half, which both vaults trust
#   policy-custody.json, policy-keyring.json
#                    the grants: one for REVEAL_PRINCIPAL (default
#                    estate/reveal), purposes REVEAL_PURPOSES (default
#                    reconciliation), every column of class pci (Custody) or
#                    pii (Keyring), REVEAL_MAX_ROWS per 24 h, at most
#                    REVEAL_MAX_PER_REQUEST in one request, REVEAL_RATE values a
#                    second, expiring REVEAL_DAYS (default 14) from init, and
#                    approved by the two names in REVEAL_APPROVERS. An estate
#                    with grants of its own names them instead:
#                    REVEAL_POLICY_CUSTODY=<file> and REVEAL_POLICY_KEYRING=<file>
#                    (their issuers' jwks_file is "jwks.json").
#
# Both vaults take the same audience, REVEAL_AUDIENCE (default artio-reveal):
# a run presents one token, and Orchestra's issuer signs one audience per
# token. REVEAL=off in the inventory leaves the reveal routes off everywhere.

reveal_enabled() {
	[ "${REVEAL:-on}" != off ] && { [ -n "$(role_addr custody)" ] || [ -n "$(role_addr keyring)" ]; }
}
reveal_audience() { printf '%s' "${REVEAL_AUDIENCE:-artio-reveal}"; }
reveal_issuer() {
	if [ -n "${REVEAL_ISSUER:-}" ]; then
		printf '%s' "$REVEAL_ISSUER"
	elif [ -n "$(role_addr orchestra)" ]; then
		printf 'https://orchestra.%s/identity' "$ESTATE_NAME"
	else
		printf 'https://estate.%s/identity' "$ESTATE_NAME"
	fi
}

reveal_init() {
	if ! reveal_enabled; then
		say "no reveal grants (REVEAL=off, or no vault in the inventory)"
		return 0
	fi
	d="$STATE/reveal"
	mkdir -p "$d"; chmod 700 "$d"
	if [ ! -s "$d/issuer.key" ]; then
		(umask 077; openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$d/issuer.key" 2>/dev/null) ||
			fail "could not generate the identity issuer's key"
		say "issued the workload identity issuer's signing key"
	fi
	openssl pkey -in "$d/issuer.key" -pubout -out "$d/public-keys.pem" 2>/dev/null
	openssl rsa -in "$d/issuer.key" -noout -text 2>/dev/null | grep -q 'publicExponent: 65537' ||
		fail "$d/issuer.key: the issuer's key must have exponent 65537"
	modulus=$(openssl rsa -in "$d/issuer.key" -noout -modulus 2>/dev/null | sed 's/^Modulus=//')
	REVEAL_PRINCIPAL=${REVEAL_PRINCIPAL:-estate/reveal} \
	REVEAL_PURPOSES=${REVEAL_PURPOSES:-reconciliation} \
	REVEAL_APPROVERS=${REVEAL_APPROVERS:-estate-owner,security-officer} \
	REVEAL_MAX_ROWS=${REVEAL_MAX_ROWS:-100000000000} \
	REVEAL_MAX_PER_REQUEST=${REVEAL_MAX_PER_REQUEST:-65536} \
	REVEAL_RATE=${REVEAL_RATE:-50000000} \
	REVEAL_DAYS=${REVEAL_DAYS:-14} \
	python3 - "$d" "$modulus" "$(reveal_issuer)" <<'PY' || fail "could not write the reveal policies"
import base64, datetime, hashlib, json, os, sys
d, modulus, issuer = sys.argv[1:]
b64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode()
jwk = {"e": "AQAB", "kty": "RSA", "n": b64(bytes.fromhex(modulus))}
# RFC 7638: the key id Orchestra's issuer puts in every token it signs.
kid = b64(hashlib.sha256(json.dumps(jwk, separators=(",", ":"), sort_keys=True).encode()).digest())
jwk.update(kid=kid, use="sig", alg="RS256")
json.dump({"keys": [jwk]}, open(os.path.join(d, "jwks.json"), "w"), indent=1)
env = os.environ
principal = env["REVEAL_PRINCIPAL"]
approvers = [a.strip() for a in env["REVEAL_APPROVERS"].split(",") if a.strip()]
if len(set(approvers)) < 2 or principal in approvers:
    sys.exit("REVEAL_APPROVERS needs two distinct names, neither of them the principal")
not_after = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=int(env["REVEAL_DAYS"]))).strftime("%Y-%m-%dT%H:%M:%SZ")
for vault, cls in (("custody", "pci"), ("keyring", "pii")):
    grant = {
        "id": "estate-reveal", "principal": principal,
        "purposes": [p.strip() for p in env["REVEAL_PURPOSES"].split(",") if p.strip()],
        "columns": ["*"], "classes": [cls],
        "max_rows_per_request": int(env["REVEAL_MAX_PER_REQUEST"]),
        "max_rows": int(env["REVEAL_MAX_ROWS"]), "window": "24h",
        "rate_per_second": float(env["REVEAL_RATE"]), "burst": int(float(env["REVEAL_RATE"])),
        "not_after": not_after, "approved_by": approvers,
    }
    if vault == "custody":
        grant["cde_attested"] = True
    policy = {"issuers": [{"issuer": issuer, "jwks_file": "jwks.json"}], "grants": [grant]}
    json.dump(policy, open(os.path.join(d, "policy-%s.json" % vault), "w"), indent=1)
PY
	for vault in custody keyring; do
		eval "own=\${REVEAL_POLICY_$(printf '%s' "$vault" | tr a-z A-Z):-}"
		if [ -n "$own" ]; then
			[ -r "$own" ] || fail "REVEAL_POLICY_$(printf '%s' "$vault" | tr a-z A-Z)=$own is not readable"
			cp "$own" "$d/policy-$vault.json"
			say "$vault: the estate's own reveal policy, $own"
		fi
	done
	say "issuer $(reveal_issuer), audience $(reveal_audience); grants for ${REVEAL_PRINCIPAL:-estate/reveal} in $d"
}

# push_reveal <name> <roles> <public>: the policy and the issuer's public keys
# to each vault host, the signing key to the orchestra host and nowhere else.
push_reveal() {
	reveal_enabled || return 0
	d="$STATE/reveal"
	pr_name=$1 pr_roles=$2 pr_host=$3
	# The files are the positional list, so a state directory with a space
	# in its path still names each file whole.
	set --
	has_role "$pr_roles" custody && set -- "$@" "$d/policy-custody.json"
	has_role "$pr_roles" keyring && set -- "$@" "$d/policy-keyring.json"
	if has_role "$pr_roles" custody || has_role "$pr_roles" keyring; then set -- "$@" "$d/jwks.json"; fi
	has_role "$pr_roles" orchestra && set -- "$@" "$d/issuer.key" "$d/public-keys.pem"
	if [ $# -eq 0 ]; then
		ssh "$SSH_USER@$pr_host" "rm -rf /etc/xogta/reveal"
		return 0
	fi
	ssh "$SSH_USER@$pr_host" "rm -rf /etc/xogta/reveal && install -d -m 0700 /etc/xogta/reveal" &&
		scp -q "$@" "$SSH_USER@$pr_host:/etc/xogta/reveal/" &&
		ssh "$SSH_USER@$pr_host" "chmod 600 /etc/xogta/reveal/*" || fail "$pr_name: could not push the reveal files"
}

# reveal_token <run id>: a workload identity token for REVEAL_PRINCIPAL, on
# stdout, for both vaults' audience. With Orchestra in the estate it is signed
# by Orchestra's issuer (artio_orchestra_identity.oidc_issuer, from the master
# image) in a pod of its own that mounts the issuer secret, the key never
# leaving the cluster; otherwise it is signed here. Never printed: the caller
# pipes it to the host that runs.
REVEAL_MINT_PY='
import os, sys
from pathlib import Path
from artio_orchestra_identity.oidc_issuer import OidcTokenIssuer
sub, aud, ttl, run_id = sys.argv[1:5]
issuer = OidcTokenIssuer.from_file(os.environ["ARTIO_ORCHESTRA_IDENTITY_ISSUER_URL"],
                                   Path(os.environ["ARTIO_ORCHESTRA_IDENTITY_ISSUER_KEY_FILE"]))
project, _, job = sub.partition("/")
sys.stdout.write(issuer.issue(sub, aud, int(ttl), {"project": project, "job": job or project, "run_id": run_id}).token)
'
reveal_token() {
	sub=${REVEAL_PRINCIPAL:-estate/reveal}
	ttl=${REVEAL_TOKEN_TTL:-3600}
	orch=$(hosts_lines | awk '{ n = split($2, r, ","); for (i = 1; i <= n; i++) if (r[i] == "orchestra") { print $3; exit } }')
	if [ -n "$orch" ]; then
		ns=${ARTIO_ORCHESTRA_NS:-artio-orchestra}
		overrides=$(python3 - "$REVEAL_MINT_PY" "$sub" "$(reveal_audience)" "$ttl" "$1" "$(reveal_issuer)" <<'PY'
import json, sys
code, sub, aud, ttl, run_id, iss = sys.argv[1:]
key = "/var/run/artio-orchestra/identity-issuer"
print(json.dumps({"spec": {
    "securityContext": {"runAsNonRoot": True, "fsGroup": 10001},
    "containers": [{
        "name": "mint", "image": "IMAGE", "command": ["python", "-c", code, sub, aud, ttl, run_id],
        "env": [{"name": "ARTIO_ORCHESTRA_IDENTITY_ISSUER_URL", "value": iss},
                {"name": "ARTIO_ORCHESTRA_IDENTITY_ISSUER_KEY_FILE", "value": key + "/signing-key.pem"}],
        "volumeMounts": [{"name": "issuer", "mountPath": key, "readOnly": True}]}],
    "volumes": [{"name": "issuer", "secret": {"secretName": "artio-orchestra-identity-issuer",
                 "defaultMode": 288, "items": [{"key": "signing-key.pem", "path": "signing-key.pem"}]}}]}}))
PY
)
		# shellcheck disable=SC2029 # $ns is the operator's ARTIO_ORCHESTRA_NS, expanded here on purpose into the command for the operator's own orchestra host
		printf '%s' "$overrides" | ssh "$SSH_USER@$orch" "
			set -e
			k() { k3s kubectl -n $ns \"\$@\"; }
			img=\$(k get deploy artio-orchestra-master-control -o jsonpath='{.spec.template.spec.containers[?(@.name==\"scheduler\")].image}')
			o=\$(sed \"s|IMAGE|\$img|\")
			name=reveal-mint-\$(date +%s%N | tail -c 9)
			k run \$name --image=\"\$img\" --restart=Never --quiet --attach --rm --overrides=\"\$o\" 2>/dev/null"
		return
	fi
	d="$STATE/reveal"
	b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
	kid=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["keys"][0]["kid"])' "$d/jwks.json")
	now=$(date +%s)
	head=$(printf '{"alg":"RS256","kid":"%s","typ":"JWT"}' "$kid" | b64url)
	body=$(printf '{"aud":"%s","exp":%s,"iat":%s,"iss":"%s","job":"%s","jti":"%s","nbf":%s,"project":"%s","run_id":"%s","sub":"%s"}' \
		"$(reveal_audience)" $((now + ttl)) "$now" "$(reveal_issuer)" "${sub#*/}" "$(openssl rand -hex 16)" "$now" \
		"${sub%%/*}" "$1" "$sub" | b64url)
	sig=$(printf '%s.%s' "$head" "$body" | openssl dgst -sha256 -sign "$d/issuer.key" -binary | b64url)
	printf '%s.%s.%s' "$head" "$body" "$sig"
}

# reveal_token_to <public> <run id>: a fresh token into the host's
# /run/xogta/reveal/token, replaced atomically: the engine reads the file for
# every request, as it would a projected token rotated in place.
reveal_token_to() {
	tok=$(reveal_token "$2") || fail "the identity issuer did not sign a token"
	[ -n "$tok" ] || fail "the identity issuer returned no token"
	printf '%s' "$tok" | ssh "$SSH_USER@$1" \
		'install -d -m 0700 /run/xogta/reveal && (umask 077; cat >/run/xogta/reveal/token.new) && mv -f /run/xogta/reveal/token.new /run/xogta/reveal/token'
	tok=""
}

# The sampler a vault host runs for the length of a reveal: every second, the
# CPU ticks each vault process and Postgres has used, until its flag file goes.
REVEAL_SAMPLER='
flag=$1
mkdir -p "$(dirname "$flag")" && touch "$flag"
echo "clk $(getconf CLK_TCK)"
n=0
while [ -e "$flag" ] && [ "$n" -lt 43200 ]; do
	n=$((n + 1))
	t=$(date +%s.%N)
	for name in tok-gateway tok-vaultsvc artio-keyringd postgres; do
		ticks=0
		for pid in $(pgrep -x "$name"); do
			ticks=$((ticks + $(awk "{print \$14 + \$15}" "/proc/$pid/stat" 2>/dev/null || echo 0)))
		done
		echo "$t $name $ticks"
	done
	echo "$t host $(awk "/^cpu / {print \$2+\$3+\$4+\$7+\$8}" /proc/stat)"
	sleep 1
done
'

cmd_reveal() {
	load_inventory
	host=${1:?usage: estate.sh reveal <host> <namespace.table> <label> [both|card|subject|none]}
	table=${2:?usage: estate.sh reveal <host> <namespace.table> <label> [both|card|subject|none]}
	label=${3:?usage: estate.sh reveal <host> <namespace.table> <label> [both|card|subject|none]}
	mode=${4:-both}
	case $label in *[!A-Za-z0-9_.-]* ) fail "label '$label': letters, digits, . _ - only" ;; esac
	reveal_enabled || fail "reveal is off in this estate (REVEAL=off, or no vault)"
	line=$(hosts_lines | awk -v h="$host" '$1 == h')
	[ -n "$line" ] || fail "no host $host in $INVENTORY"
	roles=$(printf '%s' "$line" | awk '{print $2}')
	public=$(printf '%s' "$line" | awk '{print $3}')
	if has_role "$roles" target; then rdir=/opt/xogta/target/current/role
	elif has_role "$roles" source; then rdir=/opt/xogta/source/current/role
	else fail "$host is neither a target nor a source host; the reveal job runs on one of those"; fi
	pub_of() { hosts_lines | awk -v r="$1" '{ n = split($2, a, ","); for (i = 1; i <= n; i++) if (a[i] == r) { print $3; exit } }'; }
	cu=$(pub_of custody); kr=$(pub_of keyring); tg=$(pub_of target)
	out="$RESULTS/reveal/$label"
	rm -rf "$out"; mkdir -p "$out"

	# The catalog lives on the target. Another host reads a copy of it,
	# taken now: the table's current snapshot is what the job reads.
	if ! has_role "$roles" target; then
		[ -n "$tg" ] || fail "no target in the inventory: there is no catalog to read"
		ssh "$SSH_USER@$tg" '. /etc/xogta/target.env; cat "${XOGTA_CATALOG_URI#file:}"' |
			ssh "$SSH_USER@$public" 'install -d -m 0755 /srv/xogta/reveal && cat >/srv/xogta/reveal/catalog.db' ||
			fail "could not copy the catalog from the target to $host"
	fi

	run_id="$label-$(date -u +%Y%m%dT%H%M%SZ)"
	refresher=""
	if [ "$mode" != none ]; then
		reveal_token_to "$public" "$run_id"
		# A run can outlive a token: a fresh one every REVEAL_TOKEN_REFRESH
		# seconds (default 1200), as a projected token is rotated in place.
		# Its output goes nowhere: a sleep outliving it must not hold this
		# command's stdout open.
		(
			trap 'kill "$nap" 2>/dev/null; exit 0' TERM
			while :; do
				sleep "${REVEAL_TOKEN_REFRESH:-1200}" &
				nap=$!
				wait "$nap"
				reveal_token_to "$public" "$run_id"
			done
		) >/dev/null 2>&1 &
		refresher=$!
	fi

	# CPU on the vault hosts, sampled every second for the length of the run.
	samplers=""
	for vh in $(printf '%s\n%s\n' "$cu" "$kr" | sort -u); do
		[ -n "$vh" ] || continue
		# shellcheck disable=SC2029 # $label is checked to [A-Za-z0-9_.-] in cmd_reveal and is expanded here on purpose to name the sampler's file on the operator's vault host
		printf '%s' "$REVEAL_SAMPLER" | ssh "$SSH_USER@$vh" "sh -s /run/xogta/reveal-sampler.$label" \
			>"$out/cpu-$vh.txt" 2>/dev/null &
		samplers="$samplers $!"
	done

	step "$host: reveal $table ($mode) as $label"
	rc=0
	# shellcheck disable=SC2029 # the reveal settings and the table, label and mode are the operator's own env and arguments, expanded here on purpose into the command for the operator's host
	ssh "$SSH_USER@$public" "ARTIO_REVEAL_BATCH='${ARTIO_REVEAL_BATCH:-}' ARTIO_REVEAL_CONCURRENCY='${ARTIO_REVEAL_CONCURRENCY:-}' \
		ARTIO_REVEAL_TIMEOUT='${ARTIO_REVEAL_TIMEOUT:-}' REVEAL_PURPOSE='${REVEAL_PURPOSE:-${REVEAL_PURPOSES:-reconciliation}}' \
		REVEAL_KEEP_OUTPUT='${REVEAL_KEEP_OUTPUT:-no}' REVEAL_ROWS='${REVEAL_ROWS:-}' sh $rdir/reveal.sh '$table' '$label' '$mode'" \
		>"$out/run.json" 2>"$out/run.err" || rc=$?
	[ -z "$refresher" ] || kill "$refresher" 2>/dev/null || true
	ssh "$SSH_USER@$public" 'rm -f /run/xogta/reveal/token' || true
	for vh in $(printf '%s\n%s\n' "$cu" "$kr" | sort -u); do
		[ -n "$vh" ] && ssh "$SSH_USER@$vh" "rm -f /run/xogta/reveal-sampler.$label" || true
	done
	# shellcheck disable=SC2086 # $samplers is a list of background job PIDs (digits), one per word
	[ -z "$samplers" ] || wait $samplers 2>/dev/null || true

	# The vaults' side: every reveal line since the run started. No value,
	# token or subject is on them, so they are copied home whole.
	since=$(python3 -c 'import json, sys; print(int(json.load(open(sys.argv[1]))["started"]) - 1)' "$out/run.json" 2>/dev/null || date +%s)
	[ -n "$cu" ] && ssh "$SSH_USER@$cu" "journalctl -u xogta-tok-gateway --since @$since -o cat --no-pager" 2>/dev/null |
		grep '"msg":"reveal"' >"$out/audit-custody.jsonl" || true
	[ -n "$kr" ] && ssh "$SSH_USER@$kr" "journalctl -u xogta-artio-keyringd --since @$since -o cat --no-pager" 2>/dev/null |
		grep '"msg":"reveal"' >"$out/audit-keyring.jsonl" || true
	# On its own line, and off stdin: an ssh expanded beside the heredoc
	# below would read the program meant for python.
	upstream=$(reveal_upstream_now "$cu" </dev/null)
	ARTIO_REVEAL_UPSTREAM=$upstream REVEAL_CU=$cu REVEAL_KR=$kr \
		python3 - "$out" "$RESULTS/reveal/summary.tsv" <<'PY'
import glob, json, os, sys
out, tsv = sys.argv[1:]
run = json.load(open(os.path.join(out, "run.json")))

def dur_ms(v):
    if isinstance(v, (int, float)):
        return v / 1e6
    s = str(v)
    for unit, f in (("ms", 1), ("µs", 1e-3), ("us", 1e-3), ("ns", 1e-6), ("s", 1e3)):
        if s.endswith(unit):
            return float(s[: -len(unit)]) * f
    return float(s)

def pct(xs, p):
    xs = sorted(xs)
    return round(xs[min(len(xs) - 1, int(p / 100 * len(xs)))], 1) if xs else 0

audit = {}
for vault in ("custody", "keyring"):
    lines = []
    try:
        for l in open(os.path.join(out, "audit-%s.jsonl" % vault)):
            try:
                e = json.loads(l)
            except ValueError:
                continue
            if e.get("query_id") == run.get("run_id"):
                lines.append(e)
    except FileNotFoundError:
        pass
    ok = [e for e in lines if e.get("outcome") == "allowed"]
    audit[vault] = {
        "lines": len(lines), "allowed": len(ok), "other": len(lines) - len(ok),
        "requested": sum(e.get("requested", 0) for e in ok),
        "returned": sum(e.get("returned", 0) for e in ok),
        "p50_ms": pct([dur_ms(e["duration"]) for e in ok], 50),
        "p99_ms": pct([dur_ms(e["duration"]) for e in ok], 99),
        "principal": sorted({e.get("principal", "") for e in lines}),
        "token_run_id": sorted({e.get("run_id", "") for e in lines}),
    }

# The engine's counts against the vaults': requests are allowed lines, values
# sent are the lines' "requested" and "returned", and every row was revealed.
checks = []
for c in run.get("reveal") or []:
    a = audit[c["vault"]]
    checks.append(c["requests"] == a["allowed"] and c["sent"] == a["requested"] == a["returned"]
                  and c["cells"] == run["rows"] and a["other"] == 0)
reconciled = "yes" if checks and all(checks) else ("n/a" if not run.get("reveal") else "NO")

cpu = {}
for f in glob.glob(os.path.join(out, "cpu-*.txt")):
    clk, series = 100.0, {}
    for l in open(f):
        p = l.split()
        if p[0] == "clk":
            clk = float(p[1]); continue
        if len(p) == 3:
            series.setdefault(p[1], []).append((float(p[0]), int(p[2])))
    for name, pts in series.items():
        if len(pts) < 2:
            continue
        rates = [(b[1] - a[1]) / clk / (b[0] - a[0]) for a, b in zip(pts, pts[1:]) if b[0] > a[0]]
        # Postgres and the host's total are per vault host: custody's and
        # keyring's, which are one host when the estate is one box.
        host = os.path.basename(f)[4:-4]
        where = "+".join(v for v, ip in (("custody", os.environ.get("REVEAL_CU")), ("keyring", os.environ.get("REVEAL_KR"))) if ip == host)
        key = name if name not in ("host", "postgres") else "%s@%s" % (name, where or host)
        avg = (pts[-1][1] - pts[0][1]) / clk / (pts[-1][0] - pts[0][0])
        if avg > 0.005 or name == "host":
            cpu[key] = {"avg": round(avg, 2), "peak": round(max(rates), 2)}

summary = dict(run, audit=audit, reconciled=reconciled, vault_cpu_cores=cpu,
               upstream=os.environ.get("ARTIO_REVEAL_UPSTREAM", ""))
json.dump(summary, open(os.path.join(out, "summary.json"), "w"), indent=1)
cols = ["label", "mode", "rows", "seconds", "rows_per_s", "values_per_s", "batch", "concurrency", "upstream",
        "client_cpu_s", "gateway_cores", "vaultsvc_cores", "custody_pg_cores", "keyringd_cores", "keyring_pg_cores",
        "custody_host_cores", "keyring_host_cores",
        "custody_p50_ms", "custody_p99_ms", "keyring_p50_ms", "keyring_p99_ms", "custody_requests",
        "keyring_requests", "reconciled", "status"]
def c(name):
    return "%s/%s" % (cpu[name]["avg"], cpu[name]["peak"]) if name in cpu else "-"
row = [run["label"], run["mode"], run["rows"], run["seconds"], run["rows_per_s"], run["values_per_s"],
       run["batch"], run["concurrency"], summary["upstream"], round(run["cpu_user_s"] + run["cpu_sys_s"], 1),
       c("tok-gateway"), c("tok-vaultsvc"), c("postgres@custody") if "postgres@custody" in cpu else c("postgres@custody+keyring"),
       c("artio-keyringd"), c("postgres@keyring"), c("host@custody") if "host@custody" in cpu else c("host@custody+keyring"),
       c("host@keyring"),
       audit["custody"]["p50_ms"], audit["custody"]["p99_ms"], audit["keyring"]["p50_ms"], audit["keyring"]["p99_ms"],
       audit["custody"]["allowed"], audit["keyring"]["allowed"], reconciled, run["status"]]
new = not os.path.exists(tsv)
with open(tsv, "a") as f:
    if new:
        f.write("\t".join(cols) + "\n")
    f.write("\t".join(str(x) for x in row) + "\n")
for k, v in zip(cols, row):
    print("  %-16s %s" % (k, v))
PY
	[ "$rc" -eq 0 ] || { tail -5 "$out/run.err" >&2; fail "the reveal job failed on $host (see $out)"; }
}

# reveal_upstream_now <custody public>: the gateway's current fetch batch and
# concurrency, as "<batch>x<concurrency>".
reveal_upstream_now() {
	[ -n "$1" ] || return 0
	ssh "$SSH_USER@$1" '. /etc/xogta/custody-reveal.env 2>/dev/null; printf "%sx%s" "${REVEAL_UPSTREAM_BATCH:-}" "${REVEAL_UPSTREAM_CONCURRENCY:-}"' 2>/dev/null || true
}

# reveal-upstream <batch> <concurrency>: how the custody gateway resolves one
# reveal request through vaultsvc, without a reinstall. A batch above the
# gateway's ceiling at vaultsvc raises that ceiling too (vaultsvc restarts).
cmd_reveal_upstream() {
	load_inventory
	batch=${1:?usage: estate.sh reveal-upstream <batch> <concurrency>}
	conc=${2:?usage: estate.sh reveal-upstream <batch> <concurrency>}
	case "$batch$conc" in *[!0-9]* ) fail "batch and concurrency are positive integers" ;; esac
	cu=$(hosts_lines | awk '{ n = split($2, r, ","); for (i = 1; i <= n; i++) if (r[i] == "custody") { print $3; exit } }')
	[ -n "$cu" ] || fail "no custody host in $INVENTORY"
	# shellcheck disable=SC2029 # $batch and $conc are checked to be integers above and expanded here on purpose; the quoted heredoc keeps the script itself unexpanded
	ssh "$SSH_USER@$cu" "B=$batch C=$conc sh -s" <<'REMOTE' || fail "could not change the gateway's upstream"
set -eu
env=/etc/xogta/custody-reveal.env
[ -e "$env" ] || { echo "no $env: this gateway has no reveal policy" >&2; exit 1; }
p=/etc/xogta/custody/vault-principals.json
have=$(jq '[.[] | select(.Name == "gateway") | .MaxRows][0]' "$p")
if [ "$B" -gt "$have" ]; then
	jq --argjson m "$B" 'with_entries(if .value.Name == "gateway" then .value.MaxRows = $m else . end)' "$p" >"$p.new"
	chown tok:tok "$p.new"; chmod 0600 "$p.new"; mv -f "$p.new" "$p"
	systemctl restart xogta-tok-vaultsvc.service
	echo "gateway's ceiling at vaultsvc raised from $have to $B"
fi
(umask 077; printf 'REVEAL_UPSTREAM_BATCH=%s\nREVEAL_UPSTREAM_CONCURRENCY=%s\n' "$B" "$C" >"$env")
systemctl restart xogta-tok-gateway.service
. /etc/xogta/estate.conf
for _ in $(seq 1 60); do curl -fs -o /dev/null "http://$THIS_BIND_IP:9464/ready" && break; sleep 1; done
curl -fs -o /dev/null "http://$THIS_BIND_IP:9464/ready" || { echo "the gateway is not ready" >&2; exit 1; }
echo "gateway: $B tokens per vaultsvc fetch, $C at once"
REMOTE
}

# -------------------------------------------------------------------- verify
#
# Each host holds the credentials of its own roles and nothing else: its
# secrets.env names exactly role_secret_names, nothing under /etc/xogta holds a
# Vault token or the installer's credential, and only a custody host with
# VAULT_UNSEAL=local keeps an unseal key. Read on the host by a script sent over stdin, so no value is
# ever printed: only names.

# The check run on each host. WANT and UNSEAL come from the command line.
VERIFY_SCRIPT='
bad=""
have=$(sed -n "s/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p" /etc/xogta/secrets.env 2>/dev/null | sort -u | paste -sd" " -)
[ "$have" = "$WANT" ] || bad="$bad secrets.env names [$have], its roles use [$WANT];"
[ "$(stat -c %a /etc/xogta/secrets.env 2>/dev/null)" = 600 ] || bad="$bad secrets.env is not 0600;"
for f in /run/xogta/vault-operator.env /run/xogta/vault-handoff.env /run/xogta/kms-custodian /run/xogta/kms-rotate; do
	[ -e "$f" ] && bad="$bad $f exists;"
done
hit=$(grep -rlsE "^(VAULT_ROOT_TOKEN|VAULT_TOKEN|VAULT_UNSEAL_KEY|VAULT_INSTALLER_SECRET_ID|ROTATE_SID|GATEWAY_VAULT_CRED|TOKENIZE_STORE_CRED)=" /etc/xogta | paste -sd" " -)
[ -z "$hit" ] || bad="$bad a Vault or custody credential is in $hit;"
key=no; { [ -e /etc/xogta/vault-unseal.cred ] || [ -e /etc/xogta/vault-unseal.key ]; } && key=yes
case $UNSEAL in
	local ) [ $key = yes ] || bad="$bad VAULT_UNSEAL=local but no unseal credential;"
		[ -e /etc/xogta/vault-unseal.key ] && echo "(unseal key is a plain 0400 file: no systemd-creds here)" ;;
	* ) [ $key = no ] || bad="$bad an unseal key is on a host that must not keep one;" ;;
esac
key=no; [ -e /etc/xogta/reveal/issuer.key ] && key=yes
[ "$key" = "$ISSUER" ] || bad="$bad the identity issuer signing key is here: $key, should be: $ISSUER;"
key=no; [ -e /etc/xogta/agent/signing-key.pem ] && key=yes
[ "$key" = "$AGENT" ] || bad="$bad an Agent signing key is here: $key, should be: $AGENT;"
for d in /etc/xogta/kms/*/ /etc/xogta/kms.pushed/*/; do
	[ -d "$d" ] || continue
	[ -z "$(find "$d" \( -perm /077 -a -type f \) -print -quit)" ] || bad="$bad a KMS identity in $d is open to others;"
done
[ ! -e /etc/xogta/keyring-kms.env ] || [ ! -e /etc/xogta/keyring/kek ] || echo "(hex KEKs are still here beside the KMS: estate.sh key-custody keyring forget)"
key=no; [ -e /etc/xogta/alerts ] && key=yes
[ "$key" = "$ALERTS" ] || bad="$bad alert channels are here: $key, should be: $ALERTS (push);"
if [ -n "$bad" ]; then echo "FAIL$bad"; else echo "ok: [$have]"; fi
'

verify_host() {
	name=$1 roles=$2 public=$3 private=$4 extras=$5
	want=$(role_secret_names "$name" "$roles" "$extras" | paste -sd' ' -)
	unseal=none
	if has_role "$roles" custody; then unseal=$VAULT_UNSEAL; fi
	issuer=no
	if reveal_enabled && has_role "$roles" orchestra; then issuer=yes; fi
	agent=no
	if has_role "$roles" agent; then agent=yes; fi
	alerts=no
	if [ -n "${ALERT_CHANNELS_FILE:-}" ] && has_role "$roles" orchestra; then alerts=yes; fi
	out=$(printf '%s' "$VERIFY_SCRIPT" | ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
		"$SSH_USER@$public" "WANT='$want' UNSEAL=$unseal ISSUER=$issuer AGENT=$agent ALERTS=$alerts sh -s" 2>&1) || out="FAIL unreachable: $out"
	printf '  %-8s %-18s %s\n' "$name" "$roles" "$out"
	case $out in *FAIL*) echo "$name" >>"$STATE/.verify-failed" ;; esac
	true
}

# The vaults' databases, asked on their own hosts: one line for each cluster,
# and after "<-" what is wrong with it. A primary with no synchronous standby
# makes its vault refuse to mint, and one that does not listen on the estate
# address, which is how Postgres comes up when the address was not there yet,
# cannot get one.
PAIR_SCRIPT='
. /etc/xogta/estate.conf
bad=0
for c in $(pg_lsclusters -h 2>/dev/null | awk "\$2 ~ /^(keyring|custody)(_standby)?\$/ { print \$1 \":\" \$2 \":\" \$3 }"); do
	v=${c%%:*} rest=${c#*:}; cl=${rest%%:*} port=${rest#*:} wrong=""
	unit="postgresql@$v-$cl"
	got=$(su postgres -c "PGCONNECT_TIMEOUT=5 psql -p $port -d postgres -qtA -F \"|\"" 2>/dev/null <<"SQL"
SELECT pg_is_in_recovery(), replace(current_setting('\''listen_addresses'\''), '\'' '\'', '\'''\''),
	(SELECT string_agg(application_name || '\'' '\'' || coalesce(host(client_addr), '\''local'\'') || '\'' '\'' || sync_state, '\'', '\'') FROM pg_stat_replication WHERE state = '\''streaming'\''),
	(SELECT count(*) FROM pg_stat_replication WHERE state = '\''streaming'\'' AND sync_state IN ('\''sync'\'', '\''quorum'\'')),
	(SELECT status FROM pg_stat_wal_receiver LIMIT 1)
SQL
	) || got=""
	IFS="|" read -r standby listen attached synced receiver <<EOF
$got
EOF
	case $standby in
		"" ) say="does not answer"; again="run estate.sh rejoin ${cl%_standby}, which makes it again"
			# After a failover the old primary is down on purpose until it is rebuilt.
			if systemctl is-failed --quiet "$unit"; then
				if [ -e "/var/lib/postgresql/$v/$cl/standby.signal" ]; then wrong="a standby that does not start: $again"
				else wrong="it does not start. If its standby was promoted, $again; else see journalctl -u $unit"; fi
			elif [ -e "/var/lib/postgresql/$v/$cl/standby.signal" ]; then wrong="a standby that is stopped: systemctl start $unit, or $again"
			else wrong="unless its standby was promoted, start it: systemctl start $unit; else $again"; fi ;;
		t ) say="standby, ${receiver:-not connected to its primary}"
			[ "$receiver" = streaming ] || wrong="it does not follow its primary, which cannot mint without it" ;;
		* ) say="primary, ${attached:-no standby attached}"
			[ "$synced" != 0 ] || wrong="NO SYNCHRONOUS STANDBY: the vault does not mint" ;;
	esac
	case ",$listen," in *",$THIS_BIND_IP,"* )
		ss -ltnH "sport = :$port" | awk "{ print \$4 }" | grep -qxF "$THIS_BIND_IP:$port" ||
			wrong="${wrong:+$wrong; }IT DOES NOT LISTEN on $THIS_BIND_IP:$port, so no other host reaches it: systemctl restart $unit" ;;
	esac
	echo "  database $cl: $say${wrong:+  <- $wrong}"
	[ -z "$wrong" ] || bad=1
done
exit $bad
'

# pair_host: one vault or standby host's databases. A host that does not answer
# has failed, too.
pair_host() {
	name=$1 roles=$2 public=$3
	case ",$roles," in *,keyring,* | *,custody,* | *,standby,* ) ;; * ) return 0 ;; esac
	rc=0
	out=$(printf '%s' "$PAIR_SCRIPT" | ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_USER@$public" "sh -s" 2>/dev/null) || rc=$?
	[ "$rc" = 255 ] && out="  databases: unreachable"
	printf '%s\n' "$out" | sed "s/^ */  $name  /"
	[ "$rc" = 0 ] || echo "$name" >>"$STATE/.verify-failed"
}

cmd_verify() {
	load_inventory
	step "each host holds only its roles' secrets"
	rm -f "$STATE/.verify-failed"
	hosts_each verify_host
	if [ -s "$STATE/.verify-failed" ]; then
		failed=$(paste -sd' ' - <"$STATE/.verify-failed")
		rm -f "$STATE/.verify-failed"
		fail "secrets check failed on: $failed"
	fi
	say "every host holds only its roles' secrets"
	step "each vault's database has its standby and listens on its address"
	hosts_each pair_host
	if [ -s "$STATE/.verify-failed" ]; then
		failed=$(paste -sd' ' - <"$STATE/.verify-failed")
		rm -f "$STATE/.verify-failed"
		fail "a vault's database is not as it should be on: $failed (above, after the arrow)"
	fi
	verify_alerts
}

# verify_alerts: every channel a job names is one that delivers. Skipped when
# ONLY leaves the orchestra host out.
verify_alerts() {
	va_host=$(hosts_lines | awk '$2 ~ /(^|,)orchestra(,|$)/ { print $1 }')
	[ -n "$va_host" ] || return 0
	if [ -n "${ONLY:-}" ]; then case " $ONLY " in *" $va_host "* ) ;; * ) return 0 ;; esac; fi
	step "each channel a job alerts exists"
	va_rc=0
	# shellcheck disable=SC2046 # host names, one argument each
	orchestra_jobs channels $(agent_names) || va_rc=$?
	case $va_rc in
		0 ) ;;
		3 ) fail "a job names an alert channel that delivers nothing (above): add it to ALERT_CHANNELS_FILE, then push and install; or take it off the job" ;;
		* ) fail "could not check the alert channels" ;;
	esac
}

# --------------------------------------------------------------------- unseal
#
# With VAULT_UNSEAL=manual the custody host's Vault comes back sealed after a
# restart and its services wait for it. This sends the key kept in
# $STATE/<host>/vault-operator.env over ssh's stdin straight into Vault's
# unseal endpoint: it is never written on the host or put on a command line.

unseal_host() {
	name=$1 roles=$2 public=$3
	has_role "$roles" custody || return 0
	op="$STATE/$name/vault-operator.env"
	[ -r "$op" ] || fail "$name: no $op (restore it from your secure store)"
	key=$(sed -n "s/^VAULT_UNSEAL_KEY='\{0,1\}\([^']*\)'\{0,1\}\$/\1/p" "$op")
	[ -n "$key" ] || fail "$name: $op has no VAULT_UNSEAL_KEY"
	printf '{"key":"%s"}' "$key" | ssh "$SSH_USER@$public" '
		url="https://127.0.0.1:8200/v1/sys"
		if curl -fsS --cacert /etc/xogta/tls/ca.pem "$url/seal-status" | grep -q "\"sealed\":false"; then
			cat >/dev/null; echo "already unsealed"; exit 0
		fi
		curl -fsS --cacert /etc/xogta/tls/ca.pem -X PUT --data-binary @- "$url/unseal" |
			grep -q "\"sealed\":false" || { echo "still sealed" >&2; exit 1; }
		echo unsealed' 2>&1 | sed "s/^/  $name: /"
}

cmd_unseal() { load_inventory; hosts_each unseal_host; }

# -------------------------------------------------------------------- status

status_one() {
	name=$1 role=$2 public=$3 private=$4
	step "$name ($role, $private)"
	ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_USER@$public" '
		printf "  %s\n" "$(uptime -p 2>/dev/null || true)"
		systemctl list-units "xogta-*" --all --plain --no-legend --no-pager 2>/dev/null |
			awk "{printf \"  %s %s\n\", \$1, \$4}"
		command -v pg_lsclusters >/dev/null 2>&1 &&
			pg_lsclusters -h 2>/dev/null | awk "{printf \"  postgres %s %s %s\n\", \$2, \$3, \$4}"
		command -v wg >/dev/null 2>&1 && wg show 2>/dev/null |
			awk "/interface|latest handshake/ {print \"  \" \$0}"
		for r in keyring custody; do
			s=/opt/xogta/$r/current/role/key-custody.sh
			[ ! -r $s ] || sh $s state 2>/dev/null | sed "s/^/  $r /"
		done
		[ ! -e /etc/xogta/agent/agent.env ] ||
			echo "  agent: $(docker inspect -f "{{.State.Status}}, {{.State.Health.Status}}" xogta-orchestra-agent 2>/dev/null || echo "not running")"
		df -h /srv/pg /srv/xogta 2>/dev/null | awk "NR>1 {printf \"  disk %s %s used of %s\n\", \$6, \$5, \$2}"
		true
	' 2>/dev/null || say "  unreachable"
	case ",$role," in *,keyring,* | *,custody,* | *,standby,* )
		printf '%s' "$PAIR_SCRIPT" | ssh -o ConnectTimeout=10 "$SSH_USER@$public" "sh -s" 2>/dev/null || true ;;
	esac
	if has_role "$role" orchestra; then
		orchestra_status "$public" "$private"
	fi
}

# orchestra_status <public> <private>: the control plane's pods, each with its
# readiness and restarts, and whether the Master API answers on the mesh over
# https, verified against the estate CA. A pod that is not Ready, or is
# waiting in CrashLoopBackOff, is called out rather than left in a table.
orchestra_status() {
	ns=${ARTIO_ORCHESTRA_NS:-artio-orchestra}
	port=${ARTIO_ORCHESTRA_API_TLS_PORT:-30443}
	# shellcheck disable=SC2029 # $ns, $2 and $port are expanded here on purpose, into the command for the operator's own orchestra host
	ssh -o ConnectTimeout=10 "$SSH_USER@$1" "
		command -v k3s >/dev/null 2>&1 || { echo '  orchestra: k3s not installed'; exit 0; }
		k3s kubectl -n $ns get pods -o jsonpath='{range .items[*]}{.metadata.name}{\" \"}{.status.phase}{\" \"}{range .status.conditions[?(@.type==\"Ready\")]}{.status}{end}{\" \"}{range .status.containerStatuses[*]}{.restartCount}{\",\"}{.state.waiting.reason}{\" \"}{end}{\"\\n\"}{end}' 2>/dev/null |
			awk '{ r = 0; why = \"\"; for (i = 4; i <= NF; i++) { split(\$i, c, \",\"); r += c[1]; if (c[2] != \"\") why = c[2] }
			       bad = (\$3 != \"True\" && \$2 != \"Succeeded\") || why != \"\"
			       printf \"  pod %s %s ready=%s restarts=%d%s%s\\n\", \$1, \$2, \$3, r, (why != \"\" ? \" \" why : \"\"), (bad ? \"  <- NOT HEALTHY\" : \"\") }'
		code=\$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --cacert /etc/xogta/tls/ca.pem --cert /etc/xogta/tls/host.crt --key /etc/xogta/tls/host.key https://$2:$port/health/ready 2>/dev/null || true)
		echo \"  orchestra api https://$2:$port/health/ready: \${code:-no answer}\"
	" 2>/dev/null || say "  orchestra: unreachable"
}

cmd_status() { load_inventory; hosts_each status_one; }

# -------------------------------------------------------------------- promote
#
# A vault's database fails over to its standby, and the vault follows it.
#
# The vault services (artio-keyringd; custody's vaultsvc and tokenize) run on
# the vault host and reach Postgres through a DSN file. Each pair has two
# sides: the vault host's own cluster (<vault>, on <VAULT>_PG_PORT) and the
# standby's (<vault>_standby, on the standby host, or beside the primary on
# <VAULT>_PG_STANDBY_PORT when the inventory gives the vault no standby host).
# Whichever side is in recovery is promoted; the other is fenced, rebuilt as
# its synchronous standby, and the DSN files are pointed at the new primary.
# Run it again to fail back: the sides have simply swapped. Which side is being
# made the primary is written on the vault host just before it is, and removed
# when the services are confirmed on it. A run that stopped in between is finished
# by running it again, and never reversed. Nothing is concluded from the DSN files:
# a pair that does not agree with them, with no such record, is refused until the
# operator says which side is to be the primary (--to).
#
# The services that hold a key are frozen meanwhile, not stopped, and then read
# their DSN file again (hold and follow, below): stopped, they would have to be
# given the key again by whatever keeps it, which may be down as well.
#
# The rebuilt side gets a fresh base backup. That is the whole database over
# the network: minutes for a rehearsal, longer for a vault holding hundreds of
# millions of keys, and the vault does not mint until it is done, because both
# vaults refuse to mint without a synchronous standby. A side that cannot be
# reached is not rebuilt; the vault then serves lookups and refuses to mint
# until a standby attaches, which is the guarantee working, not a fault.
#
# Fencing fails closed. The old primary is stopped and then checked: no
# postmaster, no postgres process left in its data directory, nothing
# answering on its port. Until that check passes nothing is promoted, and when
# it fails with the old primary still serving, the services go back to it.
# An old primary that cannot be reached cannot be checked, and an SSH timeout
# says nothing about whether its Postgres still takes writes, so promote
# refuses. The operator may fence it some other way (power it off, cut it from
# the network) and say so with --old-primary-is-down=powered-off|isolated; that
# statement is appended to $STATE/fence-audit.log before anything changes. The
# new primary then has no standby, so the vault does not mint until
# "estate.sh rejoin <vault>" rebuilds the returned host as its standby.
#
# What it does not cover: losing the vault host itself. The services and
# custody's HashiCorp Vault live there only, so a dead vault host is restored
# (estate.sh restore) and installed against the promoted database.

# PROMOTE_SCRIPT runs on one side, as root, with ACT and the side's settings
# in the environment. lib.sh comes from whichever role installed this host.
# shellcheck disable=SC2016 # PROMOTE_SCRIPT runs on the remote host, so its $ expansions must happen there; the single quotes are the point
PROMOTE_SCRIPT='
set -eu
HOLD=${HOLD:-}
for r in custody keyring standby; do
	if [ -r /opt/xogta/$r/current/role/lib.sh ]; then . /opt/xogta/$r/current/role/lib.sh; break; fi
done
command -v pg_create_standby >/dev/null 2>&1 || { echo "no installed role carries lib.sh" >&2; exit 1; }
. /etc/xogta/estate.conf
: "${PG_VERSION:=17}"
q() { su postgres -c "psql -p $PORT -qtAc \"$1\"" 2>/dev/null; }
# pg_down: true only when cluster CL is verifiably not running. WHY says what
# is still there when it is not.
pg_down() {
	WHY=""
	if pg_lsclusters -h 2>/dev/null | awk -v c="$CL" "\$2 == c && \$4 !~ /^down/" | grep -q .; then
		WHY="pg_lsclusters reports $CL online"; return 1
	fi
	data=$(pg_lsclusters -h 2>/dev/null | awk -v c="$CL" "\$2 == c { print \$6 }")
	if [ -n "$data" ]; then
		data=$(readlink -f "$data")
		if [ -s "$data/postmaster.pid" ]; then
			pid=$(head -1 "$data/postmaster.pid")
			if [ -n "$pid" ] && [ "$(cat "/proc/$pid/comm" 2>/dev/null)" = postgres ]; then
				WHY="postmaster $pid is alive"; return 1
			fi
		fi
		# A postmaster killed with -9 leaves its backends running, and they
		# can still commit; each one works in the data directory.
		for p in $(pgrep -u postgres 2>/dev/null || true); do
			if [ "$(readlink -f "/proc/$p/cwd" 2>/dev/null)" = "$data" ]; then
				WHY="postgres process $p still runs in $data"; return 1
			fi
		done
	fi
	for h in /var/run/postgresql 127.0.0.1 "$THIS_BIND_IP"; do
		rc=0; pg_isready -q -h "$h" -p "$PORT" >/dev/null 2>&1 || rc=$?
		[ "$rc" -eq 2 ] || { WHY="something answers on $h:$PORT"; return 1; }
	done
}
# The units that hold a key are held rather than stopped while the database
# changes hands, when they can follow it (ExecReload, from this release on):
# frozen, they write nothing and forget nothing. Stopped, they would have to be
# given their key again, and whatever keeps it may be down.
holds() { [ "$(systemctl show "$1" -p CanReload --value 2>/dev/null)" = yes ] && systemctl is-active --quiet "$1"; }
frozen() { [ "$(systemctl show "$1" -p FreezerState --value 2>/dev/null)" = frozen ]; }
# Only one that has started, which its admin listener shows: it opens after the keys
# did. One that is still starting holds nothing yet, and is stopped.
started() {
	case $1 in *keyringd* ) lp=${KEYRING_ADMIN_PORT:-18091} ;; * ) lp=9465 ;; esac
	wait_http "http://$THIS_BIND_IP:$lp/live" 3
}
hold() {
	holds "$1" || return 1
	if ! frozen "$1"; then
		started "$1" || return 1
		systemctl freeze "$1" >/dev/null 2>&1 || return 1
	fi
	frozen "$1"
}
# follow: a held unit reads its DSN file again before anything else it does, and
# says so in its journal. The signal waits for it while it is frozen.
follow() {
	since=$(date +%s)
	systemctl kill -s HUP --kill-whom=main "$1" || return 1
	! frozen "$1" || systemctl thaw "$1" || return 1
	# It says so once its pool has moved. A database promoted a moment ago may
	# refuse the first try, so it is asked again.
	n=0; until journalctl -u "$1" --since "@$since" -o cat --no-pager | grep -q "SIGHUP: on the database"; do
		n=$((n + 1)); [ $n -lt 90 ] || { journalctl -u "$1" --since "@$since" -o cat --no-pager | tail -n 5 >&2; return 1; }
		[ $((n % 20)) -ne 0 ] || systemctl kill -s HUP --kill-whom=main "$1" || return 1
		sleep 1
	done
	echo "followed: $1 is on the new primary, with the keys it held"
}
start_units() {
	# A copy of the certificate that a power cut emptied keeps a service down.
	case $UNITS in
		*keyringd* ) tls_for /var/lib/keyring keyvault:keyvault ;;
		* ) tls_for /etc/xogta/custody tok:tok ;;
	esac
	for u in $HOLD; do if frozen "$u"; then systemctl thaw "$u"; fi; done
	# A restart (after rejoin) is for the units that hold nothing.
	if [ "${START_VERB:-start}" = restart ]; then
		for u in $UNITS; do
			case " $HOLD " in *" $u "* ) if holds "$u"; then continue; fi ;; esac
			systemctl restart "$u"
		done
	else
		systemctl start $UNITS
	fi
	for p in $READY_PORTS; do
		wait_http "http://$THIS_BIND_IP:$p/ready" 120 || fail "nothing ready on $THIS_BIND_IP:$p"
	done
}
case $ACT in
state )
	if pg_lsclusters -h 2>/dev/null | awk -v c="$CL" "\$2 == c && \$4 ~ /^online/" | grep -q .; then
		case $(q "SELECT pg_is_in_recovery()") in t ) echo standby ;; f ) echo primary ;; * ) echo down ;; esac
	else
		echo down
	fi ;;
fence )
	# The services first, so nothing writes while the database changes hands.
	# Neither half reports success it has not checked: the exit status of a
	# stop is only a hint, what is still running afterwards is the answer.
	if [ -n "$UNITS" ]; then
		stopped="" held=""
		for u in $UNITS; do
			case " $HOLD " in *" $u "* ) if hold "$u"; then held="$held $u"; continue; fi ;; esac
			systemctl stop "$u" >/dev/null 2>&1 || true
			if systemctl is-active --quiet "$u"; then fail "$u is still active after systemctl stop"; fi
			stopped="$stopped $u"
		done
		[ -z "$stopped" ] || echo "stopped:$stopped"
		[ -z "$held" ] || echo "held, with the keys they opened at start:$held"
	fi
	if [ -n "$CL" ]; then
		pg_ctlcluster "$PG_VERSION" "$CL" stop -m fast >/dev/null 2>&1 ||
			pg_ctlcluster "$PG_VERSION" "$CL" stop -m immediate >/dev/null 2>&1 || true
		n=0; until pg_down; do
			n=$((n + 1)); [ $n -lt 15 ] || fail "$CL is not verifiably stopped: $WHY"; sleep 1
		done
		echo "fenced: $CL is down (no live postmaster, no postgres process in its data directory, nothing answers on port $PORT)"
	fi ;;
promote )
	# Already the primary when an interrupted promote is being finished.
	[ "$(q "SELECT pg_is_in_recovery()")" = f ] || pg_ctlcluster "$PG_VERSION" "$CL" promote >/dev/null
	n=0; until [ "$(q "SELECT pg_is_in_recovery()")" = f ]; do
		n=$((n + 1)); [ $n -lt 60 ] || fail "$CL did not leave recovery"; sleep 1
	done
	# A promoted standby serves the estate certificate, answers on the
	# private address, and admits its new standby and (when the services are
	# on another host) the vault application role, all over TLS.
	pg_tls "$CL"
	conf=/etc/postgresql/$PG_VERSION/$CL/conf.d/40-xogta-promoted.conf
	if [ "$PEER" != 127.0.0.1 ]; then
		printf "listen_addresses = '"'"'localhost,%s'"'"'\n" "$THIS_BIND_IP" | put_file "$conf" 0644
	else
		put_file "$conf" 0644 </dev/null
	fi
	hba=/etc/postgresql/$PG_VERSION/$CL/pg_hba.conf
	sed -i "/# xogta promoted/,\$d" "$hba"
	{
		printf "# xogta promoted\n"
		printf "host replication replicator 127.0.0.1/32 scram-sha-256\n"
		[ "$PEER" = 127.0.0.1 ] || printf "hostssl replication replicator %s/32 scram-sha-256\n" "$PEER"
		[ -z "$APP_FROM" ] || printf "hostssl %s %s %s/32 scram-sha-256\n" "$DB" "$APPROLE" "$APP_FROM"
	} | add_to_file "$hba"
	pg_ctlcluster "$PG_VERSION" "$CL" restart >/dev/null
	q "SELECT 1 FROM pg_replication_slots WHERE slot_name='"'"'standby1'"'"'" | grep -q 1 ||
		q "SELECT pg_create_physical_replication_slot('"'"'standby1'"'"')" >/dev/null
	echo "promoted: $CL on $THIS_BIND_IP:$PORT is the primary" ;;
rebuild )
	. /etc/xogta/secrets.env
	eval "pass=\${${REPL_VAR}:-}"
	[ -n "$pass" ] || fail "secrets.env has no $REPL_VAR"
	PG_REPLACE_PRIMARY=yes
	pg_create_standby "$CL" "$PORT" "$PEER" "$PEERPORT" "$pass"
	# TLS too, so the local exporter (and an operator) can still read it.
	pg_tls "$CL"
	pg_ctlcluster "$PG_VERSION" "$CL" restart >/dev/null
	echo "rebuilt: $CL on $THIS_BIND_IP:$PORT follows $PEER:$PEERPORT" ;;
sync )
	pg_wait_attached "$PORT" 150 || fail "the rebuilt standby never attached"
	pg_enable_sync "$CL" "$PORT"
	pg_wait_sync "$PORT" 120 || fail "the rebuilt standby attached but is not synchronous"
	echo "synchronous: standby1 on $CL" ;;
repoint )
	for f in $DSN_FILES; do
		[ -s "$f" ] || fail "no DSN file $f"
		sed "s#@[^/@]*/#@$DSN_HOST:$DSN_PORT/#" "$f" | put_file "$f" "$(stat -c %a "$f")" "$(stat -c %U:%G "$f")"
	done
	# Held, or already going after a try that stopped here: either way it has to
	# say that it moved. One that is not running reads the file when it starts.
	for u in $HOLD; do
		if frozen "$u" || holds "$u"; then follow "$u" || fail "$u did not follow the database; it says why in its journal"; fi
	done
	if [ -n "$READY_PORTS" ]; then
		start_units
		echo "repointed: the vault uses $DSN_HOST:$DSN_PORT and is ready"
	else
		# No standby: custody refuses to start and the keyring to mint until
		# one is synchronous, so readiness is not waited for here.
		systemctl start $UNITS || true
		echo "repointed: the vault uses $DSN_HOST:$DSN_PORT; it has no standby yet"
	fi ;;
start )
	start_units
	echo "started: $UNITS" ;;
record )
	cat "/etc/xogta/promote-$VAULT" 2>/dev/null || true ;;
begin )
	# On disk before anything is promoted.
	printf "%s\n" "$TO" | put_file "/etc/xogta/promote-$VAULT" 0644
	sync ;;
finish )
	rm -f "/etc/xogta/promote-$VAULT" ;;
attached )
	pg_wait_attached "$PORT" 5 ;;
fingerprint )
	# What the keys are checked by, read from this side: the vault id and the
	# first rows each key opens. The same on both sides, or the side that differs
	# would not open with the keys the other was checked with.
	q() { su postgres -c "psql -p $PORT -d $DB -qtAc \"$1\""; }
	case $DB in
	keyring )
		q "SELECT md5(string_agg(x, chr(10) ORDER BY x)) FROM (SELECT vault_id::text AS x FROM vault_state UNION ALL (SELECT subject_id || dek_version || md5(dek_ct) FROM subject WHERE dek_ct IS NOT NULL AND shredded_at IS NULL ORDER BY subject_id LIMIT 5) UNION ALL (SELECT subject_id || dek_version || md5(dek_ct) FROM retained_copy ORDER BY subject_id LIMIT 5)) s" ;;
	* )
		q "SELECT md5(string_agg(x, chr(10) ORDER BY x)) FROM (SELECT vault_id::text AS x FROM custody_vault UNION ALL SELECT generation::text || md5(check_hmac) FROM index_key_check UNION ALL (SELECT dek_version || md5(token) || md5(pan_ct) FROM vault ORDER BY token LIMIT 5)) s" ;;
	esac ;;
dsn )
	set -- $DSN_FILES
	sed -n "s#.*@\([^/@]*\)/.*#\1#p" "$1" | head -1 ;;
replication )
	q "SELECT application_name, client_addr, state, sync_state, replay_lag FROM pg_stat_replication" ;;
esac
sync # what changed here is on the disk before the next step elsewhere
'

# promote_on <public> <env assignments...>: run PROMOTE_SCRIPT on a host.
promote_on() {
	h=$1; shift
	printf '%s' "$PROMOTE_SCRIPT" | ssh -o ConnectTimeout=10 "$SSH_USER@$h" "env $* HOLD='$HOLD' sh -s"
}

# promote_sides <vault>: sets the two sides and what the vault host runs.
promote_sides() {
	vault=$1
	case $vault in
		custody )
			DB=tokenization APPROLE=tok_app REPL_VAR=CUSTODY_REPL_PASS
			UNITS="xogta-tok-gateway xogta-tok-tokenize xogta-tok-vaultsvc" HOLD=xogta-tok-vaultsvc
			START_UNITS="xogta-tok-vaultsvc xogta-tok-tokenize xogta-tok-gateway"
			DSN_FILES="/etc/xogta/custody/tokenize-dsn /etc/xogta/custody/vaultsvc-dsn"
			READY_PORTS="9465 9466 9464" ;;
		keyring )
			DB=keyring APPROLE=keyvault_app REPL_VAR=KEYRING_REPL_PASS
			UNITS="xogta-artio-keyringd" START_UNITS=$UNITS HOLD=$UNITS
			DSN_FILES=/etc/xogta/keyring/dsn
			READY_PORTS=${KEYRING_ADMIN_PORT:-18091} ;;
		* ) fail "which vault: custody or keyring" ;;
	esac
	VU=$(printf '%s' "$vault" | tr a-z A-Z)
	line=$(hosts_lines | awk -v r="$vault" '{ n = split($2, a, ","); for (i = 1; i <= n; i++) if (a[i] == r) { print; exit } }')
	[ -n "$line" ] || fail "no $vault host in $INVENTORY"
	set -- $line
	A_NAME=$1 A_PUB=$3 A_IP=$4 A_CL=$vault
	A_PORT=$(printf '%s\n' "$@" | sed -n "s/^${VU}_PG_PORT=//p"); A_PORT=${A_PORT:-5432}
	line=$(hosts_lines | awk -v w="STANDBY_OF=$vault" '$2 ~ /(^|,)standby(,|$)/ { for (i = 5; i <= NF; i++) if ($i == w) { print; exit } }')
	if [ -n "$line" ]; then
		set -- $line
		B_NAME=$1 B_PUB=$3 B_IP=$4
		B_PORT=$(printf '%s\n' "$@" | sed -n 's/^STANDBY_PG_PORT=//p'); B_PORT=${B_PORT:-5432}
	else
		# The pair shares the vault host: same host, loopback between them.
		B_NAME=$A_NAME B_PUB=$A_PUB B_IP=127.0.0.1
		B_PORT=$(hosts_lines | awk -v n="$A_NAME" '$1 == n' | tr ' ' '\n' | sed -n "s/^${VU}_PG_STANDBY_PORT=//p")
		B_PORT=${B_PORT:-5433}
	fi
	B_CL=${vault}_standby
	# Seen from the other side: a local pair talks over loopback.
	if [ "$B_IP" = 127.0.0.1 ]; then A_PEER_IP=127.0.0.1; else A_PEER_IP=$A_IP; fi
}

# dsn_side: which side the vault's DSN files name, A or B; empty when neither.
# dsn is left holding what they say.
dsn_side() {
	dsn=$(promote_on "$A_PUB" ACT=dsn DSN_FILES="'$DSN_FILES'") || fail "could not read the vault's DSN on $A_NAME"
	host=${dsn%:*} port=${dsn##*:}
	SIDE=""
	if [ "$B_IP" != 127.0.0.1 ] && [ "$host" = "$B_IP" ]; then SIDE=B
	elif [ "$port" = "$A_PORT" ]; then SIDE=A
	elif [ "$port" = "$B_PORT" ]; then SIDE=B
	fi
}

side_state() { promote_on "$1" ACT=state CL="$2" PORT="$3" 2>/dev/null || echo unreachable; }

# A note in $STATE/fence-audit.log, made before the action it records, so a
# forced promotion is on file even when what follows fails.
audit() {
	printf '%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${USER:-unknown}" "$*" >>"$STATE/fence-audit.log" ||
		fail "could not write $STATE/fence-audit.log; nothing has been changed"
	sync "$STATE/fence-audit.log"
}

cmd_promote() {
	load_inventory
	want="" down="" to=""
	usage="usage: estate.sh promote custody|keyring [--old-primary-is-down=powered-off|isolated] [--to=<cluster>]"
	for arg in "$@"; do
		case $arg in
			--to=* ) to=${arg#*=} ;;
			--old-primary-is-down=* ) down=${arg#*=} ;;
			-* ) fail "$usage" ;;
			* ) [ -z "$want" ] || fail "$usage"; want=$arg ;;
		esac
	done
	case $down in
		"" | powered-off | isolated ) ;;
		* ) fail "--old-primary-is-down takes powered-off or isolated: how the old primary was fenced" ;;
	esac
	promote_sides "$want"
	a=$(side_state "$A_PUB" "$A_CL" "$A_PORT")
	b=$(side_state "$B_PUB" "$B_CL" "$B_PORT")
	say "$vault: $A_NAME/$A_CL is $a, $B_NAME/$B_CL is $b"
	# An earlier promote that did not finish says where it was going. It is finished
	# first: taking the pair at face value would fail back to a half-built side.
	resume=""
	rec=$(promote_on "$A_PUB" ACT=record VAULT="$vault" 2>/dev/null) || rec=""
	case $rec in
		"" ) ;;
		"$A_CL" ) resume=A ;;
		"$B_CL" ) resume=B ;;
		* ) fail "$vault: /etc/xogta/promote-$vault on $A_NAME names '$rec', which is neither side" ;;
	esac
	if [ -n "$resume" ]; then
		[ -z "$to" ] || [ "$to" = "$rec" ] || fail "$vault: an earlier promote to $rec did not finish. Finish it (run without --to), and then promote again"
		say "$vault: an earlier promote to $rec stopped part-way; finishing it"
	elif [ -n "$to" ]; then
		case $to in
			"$A_CL" ) resume=A ;; "$B_CL" ) resume=B ;;
			* ) fail "$vault: --to is $A_CL (on $A_NAME) or $B_CL (on $B_NAME)" ;;
		esac
	elif [ "$a" != unreachable ]; then
		dsn_side
		case $a/$b in
			primary/standby | primary/down | primary/unreachable | down/standby ) uses=A ;;
			standby/primary | down/primary | standby/down | standby/unreachable ) uses=B ;;
			* ) uses=$SIDE ;; # refused below, for what it is
		esac
		if [ "$SIDE" != "$uses" ]; then
			fail "$vault: the vault's DSN names $dsn, which is not the primary, and no unfinished promote is recorded. Nothing has been changed.
  Say which side is to be the primary: estate.sh promote $vault --to=$A_CL (on $A_NAME) or --to=$B_CL (on $B_NAME)"
		fi
		if { [ "$a" = primary ] && [ "$b" = down ]; } || { [ "$b" = primary ] && [ "$a" = down ]; }; then
			fail "$vault: the primary has no standby to promote; run estate.sh rejoin $vault to rebuild the side that is down"
		fi
	fi
	if [ "$resume" = B ] || { [ -z "$resume" ] && [ "$b" = standby ]; }; then
		# Fail over: the standby side becomes the primary.
		N_NAME=$B_NAME N_PUB=$B_PUB N_CL=$B_CL N_PORT=$B_PORT N_IP=$B_IP
		O_NAME=$A_NAME O_PUB=$A_PUB O_CL=$A_CL O_PORT=$A_PORT O_STATE=$a O_PEER=$A_PEER_IP
		DSN_HOST=$B_IP; [ "$B_IP" = 127.0.0.1 ] && DSN_HOST=localhost
		APP_FROM=$A_IP; [ "$B_IP" = 127.0.0.1 ] && APP_FROM=""
	elif [ "$resume" = A ] || [ "$a" = standby ]; then
		# Fail back: the vault host's own cluster becomes the primary again.
		N_NAME=$A_NAME N_PUB=$A_PUB N_CL=$A_CL N_PORT=$A_PORT N_IP=$A_PEER_IP
		O_NAME=$B_NAME O_PUB=$B_PUB O_CL=$B_CL O_PORT=$B_PORT O_STATE=$b O_PEER=$B_IP
		DSN_HOST=localhost APP_FROM=""
	elif [ "$a" = primary ] && [ "$b" = primary ]; then
		fail "$vault: both sides are primaries; run estate.sh rejoin $vault to rebuild the one the vault does not use"
	else
		fail "$vault: neither side is a standby ($A_NAME $a, $B_NAME $b); nothing to promote"
	fi
	DSN_PORT=$N_PORT
	# The vault host is the old primary's host on a fail-over; on a fail-back
	# it is the new primary's and was reachable a moment ago.
	if [ "$O_STATE" = unreachable ]; then
		[ -n "$down" ] || fail "$vault: the old primary $O_NAME/$O_CL cannot be reached, so it cannot be stopped or checked.
  An unreachable host may still be taking writes; promoting now risks two primaries.
  Nothing has been changed. Fence $O_NAME yourself (power it off, or cut it from
  the network), then state how and run again:
    estate.sh promote $vault --old-primary-is-down=powered-off   # or =isolated
  The statement is recorded in $STATE/fence-audit.log."
		audit "promote $vault: $O_NAME/$O_CL unreachable, operator states it is $down; promoting $N_NAME/$N_CL without fencing it"
		warn "$O_NAME/$O_CL is unreachable; promoting on your statement that it is $down (recorded in $STATE/fence-audit.log)"
		if [ "$O_PUB" != "$A_PUB" ]; then
			step "$vault: hold or stop the vault services"
			promote_on "$A_PUB" ACT=fence CL="''" UNITS="'$UNITS'" ||
				fail "$vault: the services on $A_NAME did not stop; nothing has been promoted"
		fi
	else
		[ -z "$down" ] || fail "$vault: $O_NAME/$O_CL answers ($O_STATE), so it is fenced by stopping it, not by --old-primary-is-down; run without it"
		step "$vault: hold or stop the vault services, and fence the old primary"
		promote_on "$A_PUB" ACT=fence CL="''" UNITS="'$UNITS'" ||
			fail "$vault: the services on $A_NAME did not stop; nothing has been promoted"
		if ! promote_on "$O_PUB" ACT=fence CL="$O_CL" PORT="$O_PORT" UNITS="''"; then
			if [ "$(side_state "$O_PUB" "$O_CL" "$O_PORT")" = primary ]; then
				promote_on "$A_PUB" ACT=start UNITS="'$START_UNITS'" READY_PORTS="'$READY_PORTS'" ||
					warn "the services on $A_NAME did not come back; start them by hand"
				fail "$vault: $O_NAME/$O_CL could not be fenced and is still the primary; the services are back on it and nothing has been promoted"
			fi
			fail "$vault: $O_NAME/$O_CL could not be verified stopped; nothing has been promoted and the services on $A_NAME are held or stopped. Stop it, or power the host off and use --old-primary-is-down"
		fi
	fi
	if [ "$a" != unreachable ]; then
		promote_on "$A_PUB" ACT=begin VAULT="$vault" TO="$N_CL" || fail "$vault: could not record the promotion on $A_NAME; nothing has been promoted. The services are held or stopped; run estate.sh promote $vault again"
	fi
	step "$vault: promote $N_CL"
	promote_on "$N_PUB" ACT=promote CL="$N_CL" PORT="$N_PORT" PEER="$O_PEER" \
		DB="$DB" APPROLE="$APPROLE" APP_FROM="'$APP_FROM'" || fail "the promotion failed"
	if [ "$O_STATE" = unreachable ]; then
		if [ "$O_PUB" = "$A_PUB" ]; then
			warn "$vault: the vault host $A_NAME is the one that is down: when it is replaced, estate.sh push, estate.sh restore $vault and estate.sh install bring it back on $N_NAME/$N_CL"
			return 0
		fi
		step "$vault: point the services at the new primary"
		promote_on "$A_PUB" ACT=repoint DSN_FILES="'$DSN_FILES'" DSN_HOST="$DSN_HOST" DSN_PORT="$DSN_PORT" \
			UNITS="'$START_UNITS'" READY_PORTS="''" || fail "the services could not be repointed. Run estate.sh promote $vault again to finish"
		promote_on "$A_PUB" ACT=finish VAULT="$vault"
		warn "$vault has no standby: it does not mint until $O_NAME is back and estate.sh rejoin $vault has run"
		return 0
	fi
	step "$vault: rebuild $O_CL as the synchronous standby"
	if [ "$O_STATE" = standby ] && promote_on "$N_PUB" ACT=attached PORT="$N_PORT"; then
		say "$O_CL follows $N_CL already"
	else
		promote_on "$O_PUB" ACT=rebuild CL="$O_CL" PORT="$O_PORT" PEER="$N_IP" PEERPORT="$N_PORT" \
			REPL_VAR="$REPL_VAR" || fail "the rebuild of $O_CL failed; the vault's services are held or stopped. Run estate.sh promote $vault again to finish"
	fi
	promote_on "$N_PUB" ACT=sync CL="$N_CL" PORT="$N_PORT" || fail "the pair did not become synchronous; the vault's services are held or stopped. Run estate.sh promote $vault again to finish"
	step "$vault: point the services at the new primary"
	promote_on "$A_PUB" ACT=repoint DSN_FILES="'$DSN_FILES'" DSN_HOST="$DSN_HOST" DSN_PORT="$DSN_PORT" \
		UNITS="'$START_UNITS'" READY_PORTS="'$READY_PORTS'" || fail "the services are not confirmed on the new primary. Run estate.sh promote $vault again to finish"
	promote_on "$A_PUB" ACT=finish VAULT="$vault"
	cmd_replication_on "$N_PUB" "$N_PORT"
}

# cmd_rejoin <vault>: after a promote that could not fence the old primary,
# rebuild that side as the standby of the one the vault's DSN files name. The
# DSN files decide, not the database: a host that comes back after a forced
# promote may well start as a primary too, and it is the stale one.
cmd_rejoin() {
	load_inventory
	promote_sides "${1:-}"
	dsn_side
	if [ "$SIDE" = A ]; then
		N_NAME=$A_NAME N_PUB=$A_PUB N_CL=$A_CL N_PORT=$A_PORT N_IP=$A_PEER_IP
		O_NAME=$B_NAME O_PUB=$B_PUB O_CL=$B_CL O_PORT=$B_PORT
	elif [ "$SIDE" = B ]; then
		N_NAME=$B_NAME N_PUB=$B_PUB N_CL=$B_CL N_PORT=$B_PORT N_IP=$B_IP
		O_NAME=$A_NAME O_PUB=$A_PUB O_CL=$A_CL O_PORT=$A_PORT
	else
		fail "$vault: the DSN names $dsn, which is neither side"
	fi
	n=$(side_state "$N_PUB" "$N_CL" "$N_PORT")
	o=$(side_state "$O_PUB" "$O_CL" "$O_PORT")
	say "$vault: the vault uses $N_NAME/$N_CL ($n); $O_NAME/$O_CL is $o"
	rec=$(promote_on "$A_PUB" ACT=record VAULT="$vault") || fail "$vault: could not ask $A_NAME whether a promote is unfinished"
	if [ -n "$rec" ] || { [ "$n" != primary ] && [ "$o" = primary ]; }; then
		fail "$vault: an earlier promote stopped part-way; run estate.sh promote $vault again to finish it"
	fi
	[ "$n" = primary ] || fail "$vault: $N_NAME/$N_CL is $n, not a primary; nothing to rejoin to"
	[ "$o" != unreachable ] || fail "$vault: $O_NAME is still unreachable"
	if [ "$o" = standby ]; then
		promote_on "$N_PUB" ACT=sync CL="$N_CL" PORT="$N_PORT" || fail "$vault: $O_NAME/$O_CL is a standby and not synchronous"
		say "$vault: $O_NAME/$O_CL is a synchronous standby already"
		cmd_replication_on "$N_PUB" "$N_PORT"
		return 0
	fi
	audit "rejoin $vault: rebuilding $O_NAME/$O_CL ($o) as the standby of $N_NAME/$N_CL"
	step "$vault: fence $O_CL"
	promote_on "$O_PUB" ACT=fence CL="$O_CL" PORT="$O_PORT" UNITS="''" ||
		fail "$vault: $O_NAME/$O_CL could not be verified stopped; nothing has been rebuilt"
	step "$vault: rebuild $O_CL as the synchronous standby"
	promote_on "$O_PUB" ACT=rebuild CL="$O_CL" PORT="$O_PORT" PEER="$N_IP" PEERPORT="$N_PORT" \
		REPL_VAR="$REPL_VAR" || fail "the rebuild of $O_CL failed"
	promote_on "$N_PUB" ACT=sync CL="$N_CL" PORT="$N_PORT" || fail "the pair did not become synchronous"
	step "$vault: restart the services"
	promote_on "$A_PUB" ACT=start START_VERB=restart UNITS="'$START_UNITS'" READY_PORTS="'$READY_PORTS'" ||
		fail "the services did not come back"
	cmd_replication_on "$N_PUB" "$N_PORT"
}

cmd_replication_on() {
	step "pg_stat_replication on the primary (port $2)"
	promote_on "$1" ACT=replication CL=- PORT="$2"
}

cmd_replication() {
	load_inventory
	promote_sides "${1:-}"
	if [ "$(side_state "$A_PUB" "$A_CL" "$A_PORT")" = primary ]; then
		cmd_replication_on "$A_PUB" "$A_PORT"
	else
		cmd_replication_on "$B_PUB" "$B_PORT"
	fi
}

# --------------------------------------------------------------- key custody
#
# KEY_CUSTODY in the inventory says what keeps the vaults' keys: files, the
# default (the keyring's KEKs in hex files, custody's keys in its Vault's KV),
# or a KMS by the name the daemons give it. An estate is installed on files and
# moved, one vault at a time, new or old:
#
#   KEY_CUSTODY=vault-transit
#   KMS_DIR=./estate-kms                     # the identities; see below
#   KMS_KEY_KEYRING=transit/keyring-operational
#   KMS_KEY_KEYRING_RESTRICTED=transit/keyring-restricted
#   KMS_KEY_CUSTODY_INDEX=transit/custody-index
#   KMS_KEY_CUSTODY_DEK=transit/custody-dek
#
# KMS_DIR has a directory for each identity: keyring, custody-hmac and
# custody-vault for the services, custodian to wrap, and custody-rotate to read
# stored cards back once. Each holds kms.env, the KMS's address, CA and
# credential as VAR=value, and the files those name as @file. A service's goes to
# its host with push; the other two stay here and are lent for one "move", in
# the host's memory.
#
#   move     wraps the keys on the vault host and restarts it on them. A vault
#            that does not come up goes back by itself. The old copies stay.
#   check    asks the running vault what it made of its keys, and the standby
#            whether it holds the rows and the vault id they were checked by.
#   forget   check, on both sides, and then destroys the old copies on the host.
#   back     returns to the old copies while there are any.

# custody_sides <vault>: promote_sides, and which side is which now.
custody_sides() {
	promote_sides "$1"
	pside=$(side_state "$A_PUB" "$A_CL" "$A_PORT") sside=$(side_state "$B_PUB" "$B_CL" "$B_PORT")
}

# standby_has_the_rows: both sides give the same fingerprint, one of them a
# standby. A write between the two questions changes one answer, so it asks again.
standby_has_the_rows() {
	case $pside/$sside in
		primary/standby | standby/primary ) ;;
		* ) warn "$vault: $A_NAME/$A_CL is $pside and $B_NAME/$B_CL is $sside: there is no standby to check"; return 1 ;;
	esac
	for _ in 1 2 3 4 5; do
		one=$(promote_on "$A_PUB" ACT=fingerprint CL="$A_CL" PORT="$A_PORT" DB="$DB") || true
		two=$(promote_on "$B_PUB" ACT=fingerprint CL="$B_CL" PORT="$B_PORT" DB="$DB") || true
		if [ -n "$one" ] && [ "$one" = "$two" ]; then
			say "  standby: the same vault id and the same wrapped rows as the primary"
			return 0
		fi
		sleep 2
	done
	warn "$vault: the standby does not hold what the primary's keys were checked by"
	return 1
}

on_vault() { # on_vault <command>: the vault host's key-custody.sh
	ssh "$SSH_USER@$A_PUB" "sh /opt/xogta/$vault/current/role/key-custody.sh $1"
}

# take_back: the identities a move was lent, off the vault host.
take_back() {
	ssh -o ConnectTimeout=10 "$SSH_USER@$A_PUB" "rm -rf /run/xogta/kms-custodian /run/xogta/kms-rotate" </dev/null ||
		warn "$A_NAME: /run/xogta/kms-custodian and /run/xogta/kms-rotate may still be there. Remove them, or restart the host: they are in memory"
}

# keep_copy: what $A_NAME needs if it is lost, into $STATE: the wrapped keys, what
# says how to open them, and how it reaches its database. Never a key in the clear.
# A copy may be the only one there is, so it is never replaced by one of another
# vault, and one that differs is kept beside the new one, by the time it was put aside.
keep_copy() {
	copy="$STATE/$A_NAME/copy-$vault"
	id=$(on_vault id </dev/null) && [ -n "$id" ] || fail "$vault: $A_NAME does not say which vault it is; no copy was made, and the one in $copy stays"
	if [ -d "$copy" ] && [ "$(cat "$copy/vault-id" 2>/dev/null)" != "$id" ]; then
		fail "$vault: $copy is of vault $(cat "$copy/vault-id" 2>/dev/null || echo "(it does not say)"), and $A_NAME holds vault $id. Nothing was replaced: it may be the only copy of that vault's keys. If you no longer need them, move the directory away"
	fi
	rm -rf "${copy:?}.new"
	(umask 077; mkdir -p "$copy.new" && on_vault copy </dev/null >"$copy.new/tar" && tar -C "$copy.new" -xf "$copy.new/tar" && rm "$copy.new/tar" && printf '%s\n' "$id" >"$copy.new/vault-id") ||
		fail "$vault: could not copy what a lost $A_NAME would need; the copy in $copy stays"
	sync # it may be the only one, once the host is lost
	if [ -d "$copy" ]; then
		if diff -r "$copy" "$copy.new" >/dev/null; then rm -rf "${copy:?}.new"; return 0; fi
		mv "$copy" "$copy.$(date -u +%Y%m%dT%H%M%SZ)"
	fi
	mv "$copy.new" "$copy"
	sync "$STATE/$A_NAME"
}

# copy_digest: the digest of the wrapped keys in the copy, as the vault host's
# key-custody.sh makes it of its own.
copy_digest() {
	case $vault in
		keyring ) set -- etc/xogta/keyring-kms.env etc/xogta/keyring/kms ;;
		* ) set -- etc/xogta/custody-kms-hmac.env etc/xogta/custody-kms-vault.env etc/xogta/custody/keys ;;
	esac
	(
		cd "$STATE/$A_NAME/copy-$vault" || exit 1
		find "$@" -type f 2>/dev/null | LC_ALL=C sort | while read -r f; do
			printf '%s %s\n' "$f" "$(openssl dgst -sha256 -r <"$f" | cut -d' ' -f1)"
		done
	) | openssl dgst -sha256 -r | cut -d' ' -f1
}

# cmd_restore <vault>: a vault host that was lost and replaced. Its database went on
# at the standby, promoted; what the host itself had is in the copy.
cmd_restore() {
	load_inventory
	promote_sides "${1:-}"
	copy="$STATE/$A_NAME/copy-$vault"
	kept=$(find "$STATE/$A_NAME" -maxdepth 1 -name "copy-$vault.*" 2>/dev/null | sort | tail -n 1)
	[ -n "$(ls "$copy" 2>/dev/null)" ] || [ -z "$kept" ] || fail "$vault: there is no copy in $copy, and an older one in $kept. If that is the one to restore, rename it to $copy"
	[ -n "$(ls "$copy" 2>/dev/null)" ] || fail "$vault: there is no copy in $copy. Restore the files docs/ESTATE.md names from your own backup"
	first=${DSN_FILES%% *}
	ssh "$SSH_USER@$A_PUB" "test -d /etc/xogta/tls" </dev/null || fail "$A_NAME has nothing of the estate yet: run ONLY=$A_NAME sh estate.sh push first"
	! ssh "$SSH_USER@$A_PUB" "test -s $first || ls -d /etc/postgresql/*/$A_CL >/dev/null 2>&1" </dev/null ||
		fail "$A_NAME has a $vault already ($first or its cluster). Nothing has been changed; restore is for a host that has none"
	[ "$(side_state "$B_PUB" "$B_CL" "$B_PORT")" = primary ] || fail "$vault: $B_NAME/$B_CL is not the primary. If $A_NAME was lost, promote first: estate.sh promote $vault --old-primary-is-down=powered-off"
	step "$vault: what $A_NAME had, from $copy"
	COPYFILE_DISABLE=1 tar -C "$copy" --exclude='._*' -cf - etc | ssh "$SSH_USER@$A_PUB" "umask 077 && tar -C / --no-same-owner --no-overwrite-dir -xf - &&
		for f in $DSN_FILES; do sed -i 's#@[^/@]*/#@$B_IP:$B_PORT/#' \"\$f\" || exit 1; done; sync" || fail "$vault: could not restore to $A_NAME"
	audit "restore $vault: $A_NAME from $copy, on the database of $B_NAME/$B_CL"
	say "$vault: restored, on the database at $B_IP:$B_PORT"
	if [ -e "$copy/etc/xogta/keyring-kms.env" ] || [ -e "$copy/etc/xogta/custody-kms-hmac.env" ]; then
		say "Next: ONLY=$A_NAME sh estate.sh install"
	elif [ "$vault" = keyring ]; then
		say "The KEKs were hex files and are not in the copy: put kek and kek-restricted (and any prior list) from your backup into /etc/xogta/keyring on $A_NAME. Next: ONLY=$A_NAME sh estate.sh install"
	else
		say "The keys were in the Vault on $A_NAME and are not in the copy: put /var/lib/vault back from your backup. Next: ONLY=$A_NAME sh estate.sh install"
	fi
}

cmd_key_custody() {
	load_inventory
	usage="usage: estate.sh key-custody custody|keyring move|check|forget|back"
	case ${2:-} in move | check | forget | back ) ;; * ) fail "$usage" ;; esac
	custody_sides "${1:-}"
	case $2 in
	move )
		[ "${KEY_CUSTODY:-files}" != files ] || fail "the inventory has no KEY_CUSTODY; name the KMS first"
		[ -s "$KMS_DIR/custodian/kms.env" ] || fail "no $KMS_DIR/custodian/kms.env: the identity that may wrap"
		standby_has_the_rows || fail "$vault: nothing has been moved"
		audit "key-custody $vault move: to $KEY_CUSTODY"
		# Taken back however this ends, from before the first file is sent.
		trap take_back EXIT
		trap 'exit 130' INT
		trap 'exit 143' TERM HUP
		send_dir "$KMS_DIR/custodian" "$A_PUB" /run/xogta/kms-custodian
		if [ "$vault" = custody ] && [ -s "$KMS_DIR/custody-rotate/kms.env" ]; then
			send_dir "$KMS_DIR/custody-rotate" "$A_PUB" /run/xogta/kms-rotate
		fi
		rc=0; on_vault move </dev/null || rc=$?
		take_back
		trap - EXIT INT TERM HUP
		case $rc in
			0 ) ;;
			3 ) keep_copy; fail "$vault: the vault runs on the wrapped keys, which are the ones it had, and stored cards were not read back (above). Put that right and run check, or go back with: estate.sh key-custody $vault back" ;;
			* ) fail "$vault: the move did not finish; the vault is on the keys it had" ;;
		esac
		keep_copy
		standby_has_the_rows || warn "keep the old copies until \"estate.sh key-custody $vault check\" is clean"
		say "$vault: moved. When \"estate.sh key-custody $vault check\" is clean: estate.sh key-custody $vault forget" ;;
	check )
		on_vault check </dev/null && standby_has_the_rows || fail "$vault: not clean; keep the old copies"
		keep_copy
		say "$vault: clean, on the primary and the standby" ;;
	forget )
		on_vault check </dev/null && standby_has_the_rows || fail "$vault: not clean; the old copies stay"
		# From here on the wrapped keys are the only form of the keys, so they are in
		# two places first, and the vault host compares its own with this copy.
		keep_copy
		copied=$(copy_digest)
		audit "key-custody $vault forget: destroying the old copies on $A_NAME"
		if [ "$vault" = custody ]; then
			op="$STATE/$A_NAME/vault-operator.env"
			ids=$(for k in VAULT_INSTALLER_ROLE_ID VAULT_INSTALLER_SECRET_ID; do
				sed -n "s/^$k='\{0,1\}\([^']*\)'\{0,1\}\$/\1/p" "$op" 2>/dev/null
			done)
			[ "$(printf '%s\n' "$ids" | grep -c .)" = 2 ] || fail "$op does not hold the installer's AppRole; deleting from the KV needs it (restore it from your secure store)"
			printf '%s\n' "$ids" | on_vault "forget $copied"
		else
			on_vault "forget $copied" </dev/null
		fi || fail "$vault: the old copies were not all destroyed" ;;
	back )
		audit "key-custody $vault back"
		on_vault back </dev/null || fail "$vault: could not go back" ;;
	esac
}

case ${1:-} in
	init )    shift; cmd_init "$@" ;;
	push )    shift; cmd_push "$@" ;;
	install ) shift; cmd_install "$@" ;;
	status )  shift; cmd_status "$@" ;;
	up )      shift; cmd_init; load_inventory; vaults_in_place; cmd_push; cmd_install; cmd_status; cmd_verify ;;
	verify )  shift; cmd_verify "$@" ;;
	unseal )  shift; cmd_unseal "$@" ;;
	harvest ) shift; cmd_harvest "$@" ;;
	watch )   shift; cmd_watch "$@" ;;
	promote ) shift; cmd_promote "$@" ;;
	rejoin )  shift; cmd_rejoin "$@" ;;
	replication ) shift; cmd_replication "$@" ;;
	key-custody ) shift; cmd_key_custody "$@" ;;
	restore ) shift; cmd_restore "$@" ;;
	reveal )  shift; cmd_reveal "$@" ;;
	reveal-upstream ) shift; cmd_reveal_upstream "$@" ;;
	job )     shift; cmd_job "$@" ;;
	pause )   shift; cmd_pause pause ;;
	resume )  shift; cmd_pause resume ;;
	api )     shift; cmd_api "$@" ;;
	signed-bundle ) shift; cmd_signed_bundle "$@" ;;
	* ) sed -n '2,61p' "$0"; exit 2 ;;
esac
