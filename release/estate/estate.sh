#!/bin/sh
# Bring up an estate across several hosts, from this machine.
#
#   sh estate.sh init      issue the CA, the certificates, the keys, the config
#   sh estate.sh push      copy each host its release and its configuration
#   sh estate.sh install   run install.sh on each host, in dependency order
#   sh estate.sh status    ask each host what it is running
#   sh estate.sh verify    check each host holds only its roles' secrets, and that each vault is in order. With
#                          --whole-log it reads all of the vaults' logs since their last checkpoints, and not the ends
#   sh estate.sh unseal    unseal the custody host's Vault (VAULT_UNSEAL=manual)
#   sh estate.sh harvest   copy every log, metric and artifact to this machine
#   sh estate.sh promote custody|keyring [--old-primary-is-down=powered-off|isolated] [--with-rows-missing=<cluster>]
#                          fail a vault's database over to its standby (see
#                          "promote" below); run it again to fail back
#   sh estate.sh restore custody|keyring [--through=previous]
#                          give a replaced vault host back what it needs, before
#                          its install (docs/ESTATE.md, "Losing a vault host")
#   sh estate.sh rejoin custody|keyring
#                          rebuild the side the vault does not use as its
#                          synchronous standby (after a forced promote)
#   sh estate.sh backup-keys keyring --for <certificate> --fingerprint <SHA-256>
#                          a copy of the keyring's keys, encrypted on its host for
#                          the holder of that certificate (see "backup-keys" below)
#   sh estate.sh keyring-dumps [target | logins <directory> | run | check <directory> |
#                          open <directory> --key <private key> [--to <new directory>] |
#                          opened <word> | gone <id> [--by <who>] | restored [--by <who>]]
#                          the keyring's daily dumps: what is kept, and what their
#                          target and whoever can open them need (see "keyring-dumps")
#   sh estate.sh replication custody|keyring
#                          pg_stat_replication as the vault's primary sees it
#   sh estate.sh key-custody custody|keyring <command>
#                          a vault's keys in a KMS: move them into one, check,
#                          switch to another with its approver's signature, go
#                          back, rotate (without a command: what there is)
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
#   sh estate.sh renew-store-credentials
#                          new S3 credentials for the object store; it names the
#                          hosts to push and install for them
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
			# The disks an install may format, for this host alone (lib.sh, "storage").
			for (j = 5; j <= NF; j++) if ($j ~ /^DISKS=/) {
				m = split(substr($j, 7), d, ",")
				for (i = 1; i <= m; i++) if (d[i] !~ /^\/dev\/disk\/by-id\/[A-Za-z0-9._:+@-]+$/ || d[i] ~ /-part[0-9]+$/) {
					printf "host %s: DISKS takes whole disks as /dev/disk/by-id/<name>, separated by commas, and not %s\n", $1, d[i]; bad = 1
				} else if (d[i] in disk_of) {
					printf "%s is in DISKS of %s and of %s: a disk is one host\047s alone, and each would format it\n", d[i], disk_of[d[i]], $1; bad = 1
				} else disk_of[d[i]] = $1
				where = ((("," $2 ",") ~ /,(keyring|custody|standby),/) ? 1 : 0) + ((("," $2 ",") ~ /,source,/) ? 1 : 0) + ((("," $2 ",") ~ /,target,/) ? 1 : 0)
				if (where != 1) { printf "host %s: DISKS is for a host with one data directory, and the roles %s have %d. Mount the disks where you want them yourself, and leave DISKS out\n", $1, $2, where; bad = 1 }
			}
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
	DISKS=""
	# shellcheck disable=SC1090 # $INVENTORY is the operator's inventory file (INVENTORY, default ./estate.inventory), named at run time
	. "$INVENTORY"
	[ -z "$DISKS" ] || fail "DISKS stands by itself in $INVENTORY. It names the disks of one host that an install may format, so it goes on the line of that host"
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
# An empty ONLY is a name that was not set, and not every host.
[ -z "${ONLY+set}" ] || [ -n "$(printf '%s' "$ONLY" | tr -d ' ')" ] || fail "ONLY is there and empty. Name the hosts, or leave it out for all of them. Nothing was done"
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

# on_disk <path>...: what this machine keeps for the estate, on its disk and not only on
# its way there. On a Mac sync does not wait for the drive, and F_FULLFSYNC does.
on_disk() {
	if [ "$(uname)" = Darwin ] && command -v python3 >/dev/null 2>&1; then
		python3 -c 'import fcntl, os, sys
for p in sys.argv[1:]:
    fd = os.open(p, os.O_RDONLY)
    fcntl.fcntl(fd, fcntl.F_FULLFSYNC)
    os.close(fd)' "$@"
	else
		sync "$@"
	fi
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
	check_dumps # which looks that its certificate is none of these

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
	# So can the daily dumps of the keyring. Whoever restores one needs this to know it for ours.
	[ -z "${KEYRING_DUMPS_TO:-}" ] || grep -q '^KEYRING_DUMPS_SECRET=' "$STATE/secrets.env" || printf 'KEYRING_DUMPS_SECRET=%s\n' "$(openssl rand -hex 32)" >>"$STATE/secrets.env"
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
	# The keys and certificates made here are the only ones.
	on_disk "$STATE"/* "$STATE"/*/* "$STATE"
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
	if has_role "$roles" keyring || has_role "$roles" custody; then
		kms_digests | ssh "$SSH_USER@$public" 'umask 022; cat >/etc/xogta/kms-known.new && mv -fT /etc/xogta/kms-known.new /etc/xogta/kms-known' || fail "$name: could not say how the logins to the KMSs are"
	fi
	push_alerts "$name" "$roles" "$public"
	push_dumps "$name" "$roles" "$public" "$extras"
	# lib.sh's address_before_interface, for a host installed by a release
	# without it: this restarts nothing, and an install restarts the database.
	ssh "$SSH_USER@$public" "printf '# Written by the Artio estate installer: listen on the estate address before its interface is up.\nnet.ipv4.ip_nonlocal_bind = 1\n' \
		>/etc/xogta/.62-xogta-address.new && sync /etc/xogta/.62-xogta-address.new && mv -f /etc/xogta/.62-xogta-address.new /etc/sysctl.d/62-xogta-address.conf && sysctl -q -w net.ipv4.ip_nonlocal_bind=1" ||
		fail "$name: net.ipv4.ip_nonlocal_bind cannot be set; after a restart its services would miss the estate address"
	ssh "$SSH_USER@$public" "chmod 600 /etc/xogta/secrets.env /etc/xogta/tls/host.key; \
		[ -f /etc/xogta/wg.key ] && chmod 600 /etc/xogta/wg.key; sync"
}

# kms_digests: a digest of each file of the logins in KMS_DIR that says where a KMS is and by which CA. No login.
# The names are those of kms_plain in lib.sh.
kms_digests() {
	for kk_e in "$KMS_DIR"/*/*/kms.env; do
		[ -f "$kk_e" ] || continue
		for kk_f in kms.env $(sed -nE 's/^(VAULT_CACERT|RANGER_KMS_CACERT|AWS_CA_BUNDLE|AZURE_KMS_CACERT|GOOGLE_KMS_CACERT|KRB5_CONFIG)=@([^/]+)$/\2/p' "$kk_e") \
			$(kk_g=$(sed -n 's/^GOOGLE_APPLICATION_CREDENTIALS=@\([^/]*\)$/\1/p' "$kk_e"); [ -z "$kk_g" ] || ! tr -d '\n' <"$(dirname "$kk_e")/$kk_g" 2>/dev/null | grep -qE '"type"[[:space:]]*:[[:space:]]*"external_account"' || printf '%s\n' "$kk_g"); do
			[ ! -f "$(dirname "$kk_e")/$kk_f" ] || openssl dgst -sha256 -r <"$(dirname "$kk_e")/$kk_f" | cut -d' ' -f1
		done
	done | sort -u
}

# send_dir <directory> <public> <remote directory>: its files, over ssh's stdin,
# readable by root alone until a role gives them to a service.
send_dir() {
	COPYFILE_DISABLE=1 tar -C "$1" --exclude='._*' -cf - . | ssh "$SSH_USER@$2" "
		${SEND_ONLY_IF:-true} && umask 077 && mkdir -p '$3' && tar -C '$3' --no-same-owner -xf - && chmod 0700 '$3' && find '$3' -type f -exec chmod 0400 {} +" ||
		fail "could not send $1"
}

# check_dumps: who gets the keyring's daily dumps, and who can open them. Neither is a guess: a
# target is known by its host key, and the certificate by its fingerprint.
check_dumps() {
	[ -n "${KEYRING_DUMPS_FOR:-}${KEYRING_DUMPS_TO:-}${KEYRING_DUMPS_FINGERPRINT:-}" ] || return 0
	[ -n "${KEYRING_DUMPS_FOR:-}" ] && [ -n "${KEYRING_DUMPS_FINGERPRINT:-}" ] && [ -n "${KEYRING_DUMPS_TO:-}" ] || fail "the keyring's daily dumps need KEYRING_DUMPS_FOR (a certificate), KEYRING_DUMPS_FINGERPRINT (its SHA-256 fingerprint, as its holder reads it to you) and KEYRING_DUMPS_TO. See docs/ESTATE.md, \"The keyring's day\""
	[ -n "$(role_addr keyring)" ] || fail "KEYRING_DUMPS_TO is set, and no host has the keyring role"
	case ${KEYRING_DAY:-02:30} in [01][0-9]:[0-5][0-9] | 2[0-3]:[0-5][0-9] ) ;; * ) fail "KEYRING_DAY is a time of the day in UTC, such as 02:30" ;; esac
	(cert_for "$KEYRING_DUMPS_FOR" "$KEYRING_DUMPS_FINGERPRINT" >/dev/null) || exit 1
	cd_n=0
	while read -r cd_t cd_kind cd_key cd_more <&3; do
		[ -n "$cd_t" ] || continue
		printf '%s\n' "$cd_t" | grep -qE '^[a-z_][a-z0-9_-]*@[A-Za-z0-9.-]+(:[0-9]+)?$' && [ -n "$cd_key" ] && [ -z "$cd_more" ] && printf '%s %s\n' "$cd_kind" "$cd_key" | grep -qE '^(ssh-ed25519|ecdsa-sha2-nistp256|ssh-rsa) [A-Za-z0-9+/=]+$' ||
			fail "KEYRING_DUMPS_TO takes a line for each target, user@host[:port] and its host key, as in /etc/ssh/ssh_host_ed25519_key.pub there: dumps@backup.example ssh-ed25519 AAAA..."
		cd_h=${cd_t#*@} cd_n=$((cd_n + 1)); cd_h=${cd_h%:*}
		! hosts_lines | awk '$2 ~ /(^|,)(keyring|standby|custody)(,|$)/ { print $3; print $4 }' | grep -qxF "$cd_h" || fail "$cd_t is a host of a vault. A dump there is lost with it"
	done 3<<-X
		$KEYRING_DUMPS_TO
	X
	[ "$cd_n" -le 2 ] || fail "KEYRING_DUMPS_TO takes one or two targets"
	[ "$cd_n" = 2 ] || warn "the keyring's dumps go to one target alone. If it is lost, so are all of them: name a second one in KEYRING_DUMPS_TO"
	same_holder "$KEYRING_DUMPS_FINGERPRINT" ""
}
# same_holder <fingerprint of the dumps' certificate> <that of a copy of the KEKs, or "">: a warning when both
# are one: a dump has every person's key wrapped, and the KEKs open them.
same_holder() {
	sh_d=$(printf '%s' "$1" | tr -d ': ' | tr A-F a-f) sh_k=$(printf '%s' "$2" | tr -d ': ' | tr A-F a-f)
	[ -n "$sh_d" ] || return 0
	if [ "$sh_k" = "$sh_d" ] || { [ -z "$sh_k" ] && grep -qs "keyring: a copy of its keys, .*fingerprint $sh_d" "$STATE/fence-audit.log"; }; then
		warn "the keyring's daily dumps and a copy of its KEKs are encrypted for the same certificate. Whoever has its private key can open everybody's data alone, erased people's too for 30 days. Give the dumps to somebody else than the KEKs"
	fi
}
# push_dumps <host> <roles> <public> <extras>: to both hosts of the keyring, as either can have the
# primary.
push_dumps() {
	if has_role "$2" keyring; then :; elif has_role "$2" standby; then case " $4 " in *" STANDBY_OF=keyring "* ) ;; * ) return 0 ;; esac; else return 0; fi
	if [ -z "${KEYRING_DUMPS_TO:-}" ]; then
		ssh "$SSH_USER@$3" "rm -f /etc/xogta/keyring-day/targets /etc/xogta/keyring-day/for.pem /etc/xogta/keyring-day/secret" </dev/null || fail "$1: could not take away what the keyring's day needs"
		return 0
	fi
	pd=$(mktemp -d); printf '%s\n' "$KEYRING_DUMPS_TO" | awk 'NF { print $1, $2, $3 }' >"$pd/targets"
	cert_for "$KEYRING_DUMPS_FOR" "$KEYRING_DUMPS_FINGERPRINT" >"$pd/for.pem" || { rm -r "$pd"; exit 1; }
	sed -n 's/^KEYRING_DUMPS_SECRET=//p' "$STATE/secrets.env" | tr -d '\n' >"$pd/secret"; echo "${KEYRING_DAY:-02:30}" >"$pd/time"
	send_dir "$pd" "$3" /etc/xogta/keyring-day; rm -r "$pd"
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
		# gone at reboot), under a name of this command's own: install.sh puts it in its
		# place when no other install is at work there, and it is removed however the
		# install ends. Every other role gets nothing on stdin.
		opfile=/dev/null
		prelude="" collector="" op_own=""
		if [ "$role" = custody ]; then
			[ -r "$STATE/$name/vault-operator.env" ] && opfile="$STATE/$name/vault-operator.env"
			prelude="install -d -m 0700 /run/xogta && (umask 077; cat >/run/xogta/vault-operator.env.\$\$) &&"
			op_own="/run/xogta/vault-operator.env.\$\$"
			# A Vault made in this install waits for its key to be taken before it is used.
			(while :; do sleep 5; collect_vault_handoff "$name" "$public" quiet; done) &
			collector=$!
		fi
		# Asked again here, by the shell whose own command line names install.sh: lending makes
		# its directory and then looks for that, so of the two one always sees the other.
		beside=""
		case $role in keyring | custody )
			beside="if test -d /run/xogta/key-custody-$role; then echo 'error: a key-custody command of $role has begun on this host. Nothing was installed here. When it has ended: estate.sh key-custody $role clear, and install again'; exit 1; fi;" ;;
		esac
		# The exit status is written to a file because it would otherwise be
		# lost to the pipe: sed's status is the pipeline's, so a role that
		# failed used to leave "estate.sh install" reporting success.
		{
			rc=0
			ssh -o StrictHostKeyChecking=accept-new "$SSH_USER@$public" \
				"$beside $prelude ${op_own:+XOGTA_OPERATOR_FROM=$op_own} sh /opt/xogta/release/install.sh --role $role \
				 --archive /opt/xogta/release/$archive \
				 --checksums /opt/xogta/release/SHA256SUMS; rc=\$?; \
				 ${op_own:+rm -f $op_own;} sync; exit \$rc" <"$opfile" 2>&1 || rc=$?
			echo "$rc" >"$STATE/.install-rc.$name.$role"
		} | tee "$STATE/.install-log.$name.$role" | sed "s/^/[$name $role] /"
		# Collected even when the install failed: a Vault initialised by a
		# run that then stopped has its only unseal key in the handoff.
		if [ -n "$collector" ]; then
			kill "$collector" 2>/dev/null || true
			wait "$collector" 2>/dev/null || true
			# What opens a Vault that is in use is with nobody else: not a warning.
			collect_vault_handoff "$name" "$public" || echo 1 >"$STATE/.install-rc.$name.$role"
		fi
		[ "$(cat "$STATE/.install-rc.$name.$role")" = 0 ] || tell_other "$name" "$role"
	done
}

# tell_other <name> <role>: the two halves of a vault wait for each other. When one has
# failed, the other is told, and does not wait its ten minutes for it.
tell_other() {
	for v in keyring custody; do
		[ -n "$(role_addr "$v")" ] || continue
		(
			promote_sides "$v"
			case $2 in "$v" ) [ "$A_NAME" = "$1" ] && to=$B_PUB ;; standby ) [ "$B_NAME" = "$1" ] && to=$A_PUB ;; * ) false ;; esac || exit 0
			ssh "$SSH_USER@$to" "mkdir -p /run/xogta && echo 'the $2 role on $1 failed, and this one waits for it; see its output' >/run/xogta/failed-$v" </dev/null
		) || true
	done
}

# collect_vault_handoff <name> <public>: what the custody role hands the
# operator (Vault's unseal key, and the installer AppRole it issued before
# revoking the root token) moved from the host's /run into
# $STATE/<name>/vault-operator.env, and removed from the host.
collect_vault_handoff() {
	h=/run/xogta/vault-handoff.env
	# It is whole when it has the installer's credential, which comes last.
	ssh "$SSH_USER@$public" "test -s $h && { [ -z '${3:-}' ] || grep -q VAULT_INSTALLER_SECRET_ID $h; }" 2>/dev/null || return 0
	kept="$STATE/$1/vault-operator.env"
	if ! (
		umask 077
		ssh "$SSH_USER@$public" "cat $h" >"$kept.handoff" || exit 1
		# Another unseal key is another Vault's. What is here may be all that opens the one before,
		# or a backup of it, so it stays, and nothing of it goes into the new file.
		if [ -r "$kept" ] && [ "$(grep '^VAULT_UNSEAL_KEY=' "$kept")" != "$(grep '^VAULT_UNSEAL_KEY=' "$kept.handoff")" ]; then
			older="$kept.$(date -u +%Y%m%dT%H%M%SZ)"
			[ ! -e "$older" ] && mv "$kept" "$older" && on_disk "$older" || exit 1
			warn "$1: this is another Vault than the one before. What opens that one is in $older. Keep it as long as you have a backup of that Vault: nothing else opens it"
		fi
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
		warn "$1: could not collect $h, which has the only unseal key of its Vault and is in memory there. Do not restart that host. Copy the file to $kept, and run the install again"
		return 1
	fi
	# On this machine's disk before the host's copy goes: there is no other.
	on_disk "$kept.new"
	mv -f "$kept.new" "$kept"
	rm -f "$kept.handoff"
	on_disk "$STATE/$1"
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

# vaults_in_place: ends an install that would put a vault's database at risk, before
# any host is touched. An install makes the vault host's cluster the primary and its
# standby a copy of it, so it is for a pair that is that way round, or for hosts that hold
# nothing yet. And for a vault whose services use a primary on the other host, after a
# failover or a restore. Those go in $following: there the vault host's cluster is the
# standby, and it is the other side that waits for it.
vaults_in_place() {
	following=""
	for v in keyring custody; do
		[ -n "$(role_addr "$v")" ] || continue
		promote_sides "$v"
		[ -n "$(install_lines | awk -v a="$A_NAME" -v b="$B_NAME" '$1 == a || $1 == b')" ] || continue
		pair_state "$v"
		# Its dump and an install do not go together, on whichever host it is. Asked of both before anything is changed on one.
		if [ "$v" = keyring ]; then
			for vp_s in A B; do
				vp_day=$(ask_side $vp_s ACT=day) || continue # what does not answer is said of its database
				! printf '%s\n' "$vp_day" | grep -qx at-work || fail "$v: its day, the clean-up and the dump, is at work on $(of $vp_s NAME). Nothing has been installed. Run this again when it has ended; estate.sh verify says so. If this cannot wait, stop it there: systemctl stop xogta-keyring-day. There is no dump of that day then, and the targets keep the ones they have"
			done
		fi
		case $CAN in
			new )
				kept=$(find "$STATE/$A_NAME" -maxdepth 1 -name "copy-$v*" 2>/dev/null | sort | tail -n 1)
				[ -z "$kept" ] || [ "$(of A opened)" = no ] ||
					fail "$v: $A_NAME holds no vault, and $kept is of one it had. Nothing has been installed. If that vault is to come back, its database has to: bring $B_NAME back, or see docs/ESTATE.md. For a new vault, move every $STATE/$A_NAME/copy-$v* away" ;;
			*settle* | ok* )
				if [ "$V" = B ] && [ "$USED" = B ] && [ "$A_IS" != primary ] && [ "$(of B up)" = yes ] && [ "$B_PUB" != "$A_PUB" ]; then
					following="$following $v"
				elif [ "$V" = B ] && [ "$B_PUB" = "$A_PUB" ]; then
					case $CAN in ok* ) d_first="" ;; * ) d_first="estate.sh rejoin $v, then " ;; esac
					fail "$v: the vault failed over to $B_CL, which shares its host. Nothing has been installed. Run ${d_first}estate.sh promote $v to fail back, and then this again"
				elif [ "$V" = B ] || [ "$B_IS" = primary ] || { [ "$USED" != A ] && [ -n "$dsn" ]; }; then
					fail "$v: $SAY. Nothing has been installed. $WAY, and then this again"
				fi
				! copied_again || in_the_run "$B_NAME" ||
					fail "$v: $(at B) has other log than $(at A), with no row in it, and has to be copied again. Nothing has been installed: $B_NAME is not in ONLY. Run estate.sh rejoin $v, and then this again" ;;
			* ) fail "$v: $SAY. Nothing has been installed. $WAY$([ "$LOOK$CAN" != yes ] && [ "$CAN" != forced ] || echo ". To install the rest of the estate without this vault, leave $A_NAME and $B_NAME out with ONLY")" ;;
		esac
	done
}
# copied_again: whether pair_state found a standby whose log is not the primary's to its
# end, and that has no commit of its own.
copied_again() {
	[ "$V" = A ] && [ "$B_IS" = standby ] && [ "$(more B)" = 0 ] &&
		{ [ "$SAME" != yes ] || [ "$(later "$(of A end)" "$(of B end)")" != "$(of A end)" ]; }
}
in_the_run() { [ -n "$(install_lines | awk -v h="$1" '$1 == h')" ]; }
# gates_renew: the gate of a standby that this install comes to runs by this release before any role begins. The two hosts
# of a vault are installed at once, and the primary's takes the standby's connection away before the standby's role is that far.
gates_renew() {
	[ -n "$RELEASE_LIB" ] || RELEASE_LIB=$(release_lib) || exit 1
	gr_done=" "
	for v in keyring custody; do
		[ -n "$(role_addr "$v")" ] || continue
		promote_sides "$v"
		for gr_h in "$A_NAME $A_PUB" "$B_NAME $B_PUB"; do
			in_the_run "${gr_h% *}" || continue
			case $gr_done in *" ${gr_h#* } "* ) continue ;; esac
			gr_done="$gr_done${gr_h#* } "
			printf 'set -eu; umask 077; here=$(mktemp); trap "rm -f $here" EXIT\ncat >"$here" <<'"'"'XOGTA_LIB'"'"'\n%s\nXOGTA_LIB\n. "$here"; gate_renew "$here"\n' "$RELEASE_LIB" |
				ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_USER@${gr_h#* }" "sh -s" >/dev/null || fail "$v: the gate of a standby on ${gr_h% *} was not brought up to this release (above). Nothing has been installed. Run this again"
		done
	done
}
# vaults_begin: what an install that never opened a vault left on its standby's host goes.
vaults_begin() {
	for v in keyring custody; do
		[ -n "$(role_addr "$v")" ] || continue
		promote_sides "$v"
		[ -n "$(install_lines | awk -v a="$A_NAME" -v b="$B_NAME" '$1 == a || $1 == b')" ] || continue
		for h_ in "$A_PUB" "$B_PUB"; do ssh -o StrictHostKeyChecking=accept-new "$SSH_USER@$h_" "rm -f /run/xogta/failed-$v" </dev/null || true; done
		pair_state "$v"
		# Shown now: once the primary goes on, the role on that host could not tell any more.
		if copied_again; then
			audit "$v: $(at B) has no commit that $(at A) lacks, and other log; it is set aside, and copied again"
			side B ACT=aside || fail "$v: $(at B) could not be set aside"
			continue
		fi
		[ "$CAN" = new ] && [ "$B_IS" != none ] || continue
		case $v in keyring ) d_t="subject retained_copy" ;; * ) d_t="vault pan_index" ;; esac
		side B ACT=clear DB="$DB" TABLES="'$d_t'" || fail "$v: $B_NAME was not cleared"
	done
}

# disks_apart: that no disk an install may format is on two hosts, whatever its name there:
# by the WWN where both hosts know it, or else by the serial number (same_disk in lib.sh). A
# host that this run does not install, and that does not answer, does not stop it.
disks_apart() {
	da=$(hosts_lines | awk '{ for (j = 5; j <= NF; j++) if ($j ~ /^DISKS=/) print $1, $3, substr($j, 7) }' | while read -r da_name da_pub da_disks; do
		ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_USER@$da_pub" "for d in $(printf '%s' "$da_disks" | tr ',' ' '); do
			r=\$(readlink -f \$d); [ -b \"\$r\" ] || { echo \"$da_name|\$d|missing|\"; continue; }; n=\${r##*/}
			w=\$(lsblk -dnro WWN \$r); [ -n \"\$w\" ] || w=\$(cat /sys/class/block/\$n/wwid /sys/class/block/\$n/device/wwid 2>/dev/null | head -n 1)
			echo \"$da_name|\$d|\$w|\$(lsblk -dnro SERIAL \$r)\"
		done" </dev/null || echo "$da_name|unreachable||"
	done | grep '^[^| ]*|[^|]*|.*|') || da=""
	[ -n "$da" ] || return 0
	for da_name in $(printf '%s\n' "$da" | awk -F'|' '$2 == "unreachable" { print $1 }'); do
		[ -n "${ONLY:-}" ] || fail "$da_name does not say which disks it has, and DISKS names some of them. Nothing has been installed"
		case " $ONLY " in *" $da_name "* ) fail "$da_name does not say which disks it has, and DISKS names some of them. Nothing has been installed" ;; esac
		warn "$da_name does not answer, so its disks were not compared with those of $ONLY. If they share storage, make sure that no disk is named for both"
	done
	da=$(printf '%s\n' "$da" | awk -F'|' '
		function trim(v) { gsub(/^[ \t]+|[ \t]+$/, "", v); return v }
		$2 == "unreachable" { next }
		$3 == "missing" { print "warning: " $2 " is not on " $1; next }
		{
			w = trim(tolower($3)); sub(/^0x/, "", w); sub(/^[a-z0-9]*\./, "", w); s = trim($4)
			if (w == "" && s == "") print "warning: " $2 " on " $1 " has neither a WWN nor a serial number, so it was not compared with the disks of other hosts"
			for (i = 1; i <= n; i++) {
				if (host[i] == $1) continue
				same = (w != "" && wwn[i] != "") ? (w == wwn[i]) : (s != "" && s == serial[i])
				if (same) print "  " name[i] " on " host[i] " and " $2 " on " $1
			}
			n++; host[n] = $1; name[n] = $2; wwn[n] = w; serial[n] = s
		}')
	printf '%s\n' "$da" | grep '^warning' >&2 || true
	da=$(printf '%s\n' "$da" | grep '^  ') || return 0
	fail "one disk is on two hosts, and each would format it. Nothing has been installed:
$da"
}

# no_key_command: no install while a key-custody command of that vault is at work, or was cut
# short: both change the units and the key sets. After vaults_in_place, which says what to do
# about a vault host that does not answer; one that this install leaves out is not asked.
no_key_command() {
	for vault in keyring custody; do
		[ -n "$(role_addr "$vault")" ] || continue
		promote_sides "$vault"
		in_the_run "$A_NAME" || continue
		nk=$(said "echo xogta-answer; if test -d $(lent); then echo xogta-there; cut -d' ' -f2- $(lent)/owner 2>/dev/null || true; fi") || fail "$A_NAME does not say whether a key-custody command of $vault is at work. Nothing has been installed"
		[ -z "$nk" ] || fail "$vault: a key-custody command is at work on $A_NAME, or was cut short: $(whose "$nk"). Nothing has been installed. When it has ended: estate.sh key-custody $vault clear"
	done
}

# agents_free <what is so by now>: ends an install that would upgrade Orchestra's host while an Agent from before v1.7.0 has a job at work, on whichever
# host, also one that is not in ONLY. The upgrade takes its way to the bus, and it would run that job a second time (lib.sh, "an Orchestra Agent").
agents_free() {
	[ -n "$(install_lines | awk '$2 ~ /(^|,)orchestra(,|$)/')" ] || return 0
	[ -n "$RELEASE_LIB" ] || RELEASE_LIB=$(release_lib) || exit 1
	af_busy="" af_early=""
	for af_a in $(agent_names); do
		af_said=$(printf 'set -eu\n%s\nagent_says\n' "$RELEASE_LIB" | ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_USER@$(hosts_lines | awk -v a="$af_a" '$1 == a { print $3 }')" "sh -s" 2>"$STATE/.asked") &&
			[ "$(printf '%s\n' "$af_said" | tail -n 1)" = end ] ||
			fail "$af_a, which has an Agent, does not say whether a job runs there: $(grep -v '^$' "$STATE/.asked" | tail -n 1 | plain). $1. Bring it up, or take it out of the inventory, and run this again"
		# By the line, and never by the name: that can be of signs which are not shown.
		af_j=$(printf '%s\n' "$af_said" | sed -n 's/^job //p' | plain | sed 's/^[ .]*$/one whose name cannot be shown/' | paste -sd, - | sed 's/,/, /g')
		! printf '%s\n' "$af_said" | grep -q '^job ' || af_busy="${af_busy:+$af_busy; }$af_j on $af_a"
		! printf '%s\n' "$af_said" | grep -qx early || af_early="$af_early $af_a"
	done
	[ -z "$af_busy" ] || fail "a job is at work: $af_busy. The Agent there is from before v1.7.0, and would run it a second time from its start once Orchestra's host is upgraded, so that a load that appends has its rows twice. $1. Run sh estate.sh pause, again until none runs, and then this again: without the pause a schedule can start one at any moment"
	[ -z "$af_early" ] || say "no job is at work on$af_early. The Agent there is from before v1.7.0: unless you have paused the jobs, one that a schedule starts from now on, until Orchestra's host is upgraded, is run twice. sh estate.sh pause, before the install, prevents that"
}

cmd_install() {
	load_inventory
	known_hosts_prime
	disks_apart
	vaults_in_place
	no_key_command
	agents_free "Nothing has been installed"
	began=$(date -u +%Y%m%dT%H%M%SZ)
	gates_renew
	vaults_begin
	rm -f "$STATE"/.install-rc.* "$STATE"/.install-log.*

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
				promote_on "$B_PUB" ACT=sync CL="$B_CL" PORT="$B_PORT" OF_VAULT="$v" >"$STATE/.install-sync.$v" 2>&1 && break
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
	# Once more, as the hosts before this one can take a while, and one can have begun since.
	agents_free "Orchestra and the Agents are as they were; the hosts that came before them are installed"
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
	# What replaced standbys left goes, or is named, once the vaults have shown they work.
	if [ -z "$failed" ]; then
		for v in keyring custody; do
			[ -n "$(role_addr "$v")" ] || continue
			promote_sides "$v"
			[ -n "$(install_lines | awk -v a="$A_NAME" -v b="$B_NAME" '$1 == a || $1 == b')" ] || continue
			in_sync_at_the_end "$v"
			# Everything is installed; what is said of a vault does not keep the rest from it.
			(pair_state "$v"; case $CAN in ok* ) N=$V; copies_after "$began" ;; * ) warn "$v: $SAY. $WAY" ;; esac) ||
				warn "$v: it is installed, and whether its two sides are in order could not be read (above). Run estate.sh verify"
		done
	fi
	if [ -z "$failed" ] && [ -n "$(install_lines | awk '$2 ~ /(^|,)(agent|orchestra)(,|$)/')" ]; then register_agents; fi
	if [ -n "$failed" ]; then
		# The last thing said is why: what each of them ended with.
		for f in $failed; do
			printf '\n== %s failed\n' "$f" >&2
			grep -v '^[[:space:]]*$' "$STATE/.install-log.$f" | tail -n 4 | sed 's/^/   /' >&2
		done
		rm -f "$STATE"/.install-log.*
		fail "install failed on:$failed (host.role; above is how each of them ended)"
	fi
	rm -f "$STATE"/.install-log.*
	say "every role installed"
}

# in_sync_at_the_end <vault>: that its standby is in sync when an install ends. Where a gate was put in, twice: on some
# hosts the standby's Postgres was restarted once more some seconds later.
in_sync_at_the_end() {
	is_new=""
	for is_try in 1 2; do
		for is_s in A B; do
			is_said=$(ask_side $is_s ACT=in-sync VAULT="$1") ||
				warn "$1: $(of $is_s NAME) was asked for two minutes after the install whether the vault's standby is in sync, and it is not seen to be$(why_asked). Until it is, the vault takes nobody new. estate.sh verify says how the pair is"
			case $is_said in *gate-put-in* ) is_new=yes ;; esac
		done
		[ "$is_try$is_new" = 1yes ] || break
		say "$1: its standby is behind a gate now; looking once more in 20 seconds whether it is in sync"
		sleep 20
	done
	for is_s in A B; do
		printf '%s\nown_upgrades\n' "$OWN_UPGRADES" | ssh -o ConnectTimeout=10 "$SSH_USER@$(of $is_s PUB)" "sh -s" 2>/dev/null | sed "s/^ */  $(of $is_s NAME)  /" || true
	done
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
		if ssh -o ConnectTimeout=10 "$SSH_USER@$(agent_public "$a")" "cat /etc/xogta/agent/signing-key.pub.pem" >"$pub.got" 2>/dev/null </dev/null &&
			openssl pkey -pubin -in "$pub.got" -pubout -out "$pub.new" 2>/dev/null; then # the key, and nothing beside it
			rm -f "$pub.got"
			[ ! -s "$pub" ] || cmp -s "$pub" "$pub.new" || warn "$a signs with a new key; the last is kept as $pub.old"
			[ ! -s "$pub" ] || cmp -s "$pub" "$pub.new" || mv -f "$pub" "$pub.old"
			mv -f "$pub.new" "$pub"
		else
			rm -f "$pub.got" "$pub.new"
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

# cmd_renew_store: new S3 credentials, here. Every host that uses them, the
# target and the sources, gets them with a push and an install, and one that
# has not had its install yet is refused by the store. So it is not part of an
# upgrade: a source that is down that day would come back to loads that fail.
cmd_renew_store() {
	load_inventory
	[ -n "$(role_addr target)" ] || fail "no host has the target role: there is no object store"
	[ -r "$STATE/secrets.env" ] || fail "no $STATE/secrets.env; run: sh estate.sh init"
	(
		umask 077
		grep -v '^S3_ACCESS_KEY=\|^S3_SECRET_KEY=' "$STATE/secrets.env"
		printf 'S3_ACCESS_KEY=%s\nS3_SECRET_KEY=%s\n' "$(openssl rand -hex 10)" "$(openssl rand -hex 24)"
	) >"$STATE/secrets.env.new"
	chmod 600 "$STATE/secrets.env.new"; mv -f "$STATE/secrets.env.new" "$STATE/secrets.env"
	hosts_each write_host_secrets
	rs_hosts=$(hosts_lines | awk '$2 ~ /(^|,)(target|source)(,|$)/ { print $1 }' | paste -sd' ' -)
	say "new S3 credentials are in $STATE. They work once these hosts have them; pause the loads until then:"
	say "  ONLY=\"$rs_hosts\" sh estate.sh push && ONLY=\"$rs_hosts\" sh estate.sh install"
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

# unpack <archive> <directory>: of an archive that a host made, plain files and directories, by way of an empty directory.
unpack() {
	un_all=$(tar -tvzf "$1" 2>/dev/null) && ! printf '%s\n' "$un_all" | grep -q '^[^-d]' || return 1
	rm -rf "${2:?}/.unpacked"; mkdir "$2/.unpacked" || return 1
	un_rc=0; tar -xzf "$1" --no-same-owner -C "$2/.unpacked" 2>/dev/null && cp -R "$2/.unpacked/." "$2/" || un_rc=1
	rm -rf "$2/.unpacked"
	return "$un_rc"
}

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
		cursor="--after-cursor='$(tr -cd 'A-Za-z0-9=;' <"$dest/.journal-cursor")'"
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
	# lib.sh on stdin, for vault_sql: no tables are read as the superuser.
	release_lib | ssh "$SSH_USER@$public" '
		eval "$(cat)"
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
			[ -d "$d" ] || continue
			to="$t/config/pg/$(basename "$(dirname "$d")")-$(basename "$d")"; mkdir -p "$to"
			# These are files of postgres, and so are its logs below: read as that account.
			for f in "$d"postgresql.conf "$d"pg_hba.conf "$d"conf.d/*.conf; do [ ! -f "$f" ] || as_owner_of "$d" cat "$f" >"$to/$(basename "$f")" 2>/dev/null; done
		done
		# Postgres logs and the statistics that explain a run.
		for d in /srv/pg/postgresql/*/*/log /var/lib/postgresql/*/*/log; do
			[ -d "$d" ] && [ ! -L "${d%/log}" ] || continue # a link to one of the others
			to="$t/pglogs/$(echo "$d" | tr / _)"; mkdir -p "$to"
			# Without the lines that have people in them: parameters of statements, and rows and keys
			# that an error was about. A release before 1.0.0.104 let these into the log.
			# What goes on in the next line begins with a tab there. A password can be in a statement.
			with="DETAIL:  .*(arameters: |Failing row contains|Key [(])|ROLE .*PASSWORD"; : >"$t/left-out"
			for l in "$d"/*; do
				[ ! -f "$l" ] || as_owner_of "$d" cat "$l" | LC_ALL=C awk -v n="$t/left-out" "/$with/ { skip = 1; left++; next } /^\t/ && skip { next } { skip = 0; print } END { print left + 0 >>n }" >"$to/$(basename "$l")"
			done
			out=$(awk "{ n += \$1 } END { print n + 0 }" "$t/left-out"); rm "$t/left-out"
			[ "$out" = 0 ] || echo "  $d: $out lines with identifiers, keys, rows or passwords were left out. They are still in the files on that host"
		done
		for c in $(pg_lsclusters -h 2>/dev/null | awk "{print \$1, \$2, \$3}" | tr " " ":"); do
			v=${c%%:*}; rest=${c#*:}; cl=${rest%%:*}; port=${rest##*:}
			su postgres -c "psql -p $port -d postgres -qAtc \"SELECT name||chr(9)||setting FROM pg_settings\"" >"$t/pgstats/$cl-settings.tsv" 2>/dev/null
			su postgres -c "psql -p $port -d postgres -qAtc \"SELECT * FROM pg_stat_replication\"" >"$t/pgstats/$cl-replication.tsv" 2>/dev/null
			for db in keyring tokenization cards; do
				PG_VERSION=$v; vault_sql "$port" "$db" "SELECT relname||chr(9)||n_live_tup||chr(9)||pg_total_relation_size(relid) FROM pg_stat_user_tables" >"$t/pgstats/$cl-$db-tables.tsv" 2>/dev/null
				vault_sql "$port" "$db" "SELECT calls||chr(9)||total_exec_time||chr(9)||rows||chr(9)||left(query, 200) FROM pg_stat_statements WHERE query !~* \$\$password\$\$ ORDER BY total_exec_time DESC LIMIT 200" >"$t/pgstats/$cl-$db-statements.tsv" 2>/dev/null
			done
		done
		# Whatever the runs wrote: manifests, timings, stage output.
		[ -d /srv/xogta/results ] && cp -r /srv/xogta/results/. "$t/runs/" 2>/dev/null
		[ -d /srv/target/results ] && cp -r /srv/target/results/. "$t/runs/" 2>/dev/null
		find "$t" ! -type f ! -type d -delete
		tar czf /opt/xogta/harvest.tgz --hard-dereference -C "$t" . 2>/dev/null
		rm -rf "$t"
	' 2>/dev/null || true
	if scp -q "$SSH_USER@$public:/opt/xogta/harvest.tgz" "$dest/harvest-$stamp.tgz" 2>/dev/null; then
		unpack "$dest/harvest-$stamp.tgz" "$dest" && rm -f "$dest/harvest-$stamp.tgz" ||
			warn "$name: $dest/harvest-$stamp.tgz was not unpacked: it is not whole, or has something else in it than files and directories"
	fi
	ssh "$SSH_USER@$public" "rm -f /opt/xogta/harvest.tgz" 2>/dev/null || true

	# The control host also carries the metric series themselves. A snapshot is
	# consistent and small; scraping the API for every series would not be.
	if has_role "$roles" orchestra; then
		snap=$(ssh "$SSH_USER@$public" \
			"curl -s -XPOST http://$private:9090/api/v1/admin/tsdb/snapshot 2>/dev/null | sed -n 's/.*\"name\":\"\([^\"]*\)\".*/\1/p'" 2>/dev/null || true)
		# It goes into a command there, and Prometheus is no more than its account.
		case $snap in [!0-9]* | *[!A-Za-z0-9-]* ) warn "$name: Prometheus did not give the name of a snapshot"; snap="" ;; esac
		if [ -n "$snap" ]; then
			ssh "$SSH_USER@$public" "tar czf /opt/xogta/prom-snap.tgz -C /var/lib/prometheus/snapshots $snap 2>/dev/null || tar czf /opt/xogta/prom-snap.tgz -C /var/lib/prometheus/metrics2/snapshots $snap 2>/dev/null" || true
			scp -q "$SSH_USER@$public:/opt/xogta/prom-snap.tgz" "$dest/prometheus-$stamp.tgz" 2>/dev/null || true
			ssh "$SSH_USER@$public" "rm -f /opt/xogta/prom-snap.tgz" 2>/dev/null || true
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
			case \$img in '' | *[!A-Za-z0-9._:/@-]* ) echo 'error: the cluster does not say which image the Master has' >&2; exit 1 ;; esac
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
	new=$(mktemp -p /run)
	jq --argjson m "$B" 'with_entries(if .value.Name == "gateway" then .value.MaxRows = $m else . end)' "$p" >"$new"
	install -o tok -g tok -m 0600 "$new" "$p.new"; mv -fT "$p.new" "$p"; rm -f "$new"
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
for f in /run/xogta/vault-operator.env /run/xogta/vault-operator.env.* /run/xogta/vault-handoff.env /run/xogta/kv-reader /run/xogta/database-login; do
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
for v in keyring custody; do
	[ ! -e "/run/xogta/key-custody-$v" ] || bad="$bad a key-custody command of $v is running, or was cut short (estate.sh key-custody $v clear);"
	[ ! -e "/etc/xogta/$v/kms/active" ] || [ -s "/etc/xogta/$v-kms.env" ] || bad="$bad /etc/xogta/$v-kms.env is gone, which puts $v on its key set: it does not come up again after a restart. Do not restart it. Put the file back from estate-state, copy-$v;"
	[ ! -e "/etc/xogta/restore-$v.new" ] || bad="$bad /etc/xogta/restore-$v.new is of a restore that was cut short, and has logins to a KMS: run the restore again, or remove it;"
done
for d in /etc/xogta/keyring/kms /etc/xogta/custody/kms; do
	[ -d "$d" ] || continue
	# What is root'"'"'s its service reads through its group. A login is the service'"'"'s, and nobody else reads it.
	[ -z "$(find "$d" -type f \( -perm /037 -o -perm /040 ! -user root \) -print -quit)" ] || bad="$bad a file in $d is open to others;"
done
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

# keys_host: a vault host whose keys are in a KMS: whether it opens them, and whether the
# previous one does. The host asks the KMSs once an hour at most, however often this runs.
keys_host() {
	for v in keyring custody; do
		has_role "$2" "$v" || continue
		kh=$(ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_USER@$3" \
			"s=/opt/xogta/$v/current/role/key-custody.sh; if [ -r \$s ]; then sh \$s asked 2>&1; elif [ -e /etc/xogta/$v-kms.env ]; then echo 'an EARLIER RELEASE was installed over a vault whose keys are in a KMS, and knows nothing of them: install this release again'; false; fi; echo rc=\$?" 2>&1 </dev/null) || true
		printf '%s\n' "$kh" | sed -e '/^rc=/d' -e '/^$/d' -e "s/^/  $v: /"
		case $kh in *rc=0 ) ;; * ) echo "$v" >>"$STATE/.verify-failed" ;; esac
		case $kh in *"previous one: WARNING, not retired and "* ) warn "$v: THE PREVIOUS KMS DOES NOT OPEN THE KEYS (above). Without it there is no way back, and no key can be rotated" ;; esac
	done
}

# The vaults' databases, asked on their own hosts: one line for each cluster,
# and after "<-" what is wrong with it. A primary with no synchronous standby
# makes its vault refuse to mint, and one that does not listen on the estate
# address, which is how Postgres comes up when the address was not there yet,
# cannot get one.
PAIR_SCRIPT='
. /etc/xogta/estate.conf
bad=0
all=$(pg_lsclusters -h 2>/dev/null) || { [ -z "$(command -v pg_lsclusters)" ] || echo "  databases: pg_lsclusters fails  <- WHAT IS HERE IS NOT KNOWN"; exit 1; }
for c in $(printf "%s\n" "$all" | awk "\$2 ~ /^(keyring|custody)(_standby)?\$/ { print \$1 \":\" \$2 \":\" \$3 }"); do
	v=${c%%:*} rest=${c#*:}; cl=${rest%%:*} port=${rest#*:} wrong=""
	unit="postgresql@$v-$cl"
	got=$(su postgres -c "PGCONNECT_TIMEOUT=5 psql -p $port -d postgres -qtA -F \"|\"" 2>/dev/null <<"SQL"
SELECT pg_is_in_recovery(), replace(current_setting('\''listen_addresses'\''), '\'' '\'', '\'''\''),
	(SELECT string_agg(application_name || '\'' '\'' || coalesce(host(client_addr), '\''local'\'') || '\'' '\'' || sync_state, '\'', '\'') FROM pg_stat_replication WHERE state = '\''streaming'\''),
	(SELECT count(*) FROM pg_stat_replication WHERE state = '\''streaming'\'' AND sync_state IN ('\''sync'\'', '\''quorum'\'')),
	(SELECT status FROM pg_stat_wal_receiver LIMIT 1),
	(SELECT count(*) FROM pg_settings WHERE sourcefile LIKE '\''%/conf.d/%'\'')
SQL
	) || got=""
	IFS="|" read -r standby listen attached synced receiver ours <<EOF
$got
EOF
	case $standby in
		"" ) say="does not answer"; wrong="it is stopped, or does not start: journalctl -u $unit" ;;
		t ) say="standby, ${receiver:-not connected to its primary}"
			[ "$receiver" = streaming ] || wrong="it does not follow its primary, which cannot mint without it"
			if [ -e "/etc/xogta/gate-$cl.on" ]; then
				if ! systemctl is-active --quiet "xogta-standby-gate@$cl"; then
					wrong="${wrong:+$wrong; }THE UNIT OF ITS GATE DOES NOT RUN, so it could not connect again: systemctl start xogta-standby-gate@$cl"
				else
					state=$(cat "/run/xogta-gate/$cl.state" 2>/dev/null) || state="silent"
					case $receiver/$state in streaming/"NOT IN EFFECT"* | [!s]*/* | /* ) wrong="${wrong:+$wrong. }Its gate is $state" ;; esac
				fi
			else say="$say, WITHOUT A GATE: it follows any primary, one from an older image too, until this host is installed again"; fi ;;
		* ) say="primary, ${attached:-no standby attached}"
			[ "$synced" != 0 ] || wrong="NO SYNCHRONOUS STANDBY: the vault does not mint" ;;
	esac
	if [ -n "$standby" ]; then case ${ours:-0} in 0 )
		wrong="${wrong:+$wrong; }NONE OF THE SETTINGS IN /etc/postgresql/$v/$cl/conf.d IS IN FORCE, its address and TLS among them: run estate.sh install, which mends that" ;; esac; fi
	old=$(grep -alsE "DETAIL:  .*(arameters: .1 = |Failing row contains|Key [(])|ROLE .*PASSWORD .[0-9a-f]{8}" "$(readlink -f "/var/lib/postgresql/$v/$cl")"/log/* | xargs)
	[ -z "$old" ] || echo "  $cl: PEOPLE'\''S KEYS OR CARDS ARE IN ITS LOG, from before 1.0.0.104. Delete these files (docs/ESTATE.md, \"Logs of the databases\"): $old"
	room=$(df -Pk "$(readlink -f "/var/lib/postgresql/$v/$cl")" 2>/dev/null | awk "NR == 2 { print \$4, \$5 + 0, \$6 }") || room=""
	if [ -n "$room" ]; then
		left=${room%% *} full=${room#* }; on=${full#* } full=${full%% *}
		# A new piece of the log of Postgres is 16 MB. Without room for one it writes nothing.
		if [ "$left" -lt 16384 ]; then wrong="${wrong:+$wrong; }THE DISK UNDER $on IS FULL, so it can write nothing more. Make room there, or make the disk larger"
		elif [ "$full" -ge 90 ]; then echo "  $cl: WARNING, the disk under $on is $full% full, $((left / 1024)) MB are left. When it is full, the vault can write nothing more: make room there, or make the disk larger"; fi
	fi
	case ",$listen," in *",$THIS_BIND_IP,"* )
		ss -ltnH "sport = :$port" | awk "{ print \$4 }" | grep -qxF "$THIS_BIND_IP:$port" ||
			wrong="${wrong:+$wrong; }IT DOES NOT LISTEN on $THIS_BIND_IP:$port, so no other host reaches it: systemctl restart $unit" ;;
	esac
	echo "  database $cl: $say${wrong:+  <- $wrong}"
	[ -z "$wrong" ] || bad=1
	# At its start the keyring holds 100 bytes in memory for each person in its index file, and 640 for each
	# that came after the file was built, which an install does. So many can keep it from starting.
	# The login of the vault owns this database and can set a search_path for it. The superuser goes by its own.
	case $cl in keyring* )
		if [ -e /etc/systemd/system/xogta-artio-keyringd.service ]; then
			people=$(su postgres -c "PGOPTIONS='\''-c search_path=pg_catalog'\'' PGCONNECT_TIMEOUT=5 psql -p $port -d keyring -XqtA" 2>/dev/null <<"SQL"
SELECT reltuples::bigint FROM pg_catalog.pg_class WHERE relname = '\''subject'\'' AND relnamespace = '\''public'\''::pg_catalog.regnamespace
SQL
			) || people=""
			case $people in "" | *[!0-9]* ) ;; * )
				inside=0; [ ! -e /var/lib/keyring/resolve.idx ] || inside=$(($(wc -c </var/lib/keyring/resolve.idx)))
				later=$((people - inside / 100)); [ "$later" -gt 0 ] || later=0
				needs=$(((later * 640 + inside) / 1048576)) has=$(awk "/^MemTotal/ { print int(\$2 / 1024) }" /proc/meminfo)
				built=$((people / 10486)) # MB, when all of them are in the file
				if [ "$needs" -lt $((has / 2)) ]; then :
				elif [ "$built" -lt $((has / 2)) ]; then echo "  keyring: WARNING, about $later people came after its index file was built. At its next start it needs about $needs MB of memory for all of them, and this host has $has: it may not come up. Run estate.sh install in a quiet hour, which builds the file again: then it needs about $built"
				else echo "  keyring: WARNING, this host has too little memory for its people, about $people of them. At its next start the keyring needs about $needs MB, or $built with an index file that is built anew, and the host has $has: it may not come up. Give it more memory"; fi ;;
			esac
		fi ;;
	esac
	own=yes
done
[ -z "${own:-}" ] || own_upgrades
exit $bad
'

# OWN_UPGRADES: a line when that host installs package upgrades by itself. Artio changes nothing of that.
OWN_UPGRADES='
own_upgrades() {
	{ systemctl is-active --quiet apt-daily-upgrade.timer 2>/dev/null && apt-config dump APT::Periodic::Unattended-Upgrade 2>/dev/null | grep -q "\"[1-9]"; } || pgrep -f "[u]nattended-upgrade " >/dev/null || return 0
	echo "  its own package upgrades can restart Postgres at any time: a pause of some seconds, and not from Artio. docs/ESTATE.md, \"When a host upgrades its packages\""
}
'
# pair_host: one vault or standby host's databases. A host that does not answer
# has failed, too. For verify (PAIR_UNTIL) what a restart of Postgres would look like is asked again.
pair_host() {
	name=$1 roles=$2 public=$3
	case ",$roles," in *,keyring,* | *,custody,* | *,standby,* ) ;; * ) return 0 ;; esac
	while :; do
		rc=0
		out=$(printf '%s\n%s' "$OWN_UPGRADES" "$PAIR_SCRIPT" | ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_USER@$public" "sh -s" 2>/dev/null) || rc=$?
		[ "$rc" = 1 ] && [ "$(date +%s)" -lt "${PAIR_UNTIL:-0}" ] || break
		ph_not=$(printf '%s\n' "$out" | sed -n -e '/NO SYNCHRONOUS STANDBY/b say' -e '/it is stopped, or does not start/b say' -e '/it does not follow its primary/b say' -e b -e ':say' -e 's/^ *database \([^<]*\)  <- .*/\1/p' | paste -sd';' -)
		[ -n "$ph_not" ] || break
		[ "${ph_said:-}" = "$name" ] || echo "  $name  asks again, for up to a minute: $ph_not"
		ph_said=$name
		sleep 3
	done
	[ "$rc" = 255 ] && out="  databases: unreachable"
	printf '%s\n' "$out" | sed "s/^ */  $name  /"
	[ "$rc" = 0 ] || echo "$name" >>"$STATE/.verify-failed"
}

# release_host: which release each role of a host is, and whether that is the inventory's. In the
# middle of an upgrade the hosts differ, so it is no failure.
release_host() {
	# Our word begins each line, as a login can print something of its own.
	rh=$(ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_USER@$3" "for r in $(echo "$2" | tr , ' '); do v=\$(readlink /opt/xogta/\$r/current) || v=none; echo \"xogta-release \$r \${v##*/}\"; done" </dev/null 2>/dev/null) || rh=""
	for rh_r in $(echo "$2" | tr , ' '); do
		rh_v=$(printf '%s\n' "$rh" | awk -v r="$rh_r" '$1 == "xogta-release" && $2 == r && NF == 3 && $3 !~ /[^0-9A-Za-z._-]/ { v = $3 } END { print (v == "") ? "unknown" : v }')
		[ "$rh_v" = "$VERSION" ] && rh_not="" || rh_not="  <- the inventory has $VERSION"
		printf '  %-8s %-10s %s%s\n' "$1" "$rh_r" "$rh_v" "$rh_not"
	done
}

# What serves on a vault's host, asked there: a pair of databases in order says nothing of it.
# One line for each service that is not up and ready, with what its journal said last.
SERVE_SCRIPT='
. /etc/xogta/estate.conf
bad=0
for s in $SERVICES; do
	u=${s%%:*} p=${s#*:} n=0
	[ -e "/etc/systemd/system/$u.service" ] || continue # nothing of the vault is installed yet
	while :; do
		is=$(systemctl is-active "$u") && [ -z "$p" ] && break
		code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "http://$THIS_BIND_IP:$p/ready")
		[ "$is" != active ] || [ "$code" != 200 ] || break
		n=$((n + 1)) # it may have been started a moment ago
		if [ "$n" -gt 5 ]; then
			bad=1
			why=$(journalctl -u "$u" -n 100 -o cat --no-pager 2>/dev/null | grep -v "^\(Start\|Stop\|.*: \(Scheduled restart\|Main process\|Failed with\|Deactivated\|Consumed\)\)" | tail -n 1 | cut -c 1-300)
			echo "service $u: $is$([ "$is" != active ] || echo ", and not ready ($code)")  <- ${why:-journalctl -u $u says nothing}"
			break
		fi
		sleep "${READY_PAUSE:-2}"
	done
done
# That each is ready does not say that they understand each other: after a cut in the middle of an
# upgrade they can be of two releases. A look-up of a card goes through the gateway, tokenize and
# hmacsvc. It is a number for tests, writes nothing, and what comes back is not shown.
who=""; [ "$bad" != 0 ] || [ -z "$LOOKUP" ] || who=$(jq -r "[to_entries[] | select(.value.capabilities | index(\"api:lookup\")) | .key][0] // empty" /etc/xogta/custody/gw-principals.json) || who=""
is_word "${who:-none}" || { bad=1 who=""; echo "/etc/xogta/custody/gw-principals.json is not as Artio wrote it  <- estate.sh install of this host writes it anew"; }
if [ -n "$who" ]; then
	said=$(printf "authorization: Bearer %s\n" "$who" | curl -s --max-time 30 -w "\n%{http_code}" --cacert /etc/xogta/tls/ca.pem --cert /etc/xogta/tls/host.crt --key /etc/xogta/tls/host.key \
		-H content-type:application/json -H @- -d "{\"pans\":[\"4000000000000002\"]}" "https://$THIS_BIND_IP:${GATEWAY_PORT:-8443}/v1/lookup")
	code=$(printf "%s\n" "$said" | tail -n 1)
	[ "$code" = 200 ] || { bad=1; echo "custody: each service is ready, and a request through all of them is not answered ($code)  <- $(for u in gateway tokenize hmacsvc; do echo "$u: $(journalctl -u "xogta-tok-$u" -n 100 -o cat --no-pager 2>/dev/null | grep "ERROR\|error" | tail -n 1 | cut -c 1-160)"; done | grep ": ." | paste -sd" " -)"; }
fi
# What a service logs in with, and what the database has: sessions that are open go on when the two
# differ, and none can be opened.
for f in $DSNS; do
	[ -s "$f" ] || continue
	# The service can write that file, so nothing goes into the question but what the installer writes there.
	d=$(dsn_clean "$f") || { bad=1; echo "$f is not as Artio wrote it  <- estate.sh rejoin of this vault writes it anew. If nobody here changed it, somebody works as the account of the service: see docs/ESTATE.md, \"Files that a service'"'"'s account cannot change\""; continue; }
	d=${d#*://}; u=${d%%:*} d=${d#*:}; w=${d%%@*} d=${d#*@}; at=${d%%/*} d=${d#*/}
	case $(PGPASSWORD=$w PGCONNECT_TIMEOUT=5 psql -X "host=${at%:*} port=${at##*:} dbname=${d%%\?*} user=$u sslmode=require" -Atqc "SELECT 1" 2>&1 </dev/null) in *"password authentication failed"* )
		bad=1; echo "the password of $u in $f is not the one it has in the database  <- estate.sh install gives it a new one, when the database is on this host" ;;
	esac
done
exit $bad
'
serve_host() {
	name=$1 roles=$2 public=$3 services="" dsns="" lookup=""
	! has_role "$roles" keyring || dsns=/etc/xogta/keyring/dsn
	! has_role "$roles" custody || dsns="$dsns /etc/xogta/custody/vaultsvc-dsn"
	# One whose KMS does not open its keys is named above.
	if has_role "$roles" keyring; then case " $keys_bad " in *" keyring "* ) ;; * ) services="xogta-artio-keyringd:${KEYRING_ADMIN_PORT:-18091}" ;; esac; fi
	if has_role "$roles" custody; then case " $keys_bad " in *" custody "* ) ;; * ) lookup=yes services="$services xogta-tok-hmacsvc: xogta-tok-vaultsvc:9465 xogta-tok-tokenize:9466 xogta-tok-gateway:9464" ;; esac; fi
	[ -n "$dsns" ] || return 0
	rc=0
	[ -n "$RELEASE_LIB" ] || RELEASE_LIB=$(release_lib) || exit 1
	out=$(printf '%s\n%s' "$RELEASE_LIB" "$SERVE_SCRIPT" | ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_USER@$public" "SERVICES='$services' DSNS='$dsns' LOOKUP=$lookup sh -s" 2>/dev/null) || rc=$?
	[ "$rc" = 0 ] || { printf '%s\n' "${out:-it did not say whether its services are ready}" | sed "s/^/  $name  /"; echo "$name" >>"$STATE/.verify-failed"; }
}

# each_vault: whose each vault is, what to run when it is not in order, and the copies of
# it that are left.
each_vault() {
	for v in keyring custody; do
		[ -n "$(role_addr "$v")" ] || continue
		# One that cannot be told does not keep the other from being looked at.
		(one_vault "$v") || echo "$v" >>"$STATE/.verify-failed"
	done
}
one_vault() {
	# The whole log since the last checkpoint can be tens of GB after a load, on each side.
	[ "${WHOLE_LOG:-no}" = yes ] || LOG_END=yes
	pair_state "$1"
	case " ${ONLY:-$A_NAME} " in *" $A_NAME "* | *" $B_NAME "* ) ;; * ) return 0 ;; esac
	case $CAN in
		ok* )
			echo "  $1: $SAY"
			[ "$(of "$(other "$V")" read)" != end ] || echo "  $1: each piece of the log is there, and only its end was read. A piece that is damaged inside shows with estate.sh verify --whole-log"
			[ -n "$dsn" ] || { echo "  ->  Run estate.sh install$([ "$V" = A ] || echo ", which says to fail back first")"; echo "$1" >>"$STATE/.verify-failed"; } ;;
		* )
			echo "  $1: $SAY"; echo "$1" >>"$STATE/.verify-failed"
			case $(of A kind)$(of B kind) in *unreachable* | *unread* | none* ) ;; * ) v_a=$(apart); [ -z "$v_a" ] || echo "  ->  First: $v_a" ;; esac
			echo "  ->  ${WAY:-Run estate.sh install}" ;;
	esac
	list_copies
	[ "$1" != keyring ] || [ "$CAN" = new ] || { keys_backed_up; dumps_said; }
	[ "$1" != custody ] || [ "$CAN" = new ] || operator_holds
}
# operator_holds: what opens custody's Vault, and what an install works it with, are on
# this machine. An install that was cut can have left them with nobody, on a host that
# serves and looks well: until it restarts, with VAULT_UNSEAL=manual, or needs an install.
operator_holds() {
	o_f="$STATE/$A_NAME/vault-operator.env" o_no=""
	grep -q '^VAULT_UNSEAL_KEY=.' "$o_f" 2>/dev/null || o_no="unseal key"
	grep -q '^VAULT_INSTALLER_SECRET_ID=.' "$o_f" 2>/dev/null || o_no="${o_no:+$o_no and no }installer credential"
	[ -n "$o_no" ] || return 0
	echo "  custody: this machine holds no $o_no of the Vault on $A_NAME ($o_f)"
	o_rc=0; ssh -o ConnectTimeout=10 "$SSH_USER@$A_PUB" "test -s /etc/xogta/vault-unseal.cred || test -s /etc/xogta/vault-unseal.key" </dev/null 2>/dev/null || o_rc=$?
	if [ "$o_rc" = 0 ]; then
		echo "  ->  If your secure store has that file, put it back. Else run ONLY=$A_NAME estate.sh install: $A_NAME keeps the unseal key, and the install makes a credential with it and brings both here. Until then the only unseal key is on that host"
	elif [ "$o_rc" != 1 ]; then
		echo "  ->  Put that file back from your secure store. $A_NAME did not say whether it keeps the unseal key: do not restart it before it has. Run this again"
	else
		echo "  ->  Put that file back from your secure store. $A_NAME does not keep the unseal key: do not restart it, as nobody could open its Vault after that, nor any card"
	fi
	echo "$A_NAME" >>"$STATE/.verify-failed"
}

cmd_verify() {
	case "$*" in "" ) ;; --whole-log ) WHOLE_LOG=yes ;; * ) fail "usage: estate.sh verify [--whole-log]" ;; esac
	load_inventory
	step "each host holds only its roles' secrets"
	rm -f "$STATE/.verify-failed"
	hosts_each verify_host
	secrets_bad=""
	if [ -s "$STATE/.verify-failed" ]; then
		secrets_bad=$(paste -sd' ' - <"$STATE/.verify-failed")
		rm -f "$STATE/.verify-failed"
	else say "every host holds only its roles' secrets"; fi
	step "the release on each host"
	hosts_each release_host
	step "each vault's keys open, where a KMS keeps them"
	hosts_each keys_host
	keys_bad=""
	if [ -s "$STATE/.verify-failed" ]; then
		keys_bad=$(paste -sd' ' - <"$STATE/.verify-failed")
		rm -f "$STATE/.verify-failed"
	fi
	step "each vault's services are ready"
	hosts_each serve_host
	serve_bad=""
	if [ -s "$STATE/.verify-failed" ]; then
		serve_bad=$(paste -sd' ' - <"$STATE/.verify-failed")
		rm -f "$STATE/.verify-failed"
	else say "every service answers that it is ready"; fi
	step "each vault's database has its standby and listens on its address"
	PAIR_UNTIL=$(($(date +%s) + ${VERIFY_WAIT:-60})); hosts_each pair_host
	each_vault
	if [ -s "$STATE/.verify-failed" ]; then
		failed=$(paste -sd' ' - <"$STATE/.verify-failed")
		rm -f "$STATE/.verify-failed"
		fail "a vault's database is not as it should be: $failed (above, after the arrow)${serve_bad:+. Not serving: $serve_bad}${secrets_bad:+. The secrets check failed on: $secrets_bad}"
	fi
	[ -z "$secrets_bad" ] || fail "secrets check failed on: $secrets_bad${keys_bad:+. The keys were not opened in: $keys_bad}"
	[ -z "$serve_bad" ] || fail "a vault does not serve on: $serve_bad (above)${keys_bad:+. The keys were not opened in: $keys_bad}"
	[ -z "$keys_bad" ] || fail "a KMS does not open the keys of: $keys_bad (above). A vault that runs goes on, and does not come up again after a restart"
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
			[ ! -r $s ] || sh $s state '"'${KMS:-}'"' 2>/dev/null | sed "s/^/  $r /"
		done
		[ ! -e /etc/xogta/agent/agent.env ] ||
			echo "  agent: $(docker inspect -f "{{.State.Status}}, {{.State.Health.Status}}" xogta-orchestra-agent 2>/dev/null || echo "not running")"
		[ ! -e /etc/xogta/object-store.opened ] ||
			echo "  object store: its firewall rules had gone, and were loaded again at $(cat /etc/xogta/object-store.opened)  <- INSTALL THIS HOST NOW: what was put into the store in between works until then"
		[ "$(readlink /etc/systemd/system/xogta-seaweedfs.service 2>/dev/null)" != /dev/null ] ||
			echo "  object store: stopped, since the last install could not settle what is in it (/var/log/xogta/object-store.log)  <- NOT RUNNING"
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
			awk '\$2 == \"Failed\" { gone++; next }
			     { up++; r = 0; why = \"\"; for (i = 4; i <= NF; i++) { split(\$i, c, \",\"); r += c[1]; if (c[2] != \"\") why = c[2] }
			       bad = (\$3 != \"True\" && \$2 != \"Succeeded\") || why != \"\"
			       printf \"  pod %s %s ready=%s restarts=%d%s%s\\n\", \$1, \$2, \$3, r, (why != \"\" ? \" \" why : \"\"), (bad ? \"  <- NOT HEALTHY\" : \"\") }
			     END { if (gone) printf \"  %d pod(s) that k3s ended earlier (evicted, for a full disk say) and keeps listed; the next install clears them\\n\", gone
			           if (!up) print \"  no pod is running or starting  <- NOT HEALTHY\" }'
		code=\$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --cacert /etc/xogta/tls/ca.pem --cert /etc/xogta/tls/host.crt --key /etc/xogta/tls/host.key https://$2:$port/health/ready 2>/dev/null || true)
		echo \"  orchestra api https://$2:$port/health/ready: \${code:-no answer}\"
	" 2>/dev/null || say "  orchestra: unreachable"
}

cmd_status() {
	load_inventory
	hosts_each status_one
	step "vaults"
	each_vault
	rm -f "$STATE/.verify-failed"
}

# -------------------------------------------------------------------- promote
#
# A vault's database fails over to its standby, and the vault follows it.
#
# The vault services (artio-keyringd; custody's vaultsvc and tokenize) run on
# the vault host and reach Postgres through a DSN file. Each pair has two
# sides: A, the vault host's own cluster (<vault>, on <VAULT>_PG_PORT), and B, the
# standby's (<vault>_standby, on the standby host, or beside the primary on
# <VAULT>_PG_STANDBY_PORT when the inventory gives the vault no standby host).
# The services that hold a key are frozen while the database changes hands, not stopped,
# and then read their DSN file again (hold and follow, below): stopped, they would have to
# be given the key again by whatever keeps it, which may be down as well.
#
#
# pair_state reads what each side is from its files, and pair_decides says from that,
# and from nothing else, whose vault it is and what may be done: no note of an earlier
# run, and the DSN file only says what the services use now. So a command that was cut
# short leaves a state like any other, and rejoin goes on from it. The states are in
# test/pair-states.txt.
#
# Two things are done. settle makes one side the primary the vault uses and the other its
# synchronous standby. switch_to lets the other side take over, after both are shown to be
# one history and the old primary, stopped, to have nothing more; when that fails the old
# primary goes on. rejoin settles, promote switches, and install settles where the vault
# is on its own host. No side with a commit that the other lacks is given up by any of
# them: it is said what each has, and a person decides.
#
# A new copy is the whole database over the network: minutes for a rehearsal, longer for a
# vault holding hundreds of millions of keys, and the vault does not mint until it is done,
# because both vaults refuse to mint without a synchronous standby. That is the guarantee
# working, not a fault.
#
# Fencing fails closed. The old primary is stopped and then checked: no
# postmaster, no postgres process left in its data directory, nothing
# answering on its port.
# An old primary that cannot be reached cannot be checked, and an SSH timeout
# says nothing about whether its Postgres still takes writes, so promote
# refuses. The operator may fence it some other way (power it off, cut it from
# the network) and say so with --old-primary-is-down=powered-off|isolated; that
# statement is appended to $STATE/fence-audit.log before anything changes. The
# new primary then has no standby, so the vault does not mint until
# "estate.sh rejoin <vault>" has run with the host back.
#
# What it does not cover: losing the vault host itself. The services and
# custody's HashiCorp Vault live there only, so a dead vault host is restored
# (estate.sh restore) and installed against the promoted database.

# PROMOTE_SCRIPT runs on one side, as root, with ACT and the side's settings
# in the environment.
# shellcheck disable=SC2016 # PROMOTE_SCRIPT runs on the remote host, so its $ expansions must happen there; the single quotes are the point
PROMOTE_SCRIPT='
HOLD=${HOLD:-}
[ -z "${ANSWER:-}" ] || echo "$ANSWER"
[ ! -r /etc/xogta/estate.conf ] || . /etc/xogta/estate.conf
: "${PG_VERSION:=17}"
q() { su postgres -c "psql -d postgres -p $PORT -qtAc \"$1\"" 2>/dev/null; }
# cut_off: from here on this standby takes nothing from its primary.
cut_off() {
	auto=$(pg_data_of "$CL")/postgresql.auto.conf
	no_primary() { as_owner_of "$(dirname "$auto")" grep -v "^primary_conninfo = " "$auto"; echo "primary_conninfo = '"'"''"'"'"; }
	put_output "$auto" 0600 postgres:postgres no_primary
	! pg_down || return 0 # one that is stopped reads it when it starts
	pg_ctlcluster "$PG_VERSION" "$CL" reload >/dev/null
	n=0; until [ "$(q "SELECT count(*) FROM pg_stat_wal_receiver")" = 0 ]; do
		n=$((n + 1)); [ $n -lt 60 ] || fail "$CL is still connected to its primary"; sleep 0.5
	done
}
# pg_down: true only when cluster CL is verifiably not running. WHY says what
# is still there when it is not.
pg_down() {
	WHY=""
	all=$(pg_lsclusters -h 2>/dev/null) || { WHY="$(list_fails). So whether $CL runs is not known"; return 1; }
	if printf "%s\n" "$all" | awk -v c="$CL" "\$2 == c && \$4 !~ /^down/" | grep -q .; then
		WHY="pg_lsclusters reports $CL online"; return 1
	fi
	data=$(printf "%s\n" "$all" | awk -v c="$CL" "\$2 == c { print \$6 }")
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
		rc=0; pids=$(pgrep -u postgres 2>/dev/null) || rc=$?
		[ "$rc" -le 1 ] || { WHY="pgrep fails, so whether a postgres process still runs in $data is not known"; return 1; }
		for p in $pids; do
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
# side_dir: the data directory that is asked about: a cluster, or a copy.
side_dir() { if [ -n "${DIR:-}" ]; then echo "$DIR"; else pg_data_of "$CL"; fi; }
case $ACT in
facts )
	# A primary that is said to be lost and is not could write over the log while it is read. So the end of it
	# is enough only for a standby that was cut off, and what is found by it is on the disk before it is said.
	if [ "${LOST_PRIMARY:-}" != yes ]; then pg_facts "$CL"
	elif [ "$(q "SELECT pg_is_in_recovery()")" != t ]; then LOST_PRIMARY=""; pg_facts "$CL"
	else
		cut_off; echo cut=yes; is=$(pg_facts "$CL")
		fact() { printf "%s\n" "$is" | sed -n "s/^$1=//p" | tail -n 1; }
		[ "$(fact read)" != end ] || pg_judge "$CL" "$(fact tl)" "$(fact did)"
		printf "%s\n" "$is"
	fi
	set -- ${DSN_FILES:-}
	# One that is not as the installer writes it is for rejoin to write anew.
	[ $# = 0 ] || [ ! -s "$1" ] || if d=$(dsn_clean "$1"); then d=${d#*@}; echo "dsn=${d%%/*}"; else echo "dsn=a-DSN-that-was-changed"; fi ;;
here ) echo here ;;
as-it-is ) pg_from_here "$CL" ;; # what was judged stays until it is promoted (pg_judge)
copy-facts ) pg_dir_facts "$DIR" ;;
copies )
	all=$(pg_copies)
	for d in $all; do
		case $(basename "$d") in "$VAULT".* | "$VAULT"_standby.* ) echo "$d $(du -sh "$d" | cut -f1) $(date -u -d "@$(stat -c %Y "$d")" +%Y-%m-%d)" ;; esac
	done ;;
reach )
	# That nothing listens there yet is an answer too: the host is reached.
	perl -MIO::Socket::INET -e '"'"'my $s = new IO::Socket::INET("PeerAddr", $ARGV[0], "PeerPort", $ARGV[1], "Timeout", 4);
		print(($s || $!{ECONNREFUSED}) ? "reached\n" : "$!\n")'"'"' "$PEER" "$PEERPORT" ;;
remove ) pg_remove_copy "$DIR" "${BY:-}"; echo "removed: $DIR" ;;
deleted ) kd_deleted ;;
forget-place ) kd_forget "$PLACE" "$BY" ;;
forgotten ) forgotten() { grep -v "^$PLACE " "$KDS/deleted" || true; }; [ ! -e "$KDS/deleted" ] || put_output "$KDS/deleted" 0600 "" forgotten ;;
before-restore )
	# Places of another database server: a dump brings the names of the ones it was taken on.
	kd_rules "$CL"
	su postgres -c "psql -p $PORT -U $KD_OWNER -d keyring -XqAtc \"SELECT concat(kind, chr(58), name, chr(32), about) FROM clean_place WHERE system_id <> (SELECT system_identifier::text FROM pg_control_system())\"" ;;
day-away )
	# What is here now is what the last run saw. After a failover there was none on this host, or one of long ago.
	kd_port=$PORT; KDA=$(mktemp -d); trap "rm -rf $KDA" EXIT
	kd_ask_vault || fail "the vault does not say which targets it knows (above)"
	if ! kd_place; then echo no-place
	elif [ -e "$KDS/lock" ] && ! flock -n "$KDS/lock" true; then echo at-work
	elif [ -e "$KDS/result.new" ] || [ -z "$(find "$KDS/at" -maxdepth 0 -mmin -1560 2>/dev/null)" ]; then echo no-run
	else kd_away | sed "s/^/away /"; ! kd_asks || echo asks; fi ;;
day-gone | day-back )
	# By the vault, as its own login. It is there when the standby has it, or after a minute.
	kd_port=$PORT; rc=0; KDA=$(mktemp -d); trap "rm -rf $KDA" EXIT
	kd_ask_vault || fail "the vault does not say which targets it knows (above)"
	kd_place || fail "this release of the keyring has no place for it"
	# ABOUT was read from a table of the vault, and this is a statement for psql.
	case $ID$ABOUT$BY in *[!A-Za-z0-9\ ._@:-]* ) fail "the vault says of a target what is none: $ABOUT. Nothing was recorded" ;; esac
	word="INSERT INTO dump_word (target, about, said_by) VALUES (\$\$$ID\$\$, \$\$$ABOUT\$\$, \$\$$BY\$\$);"
	[ "$ACT" = day-gone ] || word="INSERT INTO vault_database (database) VALUES (vault_database_here() || \$\$ brought back, said by $BY at \$\$ || clock_timestamp());"
	kd_q "timeout -s INT -k 30 60" <<-SQL || rc=$?
		SET synchronous_commit = on;
		$word
	SQL
	[ $rc = 0 ] || [ $rc = 124 ] || fail "the vault did not take it (above)"
	[ $rc = 0 ] || warn "the vault has it, and the standby did not confirm that in a minute. After a failover look whether it is still there: estate.sh keyring-dumps run" ;;
day-login ) cat "$KD/login.pub" 2>/dev/null || true ;;
day-run )
	# The limit of the unit is for its own tries. Whoever asks for a run gets one.
	systemctl reset-failed xogta-keyring-day.service 2>/dev/null || true
	systemctl start xogta-keyring-day.service || true; kd_result | grep -v "^at \|^target " || true ;;
dump-of ) for l in $(find "$KDS/at/.lists" -type f 2>/dev/null); do ! grep -qx "proof $PROOF" "$l" || { sed -n "s/^number //p" "$l"; break; }; done ;;
dates )
	[ "$(q "SELECT pg_is_in_recovery()")" = f ] || exit 0
	su postgres -c "psql -p $PORT -U $KD_OWNER -d keyring -XqAt" <<-SQL 2>/dev/null || true
		SELECT format($$  %s erased people: %s in no dump that is kept, %s not yet, the last of them erased on %s$$, count(*), count(d.older_gone_at), count(*) - count(d.older_gone_at), max(e.erased_at) FILTER (WHERE d.older_gone_at IS NULL)) FROM erasure_event e LEFT JOIN vault_dump d ON e.id = ANY (d.erasures);
	SQL
	;;
day )
	[ ! -s "$KD/targets" ] || echo "on $(systemctl is-active xogta-keyring-day.timer 2>/dev/null)"
	! systemctl show xogta-keyring-day.service -p SubState --value 2>/dev/null | grep -qx start || echo "at-work"
	if ! systemctl show xogta-keyring-day.service -p SubState --value 2>/dev/null | grep -qx start; then for f in "$KD_RUN"/*.conf; do [ ! -e "$f" ] || printf "settings %s\n" "$(printf %s "$f" | LC_ALL=C tr -c " -~" "?")"; done; fi
	echo "now $(date -u +%s)"; kd_result ;;
sums ) pg_wal_sums "$(side_dir)" "$TL" "$AT" "$COUNT" ;;
list ) pg_wal_list "$(side_dir)" "$TL" "$SEGMENT" ;;
pieces ) pg_wal_pieces "$(side_dir)" "$TL" "$SEGMENT" "$OFFSET" "$LENGTH" "$SIZE" ;;
tail ) pg_tail "$(side_dir)" "$TL" "$AT" "$UPTO" "$([ -z "${CL:-}" ] || [ -z "$(q "SELECT 1")" ] || echo "$PORT")" ;;
socket-login ) pg_socket_login "$PORT" ;;
in-sync )
	[ "$(q "SELECT pg_is_in_recovery()")" != f ] || (until_in_sync "$VAULT" "$PORT" "" "this vault") >&2
	[ ! -e "/run/xogta/gate-put-in-$CL" ] || { rm -f "/run/xogta/gate-put-in-$CL"; echo gate-put-in; } ;;
names )
	# The tables that these files are, by a database that answers.
	for r in $FILES; do
		n=$(vault_sql "$PORT" "$DB" "SELECT pg_filenode_relation(0, ${r#*/}) FROM pg_database WHERE datname = current_database() AND oid = ${r%/*}" 2>/dev/null) || n=""
		echo "$r ${n:--}"
	done ;;
fence )
	# The services first, so nothing writes while the database changes hands.
	# Neither half reports success it has not checked: the exit status of a
	# stop is only a hint, what is still running afterwards is the answer.
	if [ -n "$UNITS" ]; then
		stopped="" held=""
		for u in $UNITS; do
			case " $HOLD " in *" $u "* ) if hold "$u"; then held="$held $u"; continue; fi ;; esac
			systemctl stop "$u" >/dev/null 2>&1 || true
			rc=0; systemctl is-active --quiet "$u" || rc=$?
			case $rc in 3 | 4 ) ;; 0 ) fail "$u is still active after systemctl stop" ;; * ) fail "whether $u is stopped is not known: systemctl is-active fails (exit $rc)" ;; esac
			stopped="$stopped $u"
		done
		[ -z "$stopped" ] || echo "stopped:$stopped"
		[ -z "$held" ] || echo "held, with the keys they opened at start:$held"
	fi
	if [ -n "$CL" ]; then
		[ "${MODE:-fast}" = immediate ] || pg_ctlcluster "$PG_VERSION" "$CL" stop >/dev/null 2>&1 || true
		pg_down || pg_stop_now "$CL"
		n=0; until pg_down; do
			n=$((n + 1)); [ $n -lt 15 ] || fail "$CL is not verifiably stopped: $WHY"; sleep 1
		done
		echo "fenced: $CL is down (no live postmaster, no postgres process in its data directory, nothing answers on port $PORT)"
	fi ;;
aside )
	pg_ctlcluster "$PG_VERSION" "$CL" stop >/dev/null 2>&1 || true
	pg_down || pg_stop_now "$CL"
	pg_down || fail "$CL is not verifiably stopped: $WHY"
	pg_set_aside "$CL"
	echo "set aside: $CL" ;;
clear )
	# Of an install that never opened this vault: the copy of a database nobody was in.
	said=$(holds_rows "$CL" "$PORT" "$DB" $TABLES 2>&1) && fail "$CL on this host has rows; nothing was removed"
	# It is set aside, not removed: one that could not be asked may not be empty.
	[ -z "$said" ] || echo "$said"
	pg_set_aside "$CL"
	pg_rm "$(pg_place "$CL").cloning"
	echo "cleared: $CL" ;;
checkpoint )
	# So that little of its log has to be read once it is stopped. Without one it only takes longer.
	n=0; while [ $n -lt 10 ]; do
		n=$((n + 1)); q CHECKPOINT >/dev/null || break
		[ -n "${AFTER:-}" ] || break
		[ "$(q "SELECT checkpoint_lsn >= '"'"'$AFTER'"'"' FROM pg_control_checkpoint()")" != t ] || break
		sleep 1
	done
	q "SELECT checkpoint_lsn FROM pg_control_checkpoint()" || true ;;
up )
	# One of which only the end was read is not started. One that restarted since has to be as far again.
	[ "${READ:-}" != end ] || pg_reached "$PORT" "$DID" ||
		fail "$CL restarted since the end of its log was read, and is not as far as it was, or does not answer. It was not started, and nothing was promoted. Run this again: then all of its log is read"
	if [ -z "$(q "SELECT 1")" ]; then pg_heal "$CL"; pg_comes_up "$CL"; fi
	echo "up: $CL" ;;
cut-off )
	# This standby is ahead of its primary, whose log would be written over the one that this
	# one needs to be promoted. From here on it takes nothing from it.
	cut_off
	echo "cut off: $CL takes nothing from its primary" ;;
promote )
	case $(q "SELECT pg_is_in_recovery()") in
	f ) ;; # by a run that was cut
	t )
		pg_judge "$CL" "$TL" "$DID"
		# In one statement, which ends with its server: nothing can come between the look and the promotion.
		only=""; [ "${READ:-}" != end ] || only="WHERE pg_last_wal_replay_lsn() >= '"'"'$DID'"'"'"
		is=$(q "SELECT pg_promote(true, ${PROMOTE_TRIES:-60}) $only") || is=""
		case $is in
			t ) ;;
			f ) fail "$CL did not leave recovery" ;;
			* ) [ -z "$only" ] || fail "$CL restarted while it was to be promoted by the end of its log alone, and is not as far as it was. Run this again: then all of its log is read"
				fail "$CL did not say that it was promoted. Run estate.sh verify" ;;
		esac ;;
	* ) fail "$CL does not answer, and was not promoted" ;;
	esac
	pg_promoted "$CL"
	pg_keep_fork "$(pg_data_of "$CL")"
	echo "promoted: $CL" ;;
serve )
	# Rarely, a step here failed once right after a promotion, and why is not known. So a
	# failure says which step it was, and what the cluster was doing.
	doing="files"
	trap '"'"'rc=$?; [ $rc = 0 ] || { echo "$CL stopped at \"$doing\" (exit $rc); $(pg_lsclusters -h | awk -v c="$CL" "\$2 == c")"; q "SELECT pg_is_in_recovery(), pg_current_wal_lsn(), now()"; tail -n 8 "/var/log/postgresql/postgresql-$PG_VERSION-$CL.log" 2>/dev/null; } >&2'"'"' EXIT
	# The vault'"'"'s primary, whichever side it is, serves the estate certificate, answers on
	# the private address, and admits its standby and (when the services are on another
	# host) the vault application role, all over TLS. What is so already stays.
	pg_promoted "$CL"
	pg_heal "$CL"
	pg_tls "$CL"
	again=no doing="its address"
	conf=/etc/postgresql/$PG_VERSION/$CL/conf.d/40-xogta-promoted.conf
	case ",$(q "SHOW listen_addresses" | tr -d " ")," in *",$THIS_BIND_IP,"* | *",*,"* ) ;; * )
		if [ "$PEER" != 127.0.0.1 ]; then
			printf "listen_addresses = '"'"'localhost,%s'"'"'\n" "$THIS_BIND_IP" | put_file "$conf" 0644
			again=yes
		fi ;;
	esac
	[ "$(q "SHOW ssl")" = on ] || again=yes
	doing="who may connect"
	hba=/etc/postgresql/$PG_VERSION/$CL/pg_hba.conf
	promoted_hba() {
		as_owner_of "$(dirname "$hba")" sed "/# xogta promoted/,\$d" "$hba" || return 1
		printf "# xogta promoted\n"
		printf "host replication replicator 127.0.0.1/32 scram-sha-256\n"
		[ "$PEER" = 127.0.0.1 ] || printf "hostssl replication replicator %s/32 scram-sha-256\n" "$PEER"
		[ -z "$APP_FROM" ] || printf "hostssl %s %s %s/32 scram-sha-256\n" "$DB" "$APPROLE" "$APP_FROM"
	}
	if ! grep -qF "replication replicator $PEER/32" "$hba" || { [ -n "$APP_FROM" ] && ! grep -qF " $APP_FROM/32" "$hba"; }; then
		put_output "$hba" "$(stat -c %a "$hba")" "$(stat -c %U:%G "$hba")" promoted_hba
		[ "$again" = yes ] || pg_ctlcluster "$PG_VERSION" "$CL" reload >/dev/null
	fi
	doing="restart"
	[ "$again" = no ] || pg_ctlcluster "$PG_VERSION" "$CL" restart >/dev/null || fail "$CL did not start again"
	pg_in_force "$CL"
	# For a backup of the side that is the primary now. Nothing here waits for it.
	pg_socket_login "$PORT" || echo "who logs in over the socket could not be set; the next install does that"
	# It may still be starting, or finishing its promotion.
	doing="the slot for its standby" n=0 first=""
	until [ "$(q "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '"'"'standby1'"'"'")" = 1 ]; do
		[ $n -lt 60 ] || fail "$CL has no replication slot for its standby: $why"
		why=$(su postgres -c "psql -d postgres -p $PORT -qtAc \"SELECT pg_create_physical_replication_slot('"'"'standby1'"'"', true)\"" 2>&1 >/dev/null) || first=${first:-"$(date -u +%H:%M:%S.%N) $why"}
		n=$((n + 1)); [ $n -lt 2 ] || sleep 1
	done
	[ -z "$first" ] || echo "the replication slot took $n tries; the first answer was: $first; now: $(q "SELECT pg_is_in_recovery(), pg_current_wal_lsn(), now()")"
	[ "${ALONE:-no}" != yes ] || pg_alone "$CL" "$PORT"
	echo "serving: $CL on $THIS_BIND_IP:$PORT is the primary" ;;
follow )
	. /etc/xogta/secrets.env
	eval "replpass=\${${REPL_VAR}:-}"
	[ -n "$replpass" ] || fail "secrets.env has no $REPL_VAR"
	primary_host=$PEER primary_port=$PEERPORT
	pg_keeps "$CL" || fail "$CL does not follow $PEER:$PEERPORT"
	echo "following: $CL on $THIS_BIND_IP:$PORT follows $PEER:$PEERPORT" ;;
rebuild )
	. /etc/xogta/secrets.env
	eval "pass=\${${REPL_VAR}:-}"
	[ -n "$pass" ] || fail "secrets.env has no $REPL_VAR"
	PG_REPLACE_PRIMARY=yes
	trap pg_private_ends EXIT; trap "exit 1" HUP INT TERM PIPE
	pg_create_standby "$CL" "$PORT" "$PEER" "$PEERPORT" "$pass"
	# TLS too, so the local exporter (and an operator) can still read it.
	pg_tls "$CL"
	pg_ctlcluster "$PG_VERSION" "$CL" restart >/dev/null
	pg_in_force "$CL"
	echo "following: $CL on $THIS_BIND_IP:$PORT follows $PEER:$PEERPORT" ;;
attached ) pg_wait_attached "$PORT" "$COUNT" ;;
sync )
	pg_wait_attached "$PORT" 150 || fail "the standby never attached"
	pg_enable_sync "$CL" "$PORT"
	pg_wait_sync "$PORT" 120 || fail "the standby attached but is not synchronous"
	echo "synchronous: standby1 on $CL" ;;
repoint )
	for f in $DSN_FILES; do
		[ -s "$f" ] || fail "no DSN file $f"
		if ! d=$(dsn_clean "$f"); then
			# Whoever changed it did not change these, which are root'"'"'s.
			case $f in */keyring/* ) l=keyvault_app n=keyring e=/etc/xogta/keyring-db.env ;; * ) l=tok_app n=tokenization e=/etc/xogta/custody-pg.env ;; esac
			d=$(sed -n "s/^PG_APP_PASS=//p" "$e" | tr -cd "A-Za-z0-9")
			[ -n "$d" ] || fail "$e has no password for the database, so $f cannot be made anew"
			d="postgres://$l:$d@$DSN_HOST:$DSN_PORT/$n?sslmode=verify-full&sslrootcert=/etc/xogta/tls/ca.pem&pool_max_conns=256"
		fi
		p=${d#*@}
		printf "%s\n" "${d%%@*}@$DSN_HOST:$DSN_PORT/${p#*/}" | put_file "$f" 0400 "$(stat -c %U:%G "$f")"
	done
	# Held, or already going after a try that stopped here: either way it has to
	# say that it moved. One that is not running reads the file when it starts.
	for u in $HOLD; do
		if frozen "$u" || holds "$u"; then follow "$u" || fail "$u did not follow the database; it says why in its journal"; fi
	done
	echo "repointed: the vault uses $DSN_HOST:$DSN_PORT" ;;
start )
	if [ -n "$READY_PORTS" ]; then
		start_units
		echo "started and ready: $UNITS"
	else
		# No standby: custody refuses to start and the keyring to mint until
		# one is synchronous, so readiness is not waited for here.
		systemctl start $UNITS || true
		echo "started: $UNITS; there is no standby yet, so it takes nobody new"
	fi ;;
fingerprint )
	# What the keys are checked by, read from this side: the vault id and the
	# first rows each key opens. The same on both sides, or the side that differs
	# would not open with the keys the other was checked with.
	q() { vault_sql "$PORT" "$DB" "$1"; }
	case $DB in
	keyring )
		q "SELECT md5(string_agg(x, chr(10) ORDER BY x)) FROM (SELECT vault_id::text AS x FROM vault_state UNION ALL (SELECT subject_id || dek_version || md5(dek_ct) FROM subject WHERE dek_ct IS NOT NULL AND shredded_at IS NULL ORDER BY subject_id LIMIT 5) UNION ALL (SELECT subject_id || dek_version || md5(dek_ct) FROM retained_copy ORDER BY subject_id LIMIT 5)) s" ;;
	* )
		q "SELECT md5(string_agg(x, chr(10) ORDER BY x)) FROM (SELECT vault_id::text AS x FROM custody_vault UNION ALL SELECT generation::text || md5(check_hmac) FROM index_key_check UNION ALL (SELECT dek_version || md5(token) || md5(pan_ct) FROM vault ORDER BY token LIMIT 5)) s" ;;
	esac ;;
replication )
	q "SELECT application_name, client_addr, state, sync_state, replay_lag FROM pg_stat_replication" ;;
esac
[ -n "${QUICK:-}" ] || sync # what changed here is on the disk before the next step elsewhere
'

# promote_on <public> <env assignments...>: run PROMOTE_SCRIPT on a host.
#
# With the lib.sh of this estate.sh, and not the one that was installed there: a host of
# an earlier release lacks what this script calls, and would be left half done.
promote_on() {
	h=$1; shift
	# All of it becomes one line for a shell there, as root, and some of it was read from a table or a
	# directory that others can write to: plain characters, or anything in one pair of quotes.
	for po_a in "$@"; do
		case ${po_a#*=} in "'"*"'" ) po_v=${po_a#*=\'}; case ${po_v%\'} in *"'"* ) ;; * ) continue ;; esac ;; *[!A-Za-z0-9._:/@%+,=-]* ) ;; * ) continue ;; esac
		warn "nothing was run on $h: a value has characters in it that a shell would read: $(printf '%s' "$po_a" | LC_ALL=C tr -cd ' -~' | cut -c1-120)"; return 1
	done
	# Read first: without it nothing may run there, and nothing be reported as done.
	[ -n "$RELEASE_LIB" ] || RELEASE_LIB=$(release_lib) || return 1
	printf 'set -eu\n%s\n%s' "$RELEASE_LIB" "$PROMOTE_SCRIPT" | ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_USER@$h" "env $* HOLD='${HOLD:-}' sh -s"
}
RELEASE_LIB=""

# release_lib: lib.sh of this release, which is beside this script, or in its archives.
release_lib() {
	if [ -r "$(dirname "$0")/lib.sh" ]; then cat "$(dirname "$0")/lib.sh"; return; fi
	for r in keyring custody standby; do
		a=xogta-$r-$VERSION-linux-$ARCH
		if [ -r "$DIST/$VERSION/$a.tar.gz" ]; then tar -xOzf "$DIST/$VERSION/$a.tar.gz" "$a/role/lib.sh"; return; fi
	done
	fail "no lib.sh beside $0, and no archive of $VERSION in $DIST that has it"
}

# promote_sides <vault>: sets the two sides and what the vault host runs.
promote_sides() {
	vault=$1
	case $vault in
		custody )
			DB=tokenization APPROLE=tok_app REPL_VAR=CUSTODY_REPL_PASS TAKES=cards
			UNITS="xogta-tok-gateway xogta-tok-tokenize xogta-tok-vaultsvc" HOLD=xogta-tok-vaultsvc
			START_UNITS="xogta-tok-vaultsvc xogta-tok-tokenize xogta-tok-gateway"
			DSN_FILES="/etc/xogta/custody/tokenize-dsn /etc/xogta/custody/vaultsvc-dsn"
			READY_PORTS="9465 9466 9464" ;;
		keyring )
			DB=keyring APPROLE=keyvault_app REPL_VAR=KEYRING_REPL_PASS TAKES=people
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
	# shellcheck disable=SC2034 # read through of()
	if [ "$B_IP" = 127.0.0.1 ]; then A_PEER=127.0.0.1; else A_PEER=$A_IP; fi
	# shellcheck disable=SC2034 # read through of()
	B_PEER=$B_IP
}

# of <A|B> <name>: a side's NAME, PUB, CL, PORT or PEER (its address for the other side),
# or, in small letters, one of its facts (pg_facts in lib.sh).
of() {
	case $1$2 in
		ANAME | APUB | ACL | APORT | APEER | BNAME | BPUB | BCL | BPORT | BPEER ) eval "printf '%s\n' \"\$$1_$2\"" ;;
		A* ) printf '%s\n' "$A_FACTS" | sed -n "s/^$2=//p" | tail -n 1 ;;
		B* ) printf '%s\n' "$B_FACTS" | sed -n "s/^$2=//p" | tail -n 1 ;;
	esac
}
at() { echo "$(of "$1" NAME)/$(of "$1" CL)"; }
other() { if [ "$1" = A ]; then echo B; else echo A; fi; }
# side <A|B> <env assignments...>: PROMOTE_SCRIPT on that side, about its cluster.
side() { s_=$1; shift; promote_on "$(of "$s_" PUB)" CL="$(of "$s_" CL)" PORT="$(of "$s_" PORT)" "$@"; }
ask_side() { answer side "$@"; }
# answer <command>: what PROMOTE_SCRIPT says on a host, from the line on with which it begins.
# What comes before that is not its own: a login there can print something. Without that line
# there is no answer, whatever it ended with.
answer() {
	n_rc=0; n_out=$("$@" QUICK=yes ANSWER=xogta-answer 2>"$STATE/.asked") || n_rc=$?
	case "
$n_out
" in *"
xogta-answer
"* ) ;; * ) [ "$n_rc" != 0 ] || n_rc=1; return "$n_rc" ;; esac
	printf '%s\n' "$n_out" | tool awk 'seen { print } $0 == "xogta-answer" { seen = 1 }' || return 1
	return "$n_rc"
}
# why_asked: the last thing that a question which failed said, in brackets, or nothing.
why_asked() { w_=$(tail -n 1 "$STATE/.asked" 2>/dev/null | cut -c1-200 | tr -d '\r"'); [ -z "$w_" ] || echo " ($w_)"; }

# tool <command>: one of this machine's own, whose failure must not read as an answer: that
# two logs differ, for one. It says so itself. In a pipe its status is lost, so it leaves a
# note, and all_ran fails when there is one.
tool() {
	"$@" && return 0
	[ -e "$STATE/.tool-failed" ] || not_compared "$1 failed on this machine (above)" >&2
	: >"$STATE/.tool-failed"
	return 1
}
all_ran() { [ ! -e "$STATE/.tool-failed" ] || { rm -f "$STATE/.tool-failed"; return 1; }; }
not_compared() { echo "error: $vault: the logs of the two sides could not be compared: $1. That says nothing about them. If this goes on, it is a fault of estate.sh or of a connection, and nothing to decide between two hosts"; }
no_comparison() { not_compared "$1" >&2; return 1; }
no_answer() { no_comparison "a host did not answer, or could not read its log$(why_asked)"; }
# later <position> <position>: the further one, as in lib.sh.
later() {
	printf '%s %s\n' "$1" "$2" | tool awk '{ split($1, a, "/"); split($2, b, "/")
		x = sprintf("%8s%8s", a[1], a[2]); y = sprintf("%8s%8s", b[1], b[2]); gsub(" ", "0", x); gsub(" ", "0", y); print (x >= y) ? $1 : $2 }'
}
# left <history> <timeline>: where that history left that timeline.
left() { printf '%s\n' "$1" | tool tr ',' '\n' | tool sed -n "s/^$2@//p"; }

# number <position>: a WAL position, 0/3000148, as a number.
number() { printf '%s\n' "$1" | tool awk "$HEX"'{ print pos($1) }'; }
HEX='function hex(h, i, n) { n = 0; h = toupper(h); for (i = 1; i <= length(h); i++) n = n * 16 + index("0123456789ABCDEF", substr(h, i, 1)) - 1; return n }
	function pos(p, a) { split(p, a, "/"); return sprintf("%.0f", hex(a[1]) * 4294967296 + hex(a[2])) }
	'
# last_before <number>: of positions, one to a line, the last that is not after it.
last_before() { tool awk -v to="$1" "$HEX"'$1 ~ /^[0-9A-F]+\/[0-9A-F]+$/ && pos($1) + 0 <= to + 0 { at = $1 } END { print at }'; }
# differs_at <offset> <length> <size>: the first piece of that size in which segment c_s of
# the two sides differs, counted from the offset.
differs_at() {
	c_one=$($A_ASK ACT=pieces TL="$c_tl" SEGMENT="$c_s" OFFSET="$1" LENGTH="$2" SIZE="$3") &&
		c_two=$($B_ASK ACT=pieces TL="$c_tl" SEGMENT="$c_s" OFFSET="$1" LENGTH="$2" SIZE="$3") || no_answer || return 1
	both_of "$c_one" "$c_two" | tool awk '$1 == "a" { a[++n] = $2; next } a[++m] != $2 { print m - 1; exit }'
}
# both_of <A's lines> <B's lines>: one list, with whose each is.
both_of() { printf '%s\n' "$1" | tool sed 's/^/a /'; printf '%s\n' "$2" | tool sed 's/^/b /'; }

# compare: one history or two, by the WAL files of both sides, which may be up or down.
#   SAME     yes, no, or unknown: what would show it is gone, or says nothing
#   A_MORE   how many commits A has that B lacks, or unknown; B_MORE the other way round
#   FORKED   the side whose timeline left the other's: it was promoted. Or nothing
#   A_TAIL   what those commits are (pg_tail in lib.sh), and B_TAIL
# X_ASK is how to ask a side: ask_side A, or something else that takes ACT= (a copy).
# It fails, and has said so, when a question was not answered: then none of these is set to
# something, and what called it says what now runs.
compare() {
	all_ran || return 1 # what the two sides said was not read whole
	SAME=unknown A_MORE=unknown B_MORE=unknown FORKED="" A_TAIL="" B_TAIL=""
	c_atl=$(of A tl) c_btl=$(of B tl) c_from=$(of A end) c_bto=$(of B end) c_size=$(of A seg)
	for c_f in "$(of A kind)" "$(of B kind)"; do case $c_f in primary | standby ) ;; * ) no_comparison "a host did not say what it has (${c_f:-nothing})"; return 1 ;; esac; done
	[ -n "$c_atl" ] && [ -n "$c_btl" ] && [ -n "$c_from" ] && [ -n "$c_bto" ] && [ -n "$c_size" ] || { no_comparison "a host did not say how far it goes"; return 1; }
	if [ "$c_atl" = "$c_btl" ]; then c_tl=$c_atl
	elif c_f=$(left "$(of B hist)" "$c_atl") && [ -n "$c_f" ]; then FORKED=B c_tl=$c_atl c_bto=$c_f
	elif c_f=$(left "$(of A hist)" "$c_btl") && [ -n "$c_f" ]; then FORKED=A c_tl=$c_btl c_from=$c_f
	else all_ran; return; fi # two promotions of one past: neither has the other's
	c_at=$c_from; [ "$(later "$c_from" "$c_bto")" != "$c_from" ] || c_at=$c_bto
	c_num=$(number "$c_at"); [ -n "$c_num" ] || { all_ran; return 1; }
	# The last two segments, or more until a commit or a checkpoint is in them. One alone will do
	# if that has a commit or a checkpoint in it: a vault that ran without our settings, and so
	# without wal_keep_size, keeps no more.
	c_want=$(((c_num - 1) / c_size)) c_mark=no
	c_least=$((c_want - 1)); [ "$c_least" -ge 1 ] || c_least=1
	for c_n in 2 32 1; do
		c_a=$($A_ASK ACT=sums TL="$c_tl" AT="$c_at" COUNT="$c_n") && c_b=$($B_ASK ACT=sums TL="$c_tl" AT="$c_at" COUNT="$c_n") || no_answer || return 1
		# Those that both have, in one row up to the last.
		c_both=$(both_of "$c_a" "$c_b" |
			tool awk '$2 == "mark" { next } $1 == "a" { a[$2] = $3 } $1 == "b" && ($2 in a) { print $2, (a[$2] == $3) ? "same" : "differs" }' | tool sort -n)
		[ "$c_n" != 1 ] || c_least=$c_want
		c_here=yes
		for c_s in "$c_least" "$c_want"; do case "
$c_both" in *"
$c_s "* ) ;; * ) c_here=no ;; esac; done
		case $c_a$c_b in *mark* ) c_mark=yes ;; * ) c_mark=no ;; esac
		case $c_here$c_mark$c_both in yesyes* | yes*differs* ) break ;; esac
	done
	[ "$c_here" = yes ] || { all_ran; return; }
	case $c_both in
		*differs* )
			SAME=no
			# Back to a segment that is the same, and in the next one to the first record that is not.
			c_a=$($A_ASK ACT=sums TL="$c_tl" AT="$c_at" COUNT=256) && c_b=$($B_ASK ACT=sums TL="$c_tl" AT="$c_at" COUNT=256) || no_answer || return 1
			c_s=$(both_of "$c_a" "$c_b" |
				tool awk '$2 == "mark" { next } $1 == "a" { a[$2] = $3 } $1 == "b" && ($2 in a) { print $2, (a[$2] == $3) }' | tool sort -rn | tool awk '$2 == 1 { print last; exit } { last = $1 + 0 }')
			[ -n "$c_s" ] || { all_ran; return; }
			# In it, to the first page that is not, and there to the first eight bytes: a record
			# begins on eight, and two with different rows in them can look the same in a list.
			c_len=$c_size; [ "$c_s" != "$c_want" ] || c_len=$((c_num - c_want * c_size))
			c_page=$(differs_at 0 "$c_len" 8192) || { all_ran; return 1; }
			[ -n "$c_page" ] || { ! all_ran || no_comparison "what a host answered has changed meanwhile"; return 1; }
			c_byte=$(differs_at $((c_page * 8192)) 8192 8) || { all_ran; return 1; }
			[ -n "$c_byte" ] || { ! all_ran || no_comparison "what a host answered has changed meanwhile"; return 1; }
			c_list=$($A_ASK ACT=list TL="$c_tl" SEGMENT="$c_s") || no_answer || return 1
			c_at=$(printf '%s\n' "$c_list" | last_before $((c_s * c_size + c_page * 8192 + c_byte * 8)))
			[ -n "$c_at" ] || { all_ran; return; } ;;
		* ) [ "$c_mark" = yes ] || { all_ran; return; }; SAME=yes ;;
	esac
	A_TAIL=$($A_ASK ACT=tail TL="$c_tl" AT="$c_at" UPTO="$(of A end)") && B_TAIL=$($B_ASK ACT=tail TL="$c_tl" AT="$c_at" UPTO="$(of B end)") || no_answer || return 1
	A_TAIL=$(printf '%s\n' "$A_TAIL" | plain) B_TAIL=$(printf '%s\n' "$B_TAIL" | plain)
	A_MORE=$(printf '%s\n' "$A_TAIL" | sed -n 's/^commits=//p'); A_MORE=${A_MORE:-unknown}
	B_MORE=$(printf '%s\n' "$B_TAIL" | sed -n 's/^commits=//p'); B_MORE=${B_MORE:-unknown}
	all_ran
}

# holds <A|B>: what that side has that the other lacks, in words.
holds() {
	h_t=$(eval "printf '%s\n' \"\$$1_TAIL\"") h_n=$(eval "echo \"\$$1_MORE\"")
	case $h_n in
		unknown )
			h_w=$(printf '%s\n' "$h_t" | sed -n 's/^why=//p' | plain)
			echo "$(at "$1") may have commits that $(at "$(other "$1")") lacks; its log $([ -z "$h_w" ] && echo "no longer says" || echo "could not be read to its end: $h_w"). Its last is of $(of "$1" last)"; return ;;
		0 ) echo "$(at "$1") has nothing that $(at "$(other "$1")") lacks. Its last commit is of $(of "$1" last)"; return ;;
	esac
	h_in=""
	h_w=$(printf '%s\n' "$h_t" | sed -n 's/^wrote=//p')
	if [ -n "$h_w" ]; then
		h_f=$(printf '%s\n' "$h_w" | tr ',' '\n' | cut -d: -f1 | tr -cd '0-9/\n' | paste -sd' ' -) h_up=$1
		[ "$(of "$1" up)" = yes ] || h_up=$(other "$1")
		h_names=$(ask_side "$h_up" ACT=names FILES="'$h_f'" DB="$DB") || h_names=""
		h_in=$(printf '%s\n' "$h_w" | tr ',' '\n' | while IFS=: read -r f_ n_; do
			w_=$(printf '%s\n' "$h_names" | sed -n "s#^$f_ ##p"); echo "$n_ rows in $([ -n "$w_" ] && [ "$w_" != - ] && echo "$w_" || echo "a table that $(at "$h_up") does not name")"
		done | paste -sd';' - | sed 's/;/, /g')
	fi
	echo "$(at "$1") has $h_n $([ "$h_n" = 1 ] && echo commit || echo commits) that $(at "$(other "$1")") lacks, from $(printf '%s\n' "$h_t" | sed -n 's/^first=//p') to $(printf '%s\n' "$h_t" | sed -n 's/^last=//p') UTC: ${h_in:-none of them wrote a row of the vault}$(printf '%s\n' "$h_t" | sed -n 's/^early=yes$/ in that time. Rows that one of them wrote before that are not counted here/p')"
}

# plain: what a host answers, without anything that could mean more than text on another
# host's command line, where some of it goes.
plain() { tool tr -cd 'A-Za-z0-9 ._:/,@()=\n-' | tool sed -E '/^(tl|end|did|hist|seg|sys|slot|dsn)=/s/ .*//'; }
# facts <A|B>: what is on that side now. Only ssh's own 255 means that its host does not
# answer. After any other failure nobody knows what is there (unread).
facts() {
	f_rc=0
	f_out=$(ask_side "$1" ACT=facts LOST_PRIMARY="${2:-}" LOG_END="${LOG_END:-}" TAKEN="$([ "${TAKEN:-}" != "$1" ] || echo yes)" DSN_FILES="'$([ "$1" = B ] || echo "$DSN_FILES")'") || f_rc=$?
	if [ "$f_rc" = 0 ] && [ -n "$f_out" ]; then printf '%s\n' "$f_out" | plain; return; fi
	if [ "$f_rc" = 255 ]; then echo kind=unreachable; else echo kind=unread; fi
	echo "why=ended with $f_rc$(why_asked)" | plain
}

# both_facts: of a pair that takes rows meanwhile, the standby is asked before the primary,
# or it would seem to have some of its own.
both_facts() {
	B_FACTS=$(facts B); A_FACTS=$(facts A)
	[ "$(of A kind)$(of B kind)" != standbyprimary ] || B_FACTS=$(facts B)
	# A standby that does not follow its primary is told to be copied again. So it is asked more than once:
	# under load a question can fail, and a connection that ended is made again within seconds.
	bf_n=0; while [ "$bf_n" -lt 3 ]; do
		case $(of A kind)$(of A up)/$(of B kind)$(of B up) in
			primaryyes/standbyyes ) case $(of B follows) in no | unknown ) ;; * ) break ;; esac; bf_s=B ;;
			standbyyes/primaryyes ) case $(of A follows) in no | unknown ) ;; * ) break ;; esac; bf_s=A ;;
			* ) break ;;
		esac
		bf_n=$((bf_n + 1)); sleep "${FOLLOW_PAUSE:-3}"
		if [ "$bf_s" = A ]; then A_FACTS=$(facts A); B_FACTS=$(facts B); else B_FACTS=$(facts B); A_FACTS=$(facts A); fi
	done
}

# lost_facts: with --old-primary-is-down, and one host that does not answer: the other one is
# cut off from it first, and reads only the end of its log if that is enough to promote it. The
# vault is down meanwhile, and all of the log can be tens of GB.
lost_facts() {
	for l_s in A B; do
		l_o=$(other $l_s) l_rc=0
		ask_side $l_o ACT=here >/dev/null || l_rc=$?
		[ "$l_rc" = 255 ] || continue
		l_f=$(facts $l_s yes) || return 1
		if [ $l_s = A ]; then A_FACTS=$l_f B_FACTS=$(facts B); else B_FACTS=$l_f A_FACTS=$(facts A); fi
		[ "$(of $l_s cut)" != yes ] || say "$vault: $(of $l_o NAME) does not answer, so $(at $l_s) was cut off from $(at $l_o), before its log was read. If this ends without a promotion and $(of $l_o NAME) comes back, estate.sh rejoin $vault connects them again"
		return 0
	done
	return 1
}

# ahead: whether the standby has a commit, or log, that its primary lacks, or that is not known.
ahead() {
	case $A_IS/$B_IS in primary/standby ) set -- A B ;; standby/primary ) set -- B A ;; * ) return 1 ;; esac
	[ "$(more $2)" != 0 ] || [ "$(later "$(of $1 end)" "$(of $2 end)")" != "$(of $1 end)" ]
}
# pair_state <vault> [lost]: everything that pair_decides decides by. lost: see lost_facts.
pair_state() {
	promote_sides "$1"
	[ -n "$RELEASE_LIB" ] || RELEASE_LIB=$(release_lib) || exit 1
	rm -f "$STATE/.tool-failed"
	if [ "${2:-}" != lost ] || ! lost_facts; then both_facts; fi
	A_IS=$(of A kind) B_IS=$(of B kind)
	A_ASK="ask_side A" B_ASK="ask_side B"
	SAME="" A_MORE="" B_MORE="" FORKED=""
	case $A_IS/$B_IS in primary/primary | primary/standby | standby/primary | standby/standby )
		if [ -z "$(of A sys)" ] || [ -z "$(of B sys)" ]; then no_comparison "a host did not say which database it has" || exit 1; fi
		if [ "$(of A sys)" = "$(of B sys)" ]; then
			# On a pair that is written to, the log that is asked about can go meanwhile. So one
			# that runs is asked a second time before it is said that it cannot be compared.
			if [ "$(of A up)$(of B up)" != yesyes ] || ! compare 2>/dev/null || [ "$SAME" = unknown ]; then
				[ "$(of A up)$(of B up)" != yesyes ] || { both_facts; A_IS=$(of A kind) B_IS=$(of B kind); }
				compare || exit 1
			fi
			# Nor is it said of one ask that a standby has more than its primary, while both run.
			if [ "$(of A up)$(of B up)" = yesyes ] && ahead; then
				both_facts; A_IS=$(of A kind) B_IS=$(of B kind)
				compare || exit 1
			fi
		fi ;;
	esac
	dsn=$(of A dsn)
	USED=""
	if [ "$B_IP" != 127.0.0.1 ] && [ "${dsn%:*}" = "$B_IP" ]; then USED=B
	elif [ "${dsn##*:}" = "$A_PORT" ]; then USED=A
	elif [ "${dsn##*:}" = "$B_PORT" ]; then USED=B; fi
	LACKS=""
	for d_s in A B; do
		if [ -n "$(of $d_s was)" ]; then LACKS=$d_s; other_has_it $d_s || { [ $? = 1 ] && LACKS=$d_s-lost; } || exit 1; fi
	done
	pair_decides
	all_ran || exit 1
}
# other_has_it <A|B>: that side lacks rows that it had (pg_lacks in lib.sh). Whether the other one is shown to have them: it
# is of that history up to there, by its timelines and by the sums of its log. 2 when it did not answer.
other_has_it() {
	h_o=$(other "$1") h_was=$(of "$1" was) h_sums=$(of "$1" sums)
	h_did=${h_was##*@} h_tl=${h_was#*@}; h_tl=${h_tl%@*}
	case $(of "$h_o" kind) in primary | standby ) ;; * ) return 1 ;; esac
	[ "$(of "$h_o" sys)" = "${h_was%%@*}" ] || return 1
	if [ "$(of "$h_o" tl)" = "$h_tl" ]; then h_to=$(of "$h_o" end); else h_to=$(left "$(of "$h_o" hist)" "$h_tl"); fi
	[ -n "$h_to" ] && [ "$(later "$h_to" "$h_did")" = "$h_to" ] || return 1
	case $h_sums in *,mark ) ;; * ) return 1 ;; esac
	h_n=$(printf '%s\n' "$h_sums" | tool tr -cd , | tool wc -c)
	h_has=$(ask_side "$h_o" ACT=sums TL="$h_tl" AT="$h_did" COUNT=$((h_n))) || no_answer || return 2
	[ "$(printf '%s\n' "$h_has" | tool paste -sd, -)" = "$h_sums" ]
}

# pair_decides: whose vault it is, and what may be done. test/pair-states.txt has a line for
# each state, and vault-data-test.sh makes each of them.
#   V       the side that is the vault's: its primary, or the one to become it. Or nothing
#   CAN     what may be done now: settle (make V the primary that the vault uses, and the
#           other its synchronous standby), switch (the other side takes over), either (the
#           operator says which, with --to=), new (nothing is there), and ok
#   SAY     the state, and WAY what the operator is told to run or do
#   LOOK    yes when a person has to act by hand: verify fails, and nothing is touched
pair_decides() {
	: "${TAKEN:=}" # the side that promote goes on with, though it lacks rows
	V="" CAN="" SAY="" WAY="" LOOK=no
	# Before anything is made of its files: whatever they are, nobody is in them.
	if [ "$(of A opened)" = no ] && { [ "$B_IS" = none ] || [ "$B_IS" = standby ] || [ "$B_IS" = damaged ]; }; then
		CAN=new SAY="an install stopped before this vault was opened, so nobody was taken into it" WAY="Run estate.sh install, which begins it again"; return
	fi
	for d_s in A B; do
		case $(of $d_s kind) in
			away | unclear )
				LOOK=yes SAY="$(at $d_s): $(of $d_s why)" WAY="Nobody can say what it holds. Bring it up with its disk mounted and one cluster of that name, and run this again"; return ;;
			unread )
				LOOK=yes SAY="what $(at $d_s) holds could not be read: $(of $d_s why). That says nothing about it" WAY="Do not power that host off or replace it for this. Run this again, and if it stays, see on $(of $d_s NAME) to what it says"; return ;;
		esac
		if [ "$(of $d_s kind)" = standby ]; then
			case $(of $d_s log) in
				lost ) LOOK=yes; lost_log $d_s; return ;;
				unknown )
					LOOK=yes SAY="whether $(at $d_s), a standby, still has the log of all its rows could not be read" WAY="Do not stop or restart it. Run this again, and if it stays, see its log in /var/log/postgresql on $(of $d_s NAME)"; return ;;
			esac
		fi
	done
	case $A_IS/$B_IS in
		none/none ) CAN=new SAY="there is no vault yet"; return ;;
		unreachable/unreachable ) LOOK=yes SAY="neither $A_NAME nor $B_NAME answers" WAY="Bring them up"; return ;;
	esac
	for d_s in A B; do
		d_o=$(other $d_s)
		d_is=$(of $d_s kind) d_ot=$(of $d_o kind)
		case $d_is/$d_ot in unreachable/damaged | none/damaged ) continue ;; esac
		if [ "$d_is/$d_ot" = damaged/unreachable ]; then
			LOOK=yes SAY="$(at $d_s): $(of $d_s why). $(of $d_o NAME) does not answer$(ssh_said $d_o)" WAY="Do not use $(at $d_s). Bring $(of $d_o NAME) up, and run estate.sh verify, which says how to go on. If it is lost for good, restore the vault from your backup$(as_it_is $d_s " --old-primary-is-down=powered-off (or =isolated)"). What is there was not touched$(save_first $d_s)"; return
		fi
		case $d_ot in unreachable | none | damaged ) ;; * ) continue ;; esac
		if [ "$LACKS" = $d_o-lost ] && { [ "$d_is" = primary ] || [ "$d_is" = standby ]; }; then
			LOOK=yes SAY="$(at $d_o) $(of $d_o why). $(at $d_s), a $d_is, is not shown to have them, as when $(of $d_s NAME) was brought back from an older image, or when it no longer has its log from that time. Its last row is of $(of $d_s last)"
			by_hand; WAY="$WAY. If you decide for $(at $d_s), run then estate.sh rejoin $vault. If you decide for $(at $d_o), which stays without those rows, run then estate.sh promote $vault --with-rows-missing=$(of $d_o CL)$(save_first $d_o)"; return
		fi
		case $d_is/$d_ot in
			primary/unreachable )
				if [ "$TAKEN" = $d_s ] || [ "$(of $d_s judged)" = yes ]; then
					V=$d_o CAN=forced SAY="$(of $d_o NAME) does not answer$(ssh_said $d_o). $(at $d_s) was promoted, and that did not come to its end"
					WAY="To go on with it: estate.sh promote $vault --old-primary-is-down=powered-off (or =isolated). If $(of $d_o NAME) is back, run estate.sh rejoin $vault"; return
				fi
				V=$d_s SAY="$(of $d_o NAME) does not answer$(ssh_said $d_o). $(at $d_s) is a primary; whether it is the vault's, the other side would have to say" WAY="Bring $(of $d_o NAME) up, and run estate.sh rejoin $vault"; return ;;
			standby/unreachable )
				V=$d_o CAN=forced SAY="$(of $d_o NAME) does not answer$(ssh_said $d_o). $(at $d_s) is its standby, and its last row is of $(of $d_s last)"
				WAY="Bring $(of $d_o NAME) up. If it is lost, or stays down, fence it (power it off, or cut it from the network) and run estate.sh promote $vault --old-primary-is-down=powered-off (or =isolated)"; return ;;
			primary/damaged )
				if [ "$USED" = "$d_o" ]; then
					LOOK=yes SAY="$(at $d_o) $(of $d_o why). $(at $d_s) is a primary, and the services use the damaged one, which may have rows that $(at $d_s) lacks. The last row of $(at $d_s) is of $(of $d_s last)"; by_hand; return
				fi
				V=$d_s CAN=settle SAY="$(at $d_s) is the vault's primary. $(at $d_o) $(of $d_o why)" WAY="Run estate.sh rejoin $vault, which makes it again"; return ;;
			primary/* )
				V=$d_s CAN=settle SAY="$(at $d_s) is the vault's primary. $(at $d_o) $([ "$d_ot" = none ] && echo "has no copy of it" || of $d_o why)" WAY="Run estate.sh rejoin $vault, which makes it again"
				host_replaced; return ;;
			standby/* )
				# A vault takes rows only while its one standby confirms them.
				V=$d_o CAN=switch SAY="$(at $d_o) $([ "$d_ot" = none ] && echo "has no database" || of $d_o why). $(at $d_s) holds the vault's data: it is the standby that confirmed every row. Its last is of $(of $d_s last)"
				WAY="Run estate.sh promote $vault"; host_replaced; only_if_able $d_s; return ;;
			* )
				LOOK=yes SAY="$(at $d_s) $(of $d_s why), and $(at $d_o) has no copy of it" WAY="Restore it from your backup$(as_it_is $d_s). What is there was not touched$(save_first $d_s)"; return ;;
		esac
	done
	if [ "$(of A sys)" != "$(of B sys)" ]; then
		LOOK=yes SAY="$(at A) and $(at B) are two different databases" WAY="Neither was touched. See docs/ESTATE.md, \"Losing a vault host\", for a vault host that was replaced"; return
	fi
	if [ "$SAME" = unknown ] && { [ "$A_MORE" = unknown ] || [ "$B_MORE" = unknown ]; }; then
		LOOK=yes SAY="$(at A) ($A_IS) and $(at B) ($B_IS) cannot be compared: the log that would show whether one has all that the other has is gone"
		by_hand; return
	fi
	case $A_IS/$B_IS in
		primary/primary )
			SAY="both sides are primaries"
			if [ -n "$FORKED" ]; then
				d_o=$(other "$FORKED")
				if [ "$(more "$d_o")" = 0 ]; then
					V=$FORKED CAN=settle SAY="$([ "$(more "$V")" = 0 ] || older "$d_o")both sides are primaries. $(at "$V") was promoted, and has all that $(at "$d_o") has: it is the vault's" WAY="Run estate.sh rejoin $vault"; return
				fi
				d_slot=$(of "$d_o" slot)
				SAY="$([ "$(more "$FORKED")" = 0 ] || older "$d_o")both sides are primaries. $(at "$FORKED") was promoted, and $(at "$d_o") has commits after that$([ -z "$d_slot" ] || [ "$(later "$d_slot" "$(left "$(of "$FORKED" hist)" "$(of "$d_o" tl)")")" != "$d_slot" ] || [ "$d_slot" = "$(left "$(of "$FORKED" hist)" "$(of "$d_o" tl)")" ] || echo ", which a standby had confirmed: $(at "$d_o") may well be the vault's")"
			elif [ "$A_MORE" = 0 ] || [ "$B_MORE" = 0 ]; then CAN=either; fi ;;
		standby/standby )
			SAY="there is no primary"
			if [ "$A_MORE" = 0 ] || [ "$B_MORE" = 0 ]; then CAN=either; fi ;;
		* )
			if [ "$A_IS" = primary ]; then d_p=A d_s=B; else d_p=B d_s=A; fi
			if [ "$(more $d_s)" = 0 ]; then
				V=$d_p; pair_in_order $d_p $d_s; return
			elif [ "$(more $d_p)" = 0 ]; then
				V=$d_s CAN=switch SAY="$(older $d_p)$(at $d_s), the standby, has rows that the primary lacks, as when $(of $d_p NAME) was brought back from an older image. $(holds $d_s). $(holds $d_p)"
				WAY="Run estate.sh promote $vault"; [ "$(of $d_s up)" = yes ] || WAY="Do not start $(of $d_s CL) by hand. $WAY"
				d_off=$(off_first $d_s); [ -z "$d_off" ] || WAY="$(on_psql $d_s "$d_off")  Do that $(off_why $d_s). Then run estate.sh promote $vault"
				only_if_able $d_s; return
			fi
			SAY="$(older $d_p)$(at $d_p), the primary, and $(at $d_s), its standby, have gone separate ways" ;;
	esac
	if [ "$CAN" = either ]; then
		d_t=""; [ "$B_MORE" != 0 ] || d_t="$A_CL"; [ "$A_MORE" != 0 ] || d_t="${d_t:+$d_t or --to=}$B_CL"
		WAY="Run estate.sh promote $vault --to=$d_t. $(holds A). $(holds B)"; return
	fi
	LOOK=yes SAY="$SAY. $(holds A). $(holds B)"; by_hand
}
more() { eval "echo \"\$$1_MORE\""; }

# ssh_said <A|B>: why ssh has no answer: a key that was refused is no host that is down.
ssh_said() { s_w=$(of "$1" why); s_w=${s_w#ended with 255}; [ -z "$s_w" ] || echo ", says ssh:$s_w"; }
# older <A|B>: what comes first when the services use that side, and it lacks what the other
# has. The keyring cannot know there that somebody was erased since.
older() {
	[ "$USED" = "$1" ] || return 0
	echo "First, on $A_NAME as root: systemctl stop $UNITS. They use $(at "$1"), which is older than $(at "$(other "$1")"), and until they stop, what was erased since can be read again. "
}

# pair_in_order <primary> <standby>: one history, and the standby has nothing of its own.
pair_in_order() {
	SAY="$(at "$1") is the vault's primary"
	if [ "$(of "$1" up)" != yes ]; then
		SAY="$SAY, and is stopped" CAN=settle WAY="Run estate.sh rejoin $vault, which starts it"
		if [ "$(of "$2" up)" = yes ] && [ "$(more "$1")" = 0 ] && can_take_over "$2"; then
			CAN="settle switch" WAY="$WAY, or estate.sh promote $vault, which makes $(at "$2") the primary"
		fi
	elif [ "$(later "$(of "$1" end)" "$(of "$2" end)")" != "$(of "$1" end)" ]; then
		SAY="$SAY. $(at "$2"), its standby, has more log than it, with no row in it, and could confirm rows that it does not take" CAN=settle WAY="Run estate.sh rejoin $vault, which copies it again"
	elif [ "$(of "$2" up)" != yes ]; then SAY="$SAY. $(at "$2"), its standby, is stopped" CAN=settle WAY="Run estate.sh rejoin $vault"
	elif [ "$(of "$2" follows)" = unknown ]; then
		SAY="$SAY. Whether $(at "$2") follows it could not be asked, three times in some seconds: $(of "$2" followswhy)" CAN=settle WAY="Ask again: estate.sh verify. Nothing says that this pair is not in order"
	elif [ "$(of "$2" follows)" = no ] && [ -n "$(of "$1" attached)" ]; then
		SAY="$SAY, and has $(at "$2") as attached ($(of "$1" attached)), which says that it is not connected. One of the two is behind" CAN=settle WAY="Ask again in a minute: estate.sh verify. Only if it stays so, run estate.sh rejoin $vault"
	elif [ "$(of "$2" follows)" != streaming ]; then
		SAY="$SAY. $(at "$2") does not follow it$([ "$(of "$2" follows)" != paused ] || echo ": its replay is paused")" CAN=settle WAY="Run estate.sh rejoin $vault"
	elif [ -n "$dsn" ] && [ "$USED" != "$1" ]; then SAY="$SAY, and the services use $dsn" CAN=settle WAY="Run estate.sh rejoin $vault"
	elif ! can_take_over "$2"; then SAY="$SAY. $(at "$2") could not take over: $(of "$2" startwhy)" CAN=settle WAY="Run estate.sh rejoin $vault"
	else
		SAY="$SAY, and $(at "$2") follows it" CAN="ok switch"
		[ -n "$dsn" ] || SAY="$SAY. $A_NAME has no services of the vault yet, as an install stopped before them"
	fi
	host_replaced
}
# only_if_able <A|B>: the side that has to take over, and what is in its way.
only_if_able() {
	can_take_over "$1" || { CAN="" LOOK=yes SAY="$SAY. It cannot take over yet: $(why_not "$1")" WAY=$(make_able "$1"); }
}
can_take_over() { [ "$(of "$1" startable)" = yes ] && [ "$(of "$1" follows)" != paused ]; }

# is_up <A|B>: yes, no or unknown, now, and not as it was when the facts were read.
is_up() {
	u_=$(ask_side "$1" ACT=facts) || u_=""
	case "
$u_
" in *"
up=yes
"* ) echo yes ;; *"
up=no
"* | *"
kind=none
"* ) echo no ;; * ) echo unknown ;; esac
}
# dump_of <A|B>: the command that saves that side's rows, as root on its host. As the vault's
# login, which can log in like that from here on, if it could not before.
dump_of() {
	ask_side "$1" ACT=socket-login >/dev/null 2>&1 || true
	echo "umask 077; su postgres -c 'pg_dump -Fc -p $(of "$1" PORT) -U $APPROLE $DB' >/root/$vault-$(of "$1" CL).dump"
}
# as_it_is <A|B> [<more>]: how to go on with a side that lacks rows it had, when nobody else has them.
as_it_is() { [ -z "$(of "$1" was)" ] || echo ", or go on with $(at "$1") as it is, without those rows: estate.sh promote $vault --with-rows-missing=$(of "$1" CL)${2:-}"; }
# save_first <A|B>: of a side that lacks rows it had: how to take what it still has, before anything else is done.
save_first() {
	[ -n "$(of "$1" was)" ] || return 0
	echo ". Before either, save what $(at "$1") still has, which can be nearly all, and more than your backup. On $(of "$1" NAME), as root: $([ "$(of "$1" up)" = yes ] || echo "pg_ctlcluster ${PG_VERSION:-17} $(of "$1" CL) start; ")$(dump_of "$1")  Then keep that file off $(of "$1" NAME)"
}
# why_not <A|B>, and make_able: why a standby cannot take over, and what changes that.
why_not() {
	if [ -n "$(of "$1" gone)" ]; then echo "a file of the log it would need to start again is missing or short: $(of "$1" gone)"
	elif [ "$(of "$1" log)" = lost ]; then echo "the log it would need to start again was written over"
	elif [ "$(of "$1" log)" != ok ]; then echo "whether it still has the log of all its rows could not be read"
	elif [ "$(of "$1" follows)" = paused ]; then echo "its replay is paused"
	else of "$1" startwhy; fi
}
# off_first <A|B>: the command that cuts a standby off from an older primary, for psql, or nothing. As soon as it runs, within seconds, that one writes
# over the log of a standby which is connected to it, and a person needs longer than that for whatever else is to be done. One that is not
# connected tries again every few seconds as long as it has the address.
off_first() {
	[ "$(of "$(other "$1")" kind)/$(of "$1" up)" = primary/yes ] && [ "$(more "$1")" != 0 ] && [ "$(of "$1" address)" != none ] || return 0
	echo " -c \\\"ALTER SYSTEM SET primary_conninfo = ''\\\" -c 'SELECT pg_reload_conf()'"
}
off_why() { echo "at once: it cuts it off from $(at "$(other "$1")"), which can write over the log that it needs"; }
on_psql() { echo "On $(of "$1" NAME), run: su postgres -c \"psql -v ON_ERROR_STOP=1 -d postgres -p $(of "$1" PORT)$2\""; }
make_able() {
	ma_off=$(off_first "$1")
	if [ "$(of "$1" log)" != ok ]; then echo "Run estate.sh verify, which says what to do"
	elif [ "$(of "$1" follows)" = paused ]; then
		echo "$(on_psql "$1" "$ma_off -c 'SELECT pg_wal_replay_resume()'")  and then estate.sh promote $vault${ma_off:+. Do the first $(off_why "$1")}"
	else
		ma_at="On $(of "$1" NAME)"; [ -z "$ma_off" ] || ma_at="$(on_psql "$1" "$ma_off")  Do that $(off_why "$1"). Then, there"
		echo "$ma_at, take the recovery_target settings out of $(of "$1" CL)'s postgresql.auto.conf (in its data directory) and of its files in /etc/postgresql, and then run estate.sh promote $vault. Do not restart it before"
	fi
}

# host_replaced: the services and their keys are on the vault host alone. One without the
# file that names the database is a new one, which restore gives back what it needs. A
# standby is promoted first: the lost host cannot be a primary any more.
host_replaced() {
	[ "$V" = B ] || [ "$CAN" = switch ] || return 0
	[ "$A_IS" = none ] && [ -z "$dsn" ] || return 0
	WAY="$A_NAME has none of the vault's keys: it was replaced. Run estate.sh restore $vault, and then ONLY=$A_NAME estate.sh install"
	if [ "$CAN" = switch ]; then WAY="$A_NAME has none of the vault's keys: it was replaced. Run estate.sh promote $vault, then estate.sh restore $vault, and then ONLY=$A_NAME estate.sh install"
	else CAN=restore; fi
}

# lost_log <A|B>: the first aid for a standby whose own log was written over.
lost_log() {
	l_p=$(at "$(other "$1")") l_cl=$(of "$1" CL) l_n=$(of "$1" NAME)
	if [ -n "$(of "$1" gone)" ]; then
		SAY="$(at "$1"), a standby, lacks a part of the log that it would need to start again with all its rows: the file $(of "$1" gone) in its pg_wal is missing or short"
		if [ "$(of "$1" up)" = yes ]; then
			SAY="URGENT: $SAY. It still answers. Its last row is of $(of "$1" last)"
			WAY="Do not stop or restart $l_cl, nor $l_n: a restart can lose rows. Now, on $l_n: $(dump_of "$1")  Then keep that file off $l_n, and ask for help before anything else is run on this vault"
		else SAY="$SAY. It is stopped" WAY="Do not start $l_cl: it could come up with fewer rows. Keep its data directory as it is, and ask for help"; fi
		return
	fi
	if [ "$(of "$1" up)" = yes ]; then
		SAY="URGENT: $(at "$1"), a standby, has rows that $l_p lacks, and has lost the log it would need to start again: $l_p was brought back from an older image and wrote over it. It still answers. Its last row is of $(of "$1" last)"
		WAY="Do not stop or restart $l_cl, nor $l_n: a restart loses those rows. Now, 1. on $A_NAME: systemctl stop $UNITS  (until then, what was erased since that image can be read again)  2. on $l_n: $(dump_of "$1")  Then keep that file off $l_n, and ask for help before anything else is run on this vault"
	else
		SAY="$(at "$1"), a standby, is stopped and has lost the log it needs to start with all its rows: $l_p wrote over it"
		WAY="Do not start $l_cl: it would come up with fewer rows. No command mends it. Keep its data directory as it is, and ask for help"
	fi
}

# by_hand: what a person does when each side may have rows that the other lacks.
by_hand() {
	WAY="No command here may drop either. Decide which is the vault's. Then, on the OTHER host, as root, with its cluster (${A_CL} on $A_NAME, ${B_CL} on $B_NAME): pg_ctlcluster ${PG_VERSION:-17} CLUSTER stop; d=\$(readlink -f /var/lib/postgresql/${PG_VERSION:-17}/CLUSTER); mv \"\$d\" \"\$d.kept-$(date -u +%Y%m%dT%H%M%SZ)\"; pg_dropcluster ${PG_VERSION:-17} CLUSTER. After that estate.sh verify says how to go on. Keep that directory: it has the only copy of those rows"
}

# A note in $STATE/fence-audit.log, made before the action it records, so a
# forced promotion is on file even when what follows fails.
audit() {
	printf '%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${USER:-unknown}" "$*" >>"$STATE/fence-audit.log" ||
		fail "could not write $STATE/fence-audit.log; nothing has been changed"
	on_disk "$STATE/fence-audit.log"
}

# settle <A|B>: that side is the primary the vault uses, the other its synchronous standby,
# and the services run. What is so already stays.
settle() {
	N=$1 O=$(other "$1") cloned=no
	since=$(date -u +%Y%m%dT%H%M%SZ)
	if [ "$(of "$N" up)" != yes ]; then
		step "$vault: start $(at "$N")"
		side "$N" ACT=up || fail "$vault: $(at "$N") does not start (its log is above). Nothing else was changed. If $(at "$O") is its standby and has all its rows, estate.sh promote $vault makes that one the primary"
	fi
	if [ "$USED" != "$N" ]; then
		step "$vault: hold or stop the vault services"
		promote_on "$A_PUB" ACT=fence CL="''" UNITS="'$UNITS'" || fail "$vault: the services on $A_NAME did not stop; run estate.sh rejoin $vault again"
	fi
	APP_FROM=""; [ "$N" = A ] || [ "$B_IP" = 127.0.0.1 ] || APP_FROM=$A_IP
	side "$N" ACT=serve ALONE="$O_GONE" PEER="$(of "$O" PEER)" DB="$DB" APPROLE="$APPROLE" APP_FROM="'$APP_FROM'" || fail "$vault: $(at "$N") could not be set up as the primary; run estate.sh rejoin $vault again"
	if [ "$O_GONE" = yes ]; then
		if [ "$(of "$O" PUB)" = "$A_PUB" ]; then
			warn "$vault: the services are on $A_NAME, which is down. When it is back, run estate.sh rejoin $vault. When it is replaced: estate.sh push, estate.sh restore $vault, and ONLY=$A_NAME estate.sh install"
			return 0
		fi
		repoint; promote_on "$A_PUB" ACT=start UNITS="'$START_UNITS'" READY_PORTS="''"
		warn "$vault has no standby: it takes no new $TAKES until $(of "$O" NAME) is back and estate.sh rejoin $vault has run"
		return 0
	fi
	# A standby that is only stopped, or lost its connection, is started; else it is made again.
	follows=no
	if [ "$(of "$O" kind)" = standby ] && [ "$(of "$O" tl)" = "$(of "$N" tl)" ] && [ "$SAME" = yes ] && can_take_over "$O" &&
		[ "$(later "$(of "$N" end)" "$(of "$O" end)")" = "$(of "$N" end)" ]; then
		if [ "$(of "$O" up)" = yes ] && [ "$(of "$O" follows)" = streaming ]; then follows=yes
		else
			# With the password and the address that there are now: a copy of the whole database
			# would cost more.
			step "$vault: $(at "$O") follows $(at "$N") again"
			if side "$O" ACT=follow PEER="$(of "$N" PEER)" PEERPORT="$(of "$N" PORT)" REPL_VAR="$REPL_VAR" PG_KEEP_TRIES="${PG_KEEP_TRIES:-15}" UP_TRIES=30 && side "$N" ACT=attached COUNT=15; then follows=yes; fi
		fi
	fi
	if [ "$follows" = no ]; then
		step "$vault: $(at "$O") becomes a new copy of $(at "$N")"
		audit "$vault: $(at "$O") ($(of "$O" kind)) is replaced by a copy of $(at "$N")"
		side "$O" ACT=fence UNITS="''" || fail "$vault: $(at "$O") could not be verified stopped, and stays as it is; run estate.sh rejoin $vault again"
		side "$O" ACT=rebuild PEER="$(of "$N" PEER)" PEERPORT="$(of "$N" PORT)" REPL_VAR="$REPL_VAR" ||
			fail "$vault: the copy of $(at "$N") into $(at "$O") failed; run estate.sh rejoin $vault again"
		cloned=yes
	fi
	side "$N" ACT=sync || fail "$vault: the pair did not become synchronous; run estate.sh rejoin $vault again"
	if [ -z "$dsn" ]; then
		# An install was cut before it wrote what the services need: there is none to point or start.
		say "$vault: the pair is in order, and $A_NAME has no services of the vault yet, as an install stopped before them. $([ "$N" = A ] && echo "Run estate.sh install" || echo "Run estate.sh promote $vault, which brings the database back to $A_NAME, and then estate.sh install")"
		copies_after "$since"; return 0
	fi
	if [ "$USED" != "$N" ]; then repoint; fi
	step "$vault: the services"
	promote_on "$A_PUB" ACT=start START_VERB="$([ "$cloned$USED" = "no$N" ] && echo start || echo restart)" UNITS="'$START_UNITS'" READY_PORTS="'$READY_PORTS'" || fail "$vault: the services on $A_NAME did not come back"
	copies_after "$since"
	cmd_replication_on "$(of "$N" PUB)" "$(of "$N" PORT)"
}
repoint() {
	step "$vault: the services use $(at "$N")"
	d_h=localhost; [ "$N" = A ] || [ "$B_IP" = 127.0.0.1 ] || d_h=$B_IP
	promote_on "$A_PUB" ACT=repoint DSN_FILES="'$DSN_FILES'" DSN_HOST="$d_h" DSN_PORT="$(of "$N" PORT)" || fail "$vault: the services could not be pointed at $(at "$N"); run estate.sh rejoin $vault again"
}

# switch_to <A|B>: that side, a standby that can take over, becomes the primary. The other
# is stopped first and, stopped, is asked again whether it has anything more.
switch_to() {
	T=$1 O=$(other "$1") t_had=$(more "$1") o_was=$(of "$(other "$1")" kind)
	# Before anything is stopped, whatever led here.
	if [ "$(of "$T" log)" != ok ] || ! can_take_over "$T"; then
		fail "$vault: $(at "$T") cannot take over: $(why_not "$T"). Nothing has been changed. $(make_able "$T")"
	fi
	say "$vault: $SAY"
	# Not when the standby has more than this primary, which would write a checkpoint over it.
	if [ "$t_had" = 0 ] && [ "$(of "$O" kind)$(of "$O" up)" = primaryyes ] && [ "$(of "$T" up)" = yes ]; then
		s_cp=$(ask_side "$O" ACT=checkpoint) && [ -z "$s_cp" ] || ask_side "$T" ACT=checkpoint AFTER="$s_cp" >/dev/null || true
	fi
	step "$vault: hold or stop the vault services, and fence $(at "$O")"
	promote_on "$A_PUB" ACT=fence CL="''" UNITS="'$UNITS'" || fail "$vault: the services on $A_NAME did not stop; nothing has been promoted. Run estate.sh rejoin $vault, which starts them"
	# A clean stop ends with a checkpoint, which goes to the standby. One that is ahead would
	# write it over its own log, and could not be promoted after that. So such a standby is cut
	# off first, and this primary, which has nothing of its own, is stopped without. The
	# standby stays cut off, also when this ends in a refusal: the primary may start again
	# with its host, and must not reach it.
	if [ "$t_had" != 0 ] && ! side "$T" ACT=cut-off; then back_to "$O" "$(at "$T") could not be cut off from $(at "$O")"; fi
	s_mode=fast; [ "$t_had" = 0 ] || s_mode=immediate
	if [ "$O_GONE" != yes ] && [ "$(of "$O" kind)" != none ] && ! side "$O" ACT=fence MODE="$s_mode" UNITS="''"; then
		back_to "$O" "$(at "$O") could not be verified stopped"
	fi
	if [ "$O_GONE" != yes ]; then
		both_facts
		# The old primary went on until it was stopped, and can have written over the log of a
		# standby that was ahead of it.
		if [ "$(of "$T" kind)" = standby ] && [ "$(of "$T" log)" = lost ]; then
			lost_log "$T"
			fail "$vault: $SAY. Nothing has been promoted. $(at "$O") and the services on $A_NAME are stopped, and stay so: started, that one would write over more. $WAY"
		fi
		[ "$(of "$T" kind)" = standby ] && [ "$(of "$T" log)" = ok ] || back_to "$O" "what $(at "$T") holds could not be read once $(at "$O") was stopped"
		if [ "$o_was" = primary ] || [ "$o_was" = standby ]; then
			compare || back_to "$O" "whether $(at "$O") has more than $(at "$T") could not be read once it was stopped (above)"
			[ "$(more "$O")" = 0 ] || back_to "$O" "$(holds "$O")"
		fi
	fi
	step "$vault: promote $(at "$T")"
	if ! take_over "$T"; then
		if [ "$O_GONE" != yes ] && [ "$(of "$O" kind)" = primary ] && ask_side "$T" ACT=facts | grep -qx kind=standby; then back_to "$O" "$(at "$T") did not become a primary"; fi
		fail "$vault: $(at "$T") did not become a primary. Run estate.sh verify, which says how to go on"
	fi
	if [ "$O_GONE" != yes ]; then
		both_facts
		# Without it settle would not know what the old primary has.
		case $o_was in primary | standby ) compare || fail "$vault: $(at "$T") was promoted, and is the primary now. The rest is not done: the services on $A_NAME are stopped, and the vault serves nobody until you run estate.sh rejoin $vault, which goes on from here" ;; esac
	else is_primary "$T"; fi
	settle "$T"
}
# take_over <A|B>: that side is started if need be, and promoted, by what was read of it: how far it was, and whether that
# was by the end of its log alone (pg_judge in lib.sh).
take_over() {
	set -- "$1" READ="$(of "$1" read)" TL="$(of "$1" tl)" DID="$(of "$1" did)"
	side "$1" ACT=up "$2" "$3" "$4" && side "$1" ACT=promote "$2" "$3" "$4"
}
# apart: when the hosts of the two sides, which both answer here, do not reach each other on
# the estate's network: between which addresses, and what to do. A promotion would then wait
# for that network with the vault stopped.
apart() {
	[ "$B_IP" != 127.0.0.1 ] || return 0
	a_l=""
	for a_s in A B; do
		a_o=$(other $a_s)
		a_w=$(ask_side $a_s ACT=reach PEER="$(of $a_o PEER)" PEERPORT="$(of $a_o PORT)") || a_w="it did not say$(why_asked)"
		[ "$a_w" = reached ] || a_l="${a_l:+$a_l; }from $(of $a_s NAME) to $(of $a_o PEER):$(of $a_o PORT): ${a_w:-no answer}"
	done
	[ -n "$a_l" ] || return 0
	a_p=$(other "${V:-A}") a_first=""
	if [ "$(of "$a_p" kind)$(of "$a_p" up)" = primaryyes ] && [ "$(of "$V" kind)" = standby ]; then
		a_first="First stop the older side, on $(of "$a_p" NAME) as root: systemctl stop $UNITS; pg_ctlcluster --skip-systemctl-redirect ${PG_VERSION:-17} $(of "$a_p" CL) stop -m immediate. Then give the network back"
	fi
	echo "$A_NAME and $B_NAME do not reach each other on the estate's own network ($a_l). ${a_first:-Give them that network back (its tunnel, VLAN or cable)}, and run this again"
}
together() {
	t_a=$(apart)
	[ -z "$t_a" ] || fail "$vault: $t_a. Nothing has been changed"
}

# is_primary <A|B>: what settle needs of the side just promoted when the other is lost. Asked
# for its facts it would read its log once more, with the vault down.
is_primary() {
	p_now="$(printf '\nup=yes\nkind=primary')"
	if [ "$1" = A ]; then A_FACTS=$A_FACTS$p_now; else B_FACTS=$B_FACTS$p_now; fi
}
# back_to <A|B> <why>: nothing was promoted, and that side and the services run again. Not
# when the other side has rows that this one lacks: started, it would write its own log over
# the one that those rows need.
back_to() {
	if [ "$t_had" != 0 ]; then
		b_t=$(other "$1") b_save=""
		[ "$(is_up "$b_t")" = no ] || b_save="save the rows of $(at "$b_t") to a file, on $(of "$b_t" NAME): $(dump_of "$b_t"). Then "
		b_how="$(at "$b_t") has rows that $(at "$1") lacks, and that one would write over the log they need"
		b_up=$(is_up "$1")
		if [ "$b_up" != no ]; then
			fail "$vault: $2. Nothing has been promoted. $(at "$1") $([ "$b_up" = yes ] && echo "still runs" || echo "may still run, as $(of "$1" NAME) did not say"), and the services on $A_NAME are stopped. $b_how. Stop it now, on $(of "$1" NAME) as root: pg_ctlcluster --skip-systemctl-redirect ${PG_VERSION:-17} $(of "$1" CL) stop -m immediate. Then ${b_save}run estate.sh promote $vault again"
		fi
		fail "$vault: $2. Nothing has been promoted. $b_how, so $(at "$1") and the services on $A_NAME stay stopped. Do not start $(of "$1" CL). First ${b_save}see why $(of "$b_t" CL) was not promoted (above, and in its log), and run estate.sh promote $vault again"
	fi
	if [ "$o_was" != primary ] || ! side "$1" ACT=up; then fail "$vault: $2. Nothing has been promoted, and the services on $A_NAME are held or stopped. Run estate.sh verify, which says how to go on"; fi
	promote_on "$A_PUB" ACT=start UNITS="'$START_UNITS'" READY_PORTS="'$READY_PORTS'" || warn "the services on $A_NAME did not come back; start them: systemctl start $START_UNITS"
	fail "$vault: $2. Nothing has been promoted: $(at "$1") is the primary as before, and the services run on it"
}

# A data directory that was replaced can hold the key of a person erased since. One that
# this run replaced goes as soon as it is shown to hold nothing the vault lacks. Whatever
# else there is stays until the operator says so, and is listed.
KEPT="is not complete while this copy exists: it can hold the key of someone erased since, or a card sealed under a key given up since"

# copies_of: "<side> <directory> <size> <date>" of each copy of this vault, and "<side> ?"
# for a host that did not say.
copies_of() {
	for c_s in A B; do
		[ "$c_s" = A ] || [ "$B_PUB" != "$A_PUB" ] || return 0
		if c_l=$(ask_side $c_s ACT=copies VAULT="$vault"); then [ -z "$c_l" ] || printf '%s\n' "$c_l" | sed "s/^/$c_s /"; else echo "$c_s ?"; fi
	done
}
not_asked() { echo "$(of "$1" NAME) did not say whether it has copies of this vault that were set aside. An erasure is not complete while there is one. Ask again: estate.sh discard-copies $vault"; }
# copy_holds <A|B> <directory>: nothing, or why it may hold something that the vault lacks.
# The vault's side is N, and its pair is in order.
co_own="ROWS THAT THE VAULT LACKS"
copy_holds() {
	h_a=$A_FACTS h_b=$B_FACTS
	ask_copy() { answer promote_on "$(of "$CO_ON" PUB)" DIR="$CO_DIR" "$@"; }
	ask_n() { ask_side "$CO_N" "$@"; }
	CO_ON=$1 CO_DIR=$2 CO_N=$N
	A_FACTS=$(ask_copy ACT=copy-facts) && A_FACTS=$(printf '%s\n' "$A_FACTS" | plain) || A_FACTS=""
	B_FACTS=$(facts "$N")
	co_kind=$(of A kind) co_says=""
	case $co_kind in primary | standby ) ;; * ) co_says="its files cannot be read: ${co_kind:-no answer}" ;; esac
	[ -n "$co_says" ] || [ -n "$(of B sys)" ] || co_says="$(at "$N") did not say what it has"
	[ -n "$co_says" ] || [ "$(of A sys)" = "$(of B sys)" ] || co_says="it is of another database"
	[ -n "$co_says" ] || case $co_kind/$(of A log) in primary/* | standby/ok ) ;; standby/lost ) co_says="IT MAY HAVE $co_own: a part of its log is gone, damaged or written over" ;; * ) co_says="its log could not be read" ;; esac
	# The end of its log is proved, and not only found: it was shut down, and says so.
	[ -n "$co_says" ] || case $(of A state) in "shut down" | "shut down in recovery" ) ;; * ) co_says="it was not shut down cleanly" ;; esac
	if [ -z "$co_says" ]; then
		A_ASK=ask_copy B_ASK=ask_n; compare || exit 1; A_ASK="ask_side A" B_ASK="ask_side B"
		[ "$SAME" = yes ] || co_says="the log that would show whether the vault has all of it is gone"
		[ -n "$co_says" ] || [ "$A_MORE" = 0 ] || co_says="IT HAS $co_own ($A_MORE commits)"
	fi
	A_FACTS=$h_a B_FACTS=$h_b
	echo "${co_says:-nothing}"
}
# copies_after <time>: the last step of settle and install. The vault has shown by now that
# it works, with its standby.
copies_after() {
	copies_of >"$STATE/.copies"
	while read -r ca_s ca_d _ <&3; do
		[ -n "${ca_d:-}" ] || continue
		[ "$ca_d" != "?" ] || { warn "$vault: $(not_asked "$ca_s")"; continue; }
		ca_at=${ca_d##*.stale-}
		case $ca_d in
			*.removing-* ) ca_why=nothing ;; # it was shown, and its removal cut short
			*.kept-* ) continue ;;
			* ) [ "$(printf '%s\n%s\n' "$1" "$ca_at" | sort | head -n 1)" = "$1" ] || continue # of an earlier run
				ca_why=$(copy_holds "$ca_s" "$ca_d") || ca_why="it could not be compared" ;;
		esac
		if [ "$ca_why" = nothing ]; then
			audit "$vault: removing $ca_d on $(of "$ca_s" NAME): $(at "$N") has all that is in it"
			promote_on "$(of "$ca_s" PUB)" ACT=remove DIR="$ca_d" BY="'estate.sh ${CMD:-install}'" ||
				warn "$ca_d on $(of "$ca_s" NAME) was not removed"
		else
			case $ca_why in *"$co_own"* ) warn "$vault: $ca_d on $(of "$ca_s" NAME) was kept: $ca_why. Keep it until somebody has looked at them (docs/ESTATE.md, \"Copies that are left\")"; continue ;; esac
			warn "$vault: $ca_d on $(of "$ca_s" NAME) was kept: $ca_why. An erasure $KEPT. To remove it: estate.sh discard-copies $vault $ca_d"
		fi
	done 3<"$STATE/.copies"
	rm -f "$STATE/.copies"
	forget_deleted
}
# forget_deleted: the keyring's clean-up asks in each run for every server that had a copy. One whose
# directory was deleted on its own host is no more, and the vault is told so: by the name that was
# read there before it went, never by one from a list. Told again until the vault has it.
forget_deleted() {
	[ "$vault" = keyring ] || return 0
	for fd_s in A B; do
		[ "$fd_s" = A ] || [ "$B_PUB" != "$A_PUB" ] || return 0
		fd_l=$(ask_side $fd_s ACT=deleted) || { warn "keyring: $(of $fd_s NAME) did not say which directories were deleted there. The clean-up of erased keys waits until it was asked: estate.sh discard-copies keyring"; continue; }
		printf '%s\n' "$fd_l" >"$STATE/.deleted"
		while read -r fd_n fd_by <&5; do
			[ -n "${fd_n:-}" ] || continue
			fd_by=$(printf '%s' "$fd_by" | tr -cd 'A-Za-z0-9 ._-')
			if fd_out=$(side "$N" ACT=forget-place PLACE="server:$fd_n" BY="'$fd_by'"); then side $fd_s ACT=forgotten PLACE="$fd_n"; audit "keyring: the clean-up no longer asks for the server $fd_n, deleted by $fd_by"
			else warn "keyring: the vault was not told that the server $fd_n is no more, so its clean-up waits for it: $(printf '%s\n' "$fd_out" | tail -n 1). Run estate.sh discard-copies keyring"; fi
		done 5<"$STATE/.deleted"
		rm -f "$STATE/.deleted"
	done
}
# list_copies: each copy that is there, with what it means.
list_copies() {
	copies_of | while read -r lc_s lc_d lc_size lc_date; do
		[ "$lc_d" != "?" ] || { echo "  copy     $(not_asked "$lc_s")"; echo "$(of "$lc_s" NAME)" >>"$STATE/.verify-failed"; continue; }
		echo "  copy     $(of "$lc_s" NAME):$lc_d, $lc_size, last written $lc_date. An erasure $KEPT. estate.sh discard-copies $vault looks whether it can go"
	done
}

# cmd_discard_copies <vault> [<directory>...]: removes the copies that hold nothing the
# vault lacks, and the ones that are named.
cmd_discard_copies() {
	load_inventory
	pair_state "${1:-}"; shift
	case $CAN in ok* ) ;; * ) fail "$vault: $SAY. ${WAY:+$WAY. }No copy is removed before the pair is in order" ;; esac
	N=$V left=0 silent=""
	case ${1:-} in
		--lost-server )
			# There is no directory to read it from. Only a person knows that a host is gone for good.
			[ "$vault" = keyring ] && [ $# = 2 ] || fail "usage: estate.sh discard-copies keyring --lost-server <name>, which the clean-up's message has"
			case $2 in *[!0-9a-f]* ) fail "a server's name has 16 letters and digits, 0 to 9 and a to f" ;; esac
			[ "${#2}" = 16 ] || fail "a server's name has 16 letters and digits"
			audit "keyring: $(printf %s "${USER:-unknown}") says that the server $2 is lost for good"
			side "$N" ACT=forget-place PLACE="server:$2" BY="'$(printf %s "${USER:-unknown}" | tr -cd 'A-Za-z0-9._-'), estate.sh discard-copies --lost-server'" || fail "keyring: the vault was not told (above)"
			say "keyring: the clean-up no longer asks for it. If that host is found again, destroy its disk"; return 0 ;;
		--before-restore )
			[ "$vault" = keyring ] && [ $# = 1 ] || fail "usage: estate.sh discard-copies keyring --before-restore"
			br_l=$(ask_side "$N" ACT=before-restore) || fail "keyring: $(at "$N") did not say which servers it knows. Nothing was changed"
			[ -n "$br_l" ] || { say "keyring: it knows no server from before a restore"; return 0; }
			printf '%s\n' "$br_l" | LC_ALL=C tr -cd ' -~\n' >"$STATE/.places"
			while read -r br_p br_about <&5; do
				br_about=$(printf '%s' "$br_about" | LC_ALL=C tr -cd ' -~' | cut -c1-200)
				audit "keyring: ${USER:-unknown} says that $br_p ($br_about), from before the restore, is no more"
				side "$N" ACT=forget-place PLACE="$br_p" BY="'$(printf %s "${USER:-unknown}" | tr -cd 'A-Za-z0-9._-'), estate.sh discard-copies --before-restore'" || fail "keyring: the vault was not told of $br_p (above). Run this again"
				say "keyring: no more: $br_p $br_about"
			done 5<"$STATE/.places"
			rm -f "$STATE/.places"; return 0 ;;
	esac
	copies_of >"$STATE/.copies"
	while read -r dc_s dc_d dc_size dc_date <&3; do
		[ -n "${dc_d:-}" ] || continue
		[ "$dc_d" != "?" ] || { silent="$silent$(not_asked "$dc_s"). "; continue; }
		dc_named=no; for dc_a in "$@"; do [ "$dc_a" != "$dc_d" ] || dc_named=yes; done
		dc_why=$(copy_holds "$dc_s" "$dc_d") || dc_why="it could not be compared"
		# What a person set aside goes when a person names it.
		case $dc_d in *.kept-* ) [ "$dc_named" = yes ] || case $dc_why in nothing ) dc_why="it was set aside by hand" ;; *"$co_own"* ) ;; * ) dc_why="it was set aside by hand, and IT MAY HAVE $co_own: $dc_why" ;; esac ;; esac
		if [ "$dc_why" = nothing ] || [ "$dc_named" = yes ]; then
			audit "$vault: removing $dc_d on $(of "$dc_s" NAME) ($dc_size, $dc_date): $([ "$dc_why" = nothing ] && echo "the vault has all that is in it" || echo "named by the operator; $dc_why")"
			promote_on "$(of "$dc_s" PUB)" ACT=remove DIR="$dc_d" BY="'estate.sh discard-copies'" || left=1
		else
			left=1
			case $dc_why in *"$co_own"* ) say "$(of "$dc_s" NAME):$dc_d ($dc_size, $dc_date) stays: $dc_why. Keep it until somebody has looked at them (docs/ESTATE.md, \"Copies that are left\")"; continue ;; esac
			say "$(of "$dc_s" NAME):$dc_d ($dc_size, $dc_date) stays: $dc_why. If you need nothing of it, name it: estate.sh discard-copies $vault $dc_d"
		fi
	done 3<"$STATE/.copies"
	rm -f "$STATE/.copies"
	forget_deleted
	[ -z "$silent" ] || fail "$vault: ${silent%. }"
	[ "$left" = 0 ] && say "$vault: there is no copy outside the pair" || true
}

cmd_promote() {
	load_inventory
	want="" down="" to="" lacking="" TAKEN=""
	for arg in "$@"; do
		case $arg in
			--old-primary-is-down=* ) down=${arg#*=} ;;
			--to=* ) to=${arg#*=} ;;
			--with-rows-missing=* ) lacking=${arg#*=} ;;
			-* ) fail "usage: estate.sh promote custody|keyring [--to=<cluster>] [--old-primary-is-down=powered-off|isolated] [--with-rows-missing=<cluster>]" ;;
			* ) [ -z "$want" ] || fail "usage: estate.sh promote custody|keyring"; want=$arg ;;
		esac
	done
	case $down in
		"" | powered-off | isolated ) ;;
		* ) fail "--old-primary-is-down takes powered-off or isolated: how the old primary was fenced" ;;
	esac
	O_GONE=no
	pair_state "$want" "${down:+lost}"
	if [ -n "$lacking" ]; then
		case $lacking in "$A_CL" ) t=A ;; "$B_CL" ) t=B ;; * ) fail "--with-rows-missing is $A_CL (on $A_NAME) or $B_CL (on $B_NAME)" ;; esac
		[ -n "$(of $t was)$(of $t judged)" ] || fail "$vault: $(at $t) is not known to lack rows that it had. Nothing has been changed. Run it without --with-rows-missing"
		[ "$LACKS" = $t-lost ] || [ -z "$(of $t was)" ] || fail "$vault: $(at "$(other $t)") has all those rows. Nothing has been changed. Run estate.sh rejoin $vault"
		case $(of "$(other $t)" kind) in none ) ;; unreachable ) [ -n "$down" ] || fail "$vault: $SAY. Nothing has been changed. $WAY" ;; * ) fail "$vault: $(at "$(other $t)") is still there, and may have rows that $(at $t) lacks. Set it aside first. Nothing has been changed. $WAY" ;; esac
		if [ -n "$(of $t was)" ]; then # and else it was cut later than that, and goes on
			audit "promote $vault: the operator goes on with $(at $t) as it is: $(of $t why)"
			warn "$vault: going on with $(at $t) without the rows that it lacks (recorded in $STATE/fence-audit.log)"
			side $t ACT=as-it-is || fail "$vault: $(of $t NAME) did not do it (above). Run this again"
		fi
		TAKEN=$t; pair_state "$want" "${down:+lost}"
	fi
	if [ -n "$to" ]; then
		case $to in "$A_CL" ) t=A ;; "$B_CL" ) t=B ;; * ) fail "--to is $A_CL (on $A_NAME) or $B_CL (on $B_NAME)" ;; esac
	else t=""; fi
	case " $CAN " in "  " | *" forced "* ) ;; * ) together ;; esac
	[ -z "$down" ] || [ "$LOOK" != yes ] || fail "$vault: $SAY. Nothing has been changed. $WAY"
	[ -z "$down" ] || [ "$CAN" = forced ] || fail "$vault: both hosts answer, or the one that does is no standby; run it without --old-primary-is-down"
	case " $CAN " in
		*" forced "* )
			[ -n "$down" ] || fail "$vault: $SAY. An unreachable host may still be taking writes, so nothing has been changed. $WAY. The statement is recorded in $STATE/fence-audit.log"
			t=$(other "$V") O_GONE=yes
			[ "$(of "$t" kind)" = primary ] || can_take_over "$t" || fail "$vault: $(at "$t") cannot take over ($(of "$t" startwhy)$([ "$(of "$t" follows)" != paused ] || echo "its replay is paused")); nothing has been changed"
			audit "promote $vault: $(at "$V") unreachable, operator states it is $down; promoting $(at "$t"), whose last row is of $(of "$t" last), without fencing it"
			warn "$(at "$V") is unreachable; promoting on your statement that it is $down (recorded in $STATE/fence-audit.log)"
			if [ "$V" = A ] || [ "$(of "$t" kind)" = primary ]; then
				# With A its host has the services, and does not answer either.
				step "$vault: promote $(at "$t")"
				take_over "$t" || fail "$vault: $(at "$t") did not become a primary. Run estate.sh verify"
				is_primary "$t"; [ "$V" != A ] || USED=B; settle "$t"
			else switch_to "$t"; fi ;;
		*" either "* )
			[ -n "$t" ] || fail "$vault: $SAY. $WAY"
			[ "$(more "$(other "$t")")" = 0 ] || fail "$vault: $(holds "$(other "$t")"). Nothing has been changed. $WAY"
			if [ "$(of "$t" kind)" = primary ]; then settle "$t"; else switch_to "$t"; fi ;;
		*" switch "* )
			[ "$V" != A ] || [ "$A_IS" != none ] || [ -n "$dsn" ] || O_GONE=yes # a new host, with nothing of the vault yet
			case $CAN in ok* ) t_=$(other "$V") ;; *settle* ) t_=$(other "$V") ;; * ) t_=$V; [ "$(of "$V" kind)" = standby ] || t_=$(other "$V") ;; esac
			[ -z "$t" ] || [ "$t" = "$t_" ] || fail "$vault: $(at "$t") is the primary already"
			switch_to "$t_" ;;
		*" settle "* )
			if [ "$TAKEN" = "$V" ]; then settle "$V"
			elif [ "$USED" != "$V" ] || [ "$(of "$(other "$V")" kind)" = primary ]; then
				say "$vault: an earlier promote stopped part-way, or its old primary is back; finishing it"
				settle "$V"
			else fail "$vault: $SAY, so it cannot take over as it is. Nothing has been changed. $WAY"; fi ;;
		* ) fail "$vault: $SAY. Nothing has been changed. ${WAY:-Run estate.sh install}" ;;
	esac
}

# cmd_rejoin <vault>: puts the pair in order, whatever broke it.
cmd_rejoin() {
	load_inventory
	O_GONE=no
	pair_state "${1:-}"
	case $CAN in *settle* | ok* ) say "$vault: $SAY" ;; esac
	case $CAN in
		ok* ) say "nothing to do"; cmd_replication_on "$(of "$V" PUB)" "$(of "$V" PORT)" ;;
		*settle* ) together; settle "$V" ;;
		* ) fail "$vault: $SAY. Nothing has been changed. ${WAY:-Run estate.sh install}" ;;
	esac
}

cmd_replication_on() {
	step "pg_stat_replication on the primary (port $2)"
	promote_on "$1" ACT=replication CL=- PORT="$2" QUICK=yes
}

cmd_replication() {
	load_inventory
	pair_state "${1:-}"
	say "$vault: $SAY"
	[ -z "$V" ] || [ "$(of "$V" up)" != yes ] || cmd_replication_on "$(of "$V" PUB)" "$(of "$V" PORT)"
}

# ----------------------------------------------------------------- backup-keys --
#
# The two KEKs are made on the keyring's host and are nowhere else. Without them nothing in
# that vault can be read again. The host packs them itself, encrypted for the certificate of
# whoever keeps them, and this machine only ever has that file. A copy that nobody has opened
# does not count: there is a random word in it, of which this machine has the digest. The
# holder opens it with --verify, on a machine of their own, and reads out the word; --opened
# takes it, and verify is quiet about that copy from then on.

# What a copy has, and all that is ever put back from one.
KEYS_FILES="etc/xogta/keyring/kek etc/xogta/keyring/kek-restricted etc/xogta/keyring/kek-prior etc/xogta/keyring/kek-restricted-prior
etc/xogta/keyring/dsn etc/xogta/keyring/api-token etc/xogta/keyring/restricted-capability etc/xogta/keyring.env etc/xogta/keyring-db.env etc/xogta/keyring-pg.env"

# KEYS_HOST: for the keyring's host, before KEYS_SCRIPT and before KEYS_BACK.
KEYS_HOST='
K=/etc/xogta/keyring BIN=/opt/xogta/keyring/current/bin/artio-keyringd
has() { for h in "$K/kms/active/current/$1".[0-9]*; do [ ! -e "$h" ] || return 0; done; return 1; }
# In memory, and gone when this ends, also by a hang-up: dash runs no EXIT trap for a signal.
in_memory() { umask 077; d=$(mktemp -d /run/xogta-keys.XXXXXX); trap "rm -rf $d" EXIT; trap "exit 1" INT TERM HUP; }
# opens_rows <kek version> <directory of the key files>: 0 when a start with them would have its
# keys, 1 when not, 2 when this release cannot say.
opens_rows() {
	[ -x "$BIN" ] || fail "this host has no keyring: $BIN is not there. Install it first"
	usage=$("$BIN" -h 2>&1) || true
	case $usage in *-migrate* ) ;; * ) fail "$BIN does not run, so whether these keys open the rows is not known" ;; esac
	case $usage in *-check-keks* ) ;; * ) return 2 ;; esac
	(
		for k in KEK:kek KEK_RESTRICTED:kek-restricted KEK_PRIOR:kek-prior KEK_RESTRICTED_PRIOR:kek-restricted-prior DSN:dsn; do
			[ ! -e "$2/${k#*:}" ] || export "ARTIO_KEYRING_${k%%:*}_FILE=$2/${k#*:}"
		done
		ARTIO_KEYRING_DSN_FILE=$(dsn_for_root "$2/dsn") || exit 1
		exec "$BIN" -require-secret-files -kek-version "$1" -check-keks
	) >&2 || return 1
}
# vault_of <dsn file>: the id of the vault in that database.
vault_of() {
	dsn=$(dsn_clean "$1") || return 1
	rest=${dsn#*://}
	(PGUSER=${rest%%:*} rest=${rest#*:}; PGPASSWORD=${rest%%@*} rest=${rest#*@}; at=${rest%%/*} rest=${rest#*/}
		PGHOST=${at%:*} PGPORT=${at##*:} PGDATABASE=${rest%%\?*} PGSSLMODE=verify-full PGSSLROOTCERT=/etc/xogta/tls/ca.pem
		export PGUSER PGPASSWORD PGHOST PGPORT PGDATABASE PGSSLMODE PGSSLROOTCERT
		id_is=$(psql -XqtAc "SELECT vault_id FROM vault_state") || exit 1
		# The login owns that table, and this goes into the list of a copy: an id, and nothing else.
		[ "${#id_is}" = 36 ] || exit 1; case $id_is in *[!0-9a-f-]* ) exit 1 ;; esac; echo "$id_is")
}
'

# KEYS_SCRIPT says first where the KEKs are: in files there, in a KMS, or that it cannot be
# told, and why. DO=which prints "kms", or "unsure" and why, or a mark of each KEK there is, by
# which a copy is known to have it. DO=pack prints the copy, in base64, and on the other stream
# what is said of it.
KEYS_SCRIPT='
echo xogta-answer
[ "$DO" != which ] || for l in /run/xogta-keys.*; do [ ! -e "$l" ] || echo "left=$l"; done
unsure() { [ "$DO" = which ] || fail "$1. No copy was made"; echo "unsure $1"; exit 0; }
[ ! -e /run/xogta/key-custody-keyring ] ||
	unsure "its keys are being changed by a key-custody command, or one was cut short: estate.sh key-custody keyring clear"
[ ! -e /etc/xogta/restoring-keyring ] || unsure "its keys are being restored, or that was cut short: finish it first (estate.sh restore keyring)"
[ ! -e /etc/xogta/restoring-keys ] || unsure "backup-keys --restore was cut short on that host: run it again there"
[ ! -e "$K/kms/forgetting" ] || unsure "forget is destroying the files of its keys, or was cut short: run it again (estate.sh key-custody keyring forget)"
if [ -e /etc/xogta/keyring-kms.env ]; then
	if [ -s "$K/kms/active/current/set.json" ] && has operational && has restricted; then echo kms; exit 0; fi
	unsure "/etc/xogta/keyring-kms.env says that its keys are in a KMS, and there is no whole key set in $K/kms/active/current"
fi
[ ! -e "$K/kms/active" ] ||
	unsure "there is a key set in $K/kms, and nothing that says whether the vault uses it (/etc/xogta/keyring-kms.env is not there): a move that was cut short, or a file that was lost"
marks() { # marks <directory>
	for f in kek kek-restricted kek-prior kek-restricted-prior; do
		[ -e "$1/$f" ] || continue
		m=$(sha256sum "$1/$f") || return 1
		echo "$f=$(printf %s "${m%% *}" | sha256sum | cut -c1-16)"
	done
}
[ -s "$K/kek" ] && [ -s "$K/kek-restricted" ] || unsure "$K does not have both KEKs"
if [ "$DO" = which ]; then marks "$K"; exit 0; fi

version=$(sed -n "s/.*-kek-version \([0-9][0-9]*\).*/\1/p" /etc/systemd/system/xogta-artio-keyringd.service | tail -n 1)
[ -n "$version" ] || fail "the unit of the keyring does not say which version its KEK is (-kek-version); no copy was made"
# What is looked at from here on is the copy.
in_memory; mkdir "$d/c"
for f in $FILES; do [ ! -f "/$f" ] || { mkdir -p "$d/c/$(dirname "$f")"; cp "/$f" "$d/c/$f"; }; done
C=$d/c$K
rows=checked rc=0; opens_rows "$version" "$C" || rc=$?
case $rc in 0 ) ;; 2 ) rows="not checked: this release of the keyring cannot" ;; * ) fail "the keys in $K do not open this vault (above). No copy was made" ;; esac
id=$(vault_of "$C/dsn") && [ -n "$id" ] || fail "the database did not say which vault this is; no copy was made"

for f in "$K"/*; do case " $(echo $FILES) " in *" ${f#/} "* ) ;; * ) echo "note: $f is not in the copy, which has the files that the keyring reads" >&2 ;; esac; done
word=$(openssl rand -hex 16)
(
	cd "$d/c"
	printf "vault %s\nhost %s\nmade %s\nkek-version %s\nrows %s\nword %s\n" "$id" "$HOST_NAME" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$version" "$rows" "$word"
	marks "$C" | sed "s/^/key /"
	find etc -type f | LC_ALL=C sort | xargs sha256sum
) >"$d/LIST" && mv "$d/LIST" "$d/c/LIST"
tar -C "$d/c" -cf "$d/tar" LIST etc
printf "%s\n" "$CERT" >"$d/for.pem"
openssl cms -encrypt -binary -aes-256-gcm -outform DER -in "$d/tar" -out "$d/cms" "$d/for.pem" || fail "it could not be encrypted for that certificate"
{ sed "/^[0-9a-f]\{64\} /d; /^word /d" "$d/c/LIST"; echo "proof $(printf %s "$word" | sha256sum | cut -c1-64)"; echo "file $(sha256sum <"$d/cms" | cut -c1-64)"; } | sed "s/^/copy: /" >&2
openssl base64 -in "$d/cms"
'
# keys_ask <DO>: KEYS_SCRIPT on the keyring's host. Through answer.
keys_ask() {
	[ -n "$RELEASE_LIB" ] || RELEASE_LIB=$(release_lib) || return 1
	printf "set -eu\n%s\nDO=%s HOST_NAME=%s CERT='%s' FILES='%s'\n%s\n%s" "$RELEASE_LIB" "$1" "$A_NAME" "${for_pem:-}" "$KEYS_FILES" "$KEYS_HOST" "$KEYS_SCRIPT" |
		ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_USER@$A_PUB" "sh -s"
}

# keys_backed_up: for verify and status: what the vault has that no opened copy has.
keys_backed_up() {
	k_now=$(answer keys_ask which) && [ -n "$k_now" ] || { echo "  keyring: $A_NAME did not say which keys it has, so whether there is a copy of them is not known"; return 0; }
	k_left=$(printf '%s\n' "$k_now" | sed -n 's/^left=//p' | paste -sd' ' -)
	[ -z "$k_left" ] || echo "  keyring: $A_NAME has keys in the clear in $k_left, of a backup-keys that was killed. When none runs: rm -r $k_left"
	k_now=$(printf '%s\n' "$k_now" | grep -v '^left=') || k_now="unsure $A_NAME did not say"
	k_d="$STATE/$A_NAME" k_all=yes
	case $k_now in
		unsure* ) echo "  keyring: whether there is a copy of its keys cannot be told: ${k_now#unsure }"; return 0 ;;
		kms )
			[ -s "$k_d/keys-keyring.copies" ] || return 0
			echo "  keyring: its keys are in a KMS now, and these copies, made before, open the vault without it: $(cut -d' ' -f2 "$k_d/keys-keyring.copies" | paste -sd' ' -)"
			echo "  ->  Once you have run forget, have whoever keeps them destroy them. Then remove $k_d/keys-keyring.copies and the files it names"
			echo "  ->  The KMS wrapped the KEKs that these copies have, so they open the vault's dumps too, those of today as well. Until every person's key is under a new KEK (estate.sh key-custody keyring add, and then artio-keyring rotate) and 30 dumps have come after that, no dump is safe from them"
			return 0 ;;
	esac
	while read -r _ k_f k_m <&3; do
		[ -z "$k_f" ] || [ "$(in_use "$k_m" "$k_now")" != none ] || echo "  keyring: the copy $k_f has no key that the vault uses now. It would not bring this vault back"
	done 3<<X
$(cat "$k_d/keys-keyring.copies" 2>/dev/null)
X
	for k_m in $k_now; do grep -qs -- " ${k_m#*=}\( \|\$\)" "$k_d/keys-keyring.opened" || k_all=no; done
	[ "$k_all" = no ] || return 0
	if [ -s "$k_d/keys-keyring.copies" ]; then
		echo "  keyring: warning: no copy that has all of its keys has been opened by whoever keeps it. A copy that nobody has opened is no copy to count on"
		echo "  ->  Make one with estate.sh backup-keys keyring --for <certificate>, or have the last one opened: see docs/ESTATE.md, \"A copy of the keyring's keys\""
	else
		echo "  keyring: warning: its two KEKs are on $A_NAME and nowhere else. If they are lost, nothing in this vault can be read again"
		echo "  ->  Run estate.sh backup-keys keyring --for <the certificate of whoever keeps the copy>"
	fi
}

# in_use <marks of a copy> <DO=which's answer>: how many of the vault's keys that copy has:
# all, some or none.
in_use() {
	iu_all=all iu_any=none
	for iu_k in $2; do case " $1 " in *" ${iu_k#*=} "* ) iu_any=some ;; * ) iu_all=some ;; esac; done
	if [ "$iu_any" = none ]; then echo none; else echo "$iu_all"; fi
}

# ----------------------------------------------------------------- keyring-dumps --
#
# Once a day a host of the keyring dumps its database, encrypts that for the holder of a
# certificate, and sends it to one or two targets, which keep the newest 30 (lib.sh, "the
# keyring's day"). Here is what people need for it: the target's program, the logins that may
# run it, a look at what is kept, and for whoever has the private key a way to open one.

# dumps_said: for verify and status.
dumps_said() {
	if [ -z "${KEYRING_DUMPS_TO:-}" ]; then echo "  keyring: nobody takes its daily backup from here. An erased person's key is in your own ones until you delete them: docs/ESTATE.md, \"The keyring's day\""; return 0; fi
	ds_bad=no
	for ds_s in A B; do
		[ "$ds_s" = A ] || [ "$B_PUB" != "$A_PUB" ] || continue
		ds_l=$(ask_side $ds_s ACT=day) || { echo "  keyring: $(of $ds_s NAME) did not say how its day went"; ds_bad=yes; continue; }
		printf '%s\n' "$ds_l" | grep -qx 'on active' || { echo "  keyring: the timer of its day is NOT ON at $(of $ds_s NAME)"; echo "  ->  Run estate.sh push, and then install"; ds_bad=yes; }
		printf '%s\n' "$ds_l" | sed -n 's/^settings //p' | while read -r ds_f; do echo "  keyring: a clean-up that was killed on $(of $ds_s NAME) left its settings, and the database keeps less of its log: $ds_f"; echo "  ->  Run estate.sh keyring-dumps run, or remove that file and reload the database"; done
		! printf '%s\n' "$ds_l" | grep -q '^settings ' || ds_bad=yes
		printf '%s\n' "$ds_l" | tool awk -v h="$(of $ds_s NAME)" '
			$1 == "now" { now = $2 } $1 == "at" { at = $2 }
			$1 == "target" { t[$2] = 1; n[$2] = $3; old[$2] = $4; new[$2] = $5; last[$2] = $6 }
			$2 == "warn" || $2 == "fail" { step = $1; how = $2; sub(/^[a-z]+ [a-z]+ /, ""); says[++m] = step ": " $0; if (how == "fail") bad = 1 }
			$1 == "dump" || $1 == "target" { lead = 1 }
			END {
				if (!at) { print "  keyring: its day has not run yet on " h; exit }
				if (now - at > 93600) { printf "  keyring: its day last ran %d hours ago on %s\n", (now - at) / 3600, h; bad = now - at > 180000 ? 1 : bad }
				for (x in t) {
					printf "  keyring: %s keeps %d dumps, the newest %d hours old, the oldest %d days\n", x, n[x], (now - new[x]) / 3600, (now - old[x]) / 86400
					if (last[x] == "no") { print "  keyring: THE NEWEST DUMP AT " x " IS NOT OURS: whoever sent it has the login, and 30 of them drive out the good ones"; bad = 1 }
					if (now - new[x] > 172800) { print "  keyring: there is no whole dump of the last two days at " x; bad = 1 }
				}
				for (i = 1; i <= m; i++) print "  keyring: " h ": " says[i]
				if (bad) print "=bad"
			}' >"$STATE/.day"
		grep -v '^=bad$' "$STATE/.day" || true
		! grep -qx '=bad' "$STATE/.day" || ds_bad=yes
		rm -f "$STATE/.day"
	done
	ds_w=$(tail -n 1 "$STATE/keyring-dumps.opened" 2>/dev/null | cut -d' ' -f1)
	case $(printf '%s %s\n' "${ds_w:-0}" "$(date -u +%s)" | awk '{ print ($2 - $1 > 7776000) ? "long" : "" }') in
		long ) echo "  keyring: warning: nobody has opened one of its dumps$([ -z "$ds_w" ] || echo " for 90 days"). One that nobody has opened is none to count on"
			echo "  ->  Give one to whoever has the private key: estate.sh keyring-dumps open <directory> --key <private key>" ;;
	esac
	[ "$ds_bad" = no ] || echo keyring >>"$STATE/.verify-failed"
}

DUMPS_USAGE="usage: estate.sh keyring-dumps [target | logins <directory there> | run | check <directory of a dump> | open <directory of a dump> --key <private key> [--to <new directory>] | opened <word> | gone <id> [--by <who>] | restored [--by <who>]]"
# cmd_keyring_dumps: open and target need no inventory: whoever runs them has only this file.
cmd_keyring_dumps() {
	case ${1:-} in
		target ) [ $# = 1 ] || fail "$DUMPS_USAGE"; printf '%s' "$DUMPS_TARGET"; return ;;
		open )
			[ $# = 4 ] || { [ $# = 6 ] && [ "$5" = --to ]; } && [ "$3" = --key ] || fail "$DUMPS_USAGE"
			dump_open "$2" "$4" "${6:-}"; return ;;
	esac
	load_inventory
	case ${1:-} in
		check )
			[ $# = 2 ] || fail "$DUMPS_USAGE"
			[ -s "$2/list" ] && [ -s "$2/sig" ] || fail "$2 has no dump: a list, its signature and the pieces"
			kc_s=$(sed -n 's/^KEYRING_DUMPS_SECRET=//p' "$STATE/secrets.env") && [ -n "$kc_s" ] || fail "$STATE/secrets.env has no KEYRING_DUMPS_SECRET, by which a dump of this estate is known"
			kc_is=$(KD_KEY=$kc_s perl -MDigest::SHA=hmac_sha256_hex -e 'local $/; print hmac_sha256_hex(<STDIN>, $ENV{KD_KEY})' <"$2/list") && [ -n "$kc_is" ] || fail "whether $2 is a dump of this estate could not be checked (above). It needs perl with Digest::SHA: on Debian and Ubuntu, apt-get install perl"
			[ "$kc_is" = "$(head -c 64 "$2/sig")" ] || fail "$2 is NOT a dump of this estate: its list is not signed by a host of the vault, or was changed. Do not restore it"
			dump_whole "$2"
			say "$2 is dump $(sed -n 's/^number //p' "$2/list") of this estate, of $(sed -n 's/^date //p' "$2/list"), and is whole"
			sed -n 's/^count /  /p' "$2/list" | tr '|' ' '; return ;;
		opened )
			[ $# = 2 ] || fail "$DUMPS_USAGE"
			case $2 in *[!0-9a-f]* | "" ) fail "the word has 32 letters and digits, 0 to 9 and a to f" ;; esac
			promote_sides keyring
			ko_p=$(printf '%s' "$2" | openssl dgst -sha256 -r | cut -d' ' -f1) ko_n=""
			ko_no=""; for ko_s in A B; do [ -n "$ko_n" ] || ko_n=$(ask_side $ko_s ACT=dump-of PROOF="$ko_p") || { ko_n=""; ko_no="$ko_no${ko_no:+ and }$(at $ko_s)"; }; done
			[ -n "$ko_n" ] || [ -z "$ko_no" ] || fail "$ko_no did not answer, so it is not known whether that is the word of a dump. Nothing was recorded. Say it again when they do"
			[ -n "$ko_n" ] || fail "that is the word of no dump that a target keeps"
			audit "keyring: dump $ko_n was opened: the word in it was given"
			printf '%s %s\n' "$(date -u +%s)" "$ko_n" >>"$STATE/keyring-dumps.opened"; on_disk "$STATE/keyring-dumps.opened"
			say "recorded: dump $ko_n opens"; return ;;
		restored )
			# A database that went back in place looks to itself as if nothing had been. So whoever brought it back says so.
			[ $# = 1 ] || { [ $# = 3 ] && [ "$2" = --by ] && [ -n "$3" ]; } || fail "$DUMPS_USAGE"
			pair_state keyring; [ -n "${V:-}" ] || fail "keyring: which host has the vault is not known just now: estate.sh verify"
			ko_by=$(printf %s "${3:-${USER:-unknown}}" | tr -cd 'A-Za-z0-9 ._@-' | cut -c1-100); ko_by=${ko_by:-unknown}
			audit "keyring: said by $ko_by: the vault was brought back from an image or a backup"
			side "$V" ACT=day-back ID=- ABOUT=- BY="'$ko_by'" || fail "keyring: that was not recorded (above)"
			say "recorded in the vault. The next run asks whether there are dumps at a target that it does not know, and no date is stated before that is answered"; return ;;
		gone )
			[ $# = 2 ] || { [ $# = 4 ] && [ "$3" = --by ] && [ -n "$4" ]; } || fail "$DUMPS_USAGE"
			case $2 in unknown ) ;; *[!0-9a-f]* ) fail "the id of a target has 32 letters and digits, 0 to 9 and a to f. The run says it" ;; * ) [ "${#2}" = 32 ] || fail "the id of a target has 32 letters and digits" ;; esac
			pair_state keyring; [ -n "${V:-}" ] || fail "keyring: which host has the vault is not known just now: estate.sh verify"
			ko_l=$(ask_side "$V" ACT=day-away) || fail "keyring: $(at "$V") did not say which targets it waits for. Nothing was recorded"
			case $ko_l in
				*no-place* ) fail "this release of the keyring has no place for it. Nothing was recorded" ;;
				*at-work* ) fail "the keyring's day is at work on $(at "$V") just now. Say it again when it has ended. Nothing was recorded" ;;
				*no-run* ) fail "$(at "$V") has not run the keyring's day since it has the vault, or not for a day, or its last run did not come to its end, so it is not known who answers. Run it first: estate.sh keyring-dumps run. Nothing was recorded" ;;
			esac
			ko_by=$(printf %s "${4:-${USER:-unknown}}" | tr -cd 'A-Za-z0-9 ._@-' | cut -c1-100); ko_by=${ko_by:-unknown}
			if [ "$2" = unknown ]; then ko_a="no dumps are at any target that the vault does not know"; printf '%s\n' "$ko_l" | grep -qx asks || fail "the vault does not ask for that: it knows its targets. Nothing was recorded"
			else ko_a=$(printf '%s\n' "$ko_l" | sed -n "s/^away $2 //p"); [ -n "$ko_a" ] || fail "nobody waits for a target with the id $2, by the last run on $(at "$V"): estate.sh keyring-dumps run names the ones that are waited for. Nothing was recorded"; fi
			audit "keyring: said by $ko_by: $([ "$2" = unknown ] && echo "$ko_a" || echo "all dumps at the target with the id $2, $ko_a, are deleted")"
			side "$V" ACT=day-gone ID="$2" ABOUT="'$ko_a'" BY="'$ko_by'" || fail "keyring: that was not recorded (above)"
			say "recorded in the vault. The next run goes on without it"; return ;;
	esac
	[ -n "${KEYRING_DUMPS_TO:-}" ] || fail "the inventory names no KEYRING_DUMPS_TO. See docs/ESTATE.md, \"The keyring's day\""
	promote_sides keyring
	case ${1:-} in
		"" ) dumps_said; rm -f "$STATE/.verify-failed"
			for ko_s in A B; do ask_side $ko_s ACT=dates || true; done ;;
		run )
			for ko_s in B A; do [ "$ko_s" = A ] || [ "$B_PUB" != "$A_PUB" ] || continue; side $ko_s ACT=day-run & done; wait
			dumps_said; rm -f "$STATE/.verify-failed" ;;
		logins )
			[ $# = 2 ] || fail "$DUMPS_USAGE"; case $2 in /*[!A-Za-z0-9._/-]* | [!/]* ) fail "the directory at the target, as a whole path" ;; esac
			for ko_s in A B; do
				[ "$ko_s" = A ] || [ "$B_PUB" != "$A_PUB" ] || continue
				ko_k=$(ask_side $ko_s ACT=day-login) && [ -n "$ko_k" ] || fail "$(of $ko_s NAME) has no login for the dumps yet: run estate.sh push and install"
				echo "restrict,command=\"/bin/sh /usr/local/lib/keyring-dumps.sh $2\" $ko_k"
			done ;;
		* ) fail "$DUMPS_USAGE" ;;
	esac
}
# dump_whole <directory>: the list says what a dump is: a word and its pieces, one after the other, each as it was made. Whatever else
# is in the directory is refused, and what the list names is all that is read of it: $dw_pieces, in that order.
dump_whole() {
	dw_n=0 dw_pieces="" dw_word=no
	while read -r dw_s dw_f <&3; do
		case $dw_s in *[!0-9a-f]* ) continue ;; esac; [ "${#dw_s}" = 64 ] || continue
		case $dw_f in
			word ) [ "$dw_word" = no ] || fail "$1 has a list that names its word twice"; dw_word=yes ;;
			"$(printf 'piece.%04d' "$dw_n")" ) dw_n=$((dw_n + 1)) dw_pieces="$dw_pieces $dw_f" ;;
			* ) fail "$1 has a list that names $(printf '%s' "$dw_f" | tr -cd ' -~' | cut -c1-60) where its $([ "$dw_n" = 0 ] && echo "first piece" || echo "piece $dw_n") would be" ;;
		esac
		[ -f "$1/$dw_f" ] && [ ! -L "$1/$dw_f" ] || fail "$dw_f is not in $1, or is no file. This dump does not count"
		[ "$(openssl dgst -sha256 -r <"$1/$dw_f" | cut -d' ' -f1)" = "$dw_s" ] || fail "$dw_f in $1 is not as it was made. This dump does not count"
	done 3<"$1/list"
	[ "$dw_word" = yes ] && [ "$dw_n" -ge 1 ] || fail "$1 has no list of pieces"
	for dw_f in "$1"/* "$1"/.[!.]* "$1"/..?*; do
		[ -e "$dw_f" ] || [ -L "$dw_f" ] || continue
		case " list sig arrived word$dw_pieces " in *" ${dw_f##*/} "* ) ;; * ) fail "$1 has something in it that its list does not name: $(printf '%s' "${dw_f##*/}" | tr -cd ' -~' | cut -c1-60). This dump does not count. If you know where that is from, remove it" ;; esac
	done
}
# dump_open <directory> <private key> <new directory or "">: for whoever has the key. It writes
# nothing but the dump into the new directory, if one is named.
dump_open() {
	do_o=${OPENSSL:-openssl}
	case $("$do_o" version) in "OpenSSL "[3-9]* ) ;; * ) fail "this needs OpenSSL 3 or later, and $do_o is $("$do_o" version). macOS's own cannot open such a file. Name another: OPENSSL=/opt/homebrew/bin/openssl sh estate.sh keyring-dumps open ..." ;; esac
	dump_whole "$1"
	umask 077; do_to=/dev/null
	[ -z "$3" ] || { mkdir "$3" || fail "$3 is there already"; do_to="$3/keyring.dump"; : >"$do_to"; }
	do_w=$("$do_o" cms -decrypt -binary -inform DER -in "$1/word" -inkey "$2") || fail "it does not open with that key"
	[ "$(printf '%s' "$do_w" | openssl dgst -sha256 -r | cut -d' ' -f1)" = "$(sed -n 's/^proof //p' "$1/list")" ] || fail "the word in it is another than its list says"
	for do_p in $dw_pieces; do
		"$do_o" cms -decrypt -binary -inform DER -in "$1/$do_p" -inkey "$2" >>"$do_to" || fail "$do_p does not open: it was changed, or is of another key"
	done
	# Whoever has the key cannot check who signed the list, so nothing of it but letters, digits and signs goes to their terminal.
	do_l=$(LC_ALL=C tr -cd ' -~\n' <"$1/list")
	do_says() { printf '%s\n' "$do_l" | sed -n "s/^$1 //p"; }
	say "dump $(do_says number), of $(do_says date), vault $(do_says vault)"
	do_says count | sed 's/^/  /' | tr '|' ' '
	[ -z "$3" ] || { sed -n 's/^count //p' "$1/list" >"$3/keyring.counts"; say "  in $3: keyring.dump and keyring.counts, for the restore in docs/ESTATE.md. It has every person's key, wrapped: destroy it when it is loaded"; }
	say "  word $do_w"
	say "It opens. Read that word to whoever runs the estate: estate.sh keyring-dumps opened <word>"
}
# DUMPS_TARGET: the program of a target, which whoever runs that host puts there by hand.
DUMPS_TARGET='#!/bin/sh
# keyring-dumps.sh <directory>: what a target of the keyring'"'"'s dumps does, and all that the login of
# the vault'"'"'s hosts can do there. It takes one dump a day and keeps the newest 30, by the order in
# which they came. It deletes only when a new one is whole, so nobody can ask it to. The day is
# this host'"'"'s own, and so is the order: nothing that is sent can make a dump look older or newer.
#
#   list   what is kept: each dump'"'"'s list and its signature. No dump goes back over this login.
#   take   a dump, on stdin
set -eu; umask 077
KEEP=30
now() { date -u +%s; }
day() { date -u -d "@$1" +%Y-%m-%d; }
no() { echo "refused: $*" >&2; exit 1; }
cd "${1:?usage: keyring-dumps.sh <directory>}"
# The id is on the disk with the dumps, made there once, by "setup". Without it this is an empty
# mount point, or no target at all, and that it keeps nothing must not be an answer. It has the
# number of its own file and when that was made, which no copy of the file has: what was copied
# here is another place, and the dumps in the first one are not gone. A copy of a whole disk has both.
own() { stat -c "%i %W" "$1" | sed "s/ [^0-9].*/ 0/"; }
fits() { read -r id id_n id_w <id && [ "$(printf "%s\n" "$id" | grep -xc "[0-9a-f]\{32\}")" = 1 ] && set -- $(own id) && [ "$id_n" = "$1" ] && { [ "$id_w" = "$2" ] || [ "$id_w" = 0 ] || [ "$2" = 0 ]; }; } 2>/dev/null
if [ "${2:-}" = setup ]; then
	[ -O . ] || no "run this as the user who owns $PWD"
	! fits || no "$PWD has its id already: $id"
	umask 077; : >id.new; echo "$(od -An -N16 -tx1 /dev/urandom | tr -d " \n") $(own id.new)" >id.new; sync id.new; mv id.new id; sync .
	fits || no "the id that was made in $PWD does not fit it"; echo "$PWD is a target now, with the id $id"; exit
fi
[ -e id ] || no "there is no id in $PWD: the disk with the dumps is not mounted, or this target was not set up"
fits || no "the id in $PWD is not of this directory: it came here with a copy, and the dumps in the first place count on. If this is to be the target now, give it an id of its own, here: sh $0 $PWD setup"
exec 9>.lock; flock -w 900 9 || no "another command has been at work here for 15 minutes"
numbers() { ls | grep -x '"'"'[1-9][0-9]*'"'"' | sort -n; }
begun=$(now) last=$(numbers | tail -n 1)
# By the newest alone: one from a day when the clock was ahead does not stand in the way later.
today=no; [ -z "$last" ] || [ "$(day "$begun")" != "$(day "$(cat "$last/arrived")")" ] || today=yes
case ${SSH_ORIGINAL_COMMAND:-} in
list )
	# Each line that somebody sent has a sign in front, so that none looks like one of these.
	echo "now $begun"; echo "today $today"; echo "id $id"
	for n in $(numbers); do echo "== $n"; sed "s/^/|/" "$n/list"; echo "==sig $(head -c 64 "$n/sig" | grep -x "[0-9a-f]\{64\}" || echo none)"; done
	echo end ;;
take )
	[ "$today" = no ] || no "there is a dump of $(day "$begun") already, by this host'"'"'s clock ($(date -u -d "@$begun" +%H:%M) UTC)"
	rm -rf .new; mkdir .new; trap '"'"'rm -rf .new'"'"' EXIT; trap '"'"'exit 1'"'"' HUP INT TERM PIPE
	# Out of it come the files of a dump alone, each by its name, whatever this tar would do with a whole path or "..". None of the names has a
	# "/", and nothing is written over a file or a link that came before.
	tar -C .new --no-same-owner --no-same-permissions --keep-old-files --no-recursion --anchored --no-wildcards-match-slash --wildcards -xf - list sig word "piece.[0-9][0-9][0-9][0-9]" || no "it did not arrive whole, or there is no room for it ($(df -Pk . | awk '"'"'NR == 2 { print int($4 / 1024) }'"'"') MB free). What was kept is still there"
	cd .new
	[ -z "$(find . -mindepth 1 ! -type f)" ] && [ -z "$(ls | grep -vx '"'"'list\|sig\|word\|piece\.[0-9][0-9][0-9][0-9]'"'"')" ] || no "it has other files than a dump has"
	[ "$(wc -c <list)" -le 262144 ] && [ "$(wc -c <sig)" -le 100 ] || no "its list or its signature is too long"
	[ -s list ] && [ -s sig ] && [ -s piece.0000 ] && [ "$(sed -n '"'"'s/^[0-9a-f]\{64\}  //p'"'"' list)" = "$(printf '"'"'%s\n'"'"' word piece.*)" ] &&
		grep '"'"'^[0-9a-f]\{64\}  '"'"' list | sha256sum -c --quiet --strict - >/dev/null 2>&1 || no "it is not whole. What was kept is still there"
	echo "$begun" >arrived; sig=$(head -c 64 sig); sync ./* .; cd ..
	mv .new "$((${last:-0} + 1))"; trap - EXIT; sync .
	# Now there is a new one that is whole.
	for n in $(numbers | head -n "-$KEEP"); do rm -rf "./$n"; done; sync .
	echo "taken $sig" ;;
* ) no "this login can list and take" ;;
esac
'

# key_of <certificate file>: a digest of its public key.
key_of() { ko=$(openssl x509 -noout -pubkey -in "$1") && printf '%s\n' "$ko" | openssl dgst -sha256 -r | cut -d' ' -f1; }
# cert_for <file> <fingerprint>: a certificate that a copy may be encrypted for, as one block,
# or why not. By its fingerprint, as whoever keeps the key reads it out: another file with the
# same name in it would be another's copy.
cert_for() {
	cf=$(openssl x509 -in "$1") || fail "$1 is no certificate (PEM)"
	cf_is=$(printf '%s\n' "$cf" | openssl x509 -noout -fingerprint -sha256 | sed 's/^.*=//; s/://g' | tr A-F a-f)
	cf_said=$(printf '%s' "$2" | tr -d ': ' | tr A-F a-f)
	[ -n "$cf_is" ] && [ "$cf_is" = "$cf_said" ] || fail "$1 does not have the SHA-256 fingerprint that you gave. It may be another's certificate: a copy for it could be opened by them, and not by the holder. Ask the holder again, not over the way the file came"
	printf '%s\n' "$cf" | openssl x509 -noout -checkend 0 >/dev/null || fail "$1 has expired"
	cf_t=$(printf '%s\n' "$cf" | openssl x509 -noout -text)
	cf_use=$(printf '%s\n' "$cf_t" | grep -A1 'X509v3 Key Usage' | tail -n 1)
	case $cf_use in "" | *"Key Encipherment"* | *"Key Agreement"* ) ;; * ) fail "$1 is not for encryption; its use is:$(printf '%s' "$cf_use" | sed 's/  */ /')" ;; esac
	cf_bits=$(printf '%s\n' "$cf_t" | sed -n 's/.*Public[- ]Key: (\([0-9]*\) bit.*/\1/p' | head -n 1)
	case $(printf '%s\n' "$cf_t" | sed -n 's/^ *Public Key Algorithm: //p' | head -n 1)/${cf_bits:-0} in
		rsaEncryption/* ) [ "$cf_bits" -ge 3072 ] || fail "$1 has an RSA key of $cf_bits bits; it takes 3072 at least" ;;
		id-ecPublicKey/* ) [ "$cf_bits" -ge 256 ] || fail "$1 has an elliptic-curve key of $cf_bits bits; it takes 256 at least" ;;
		* ) fail "$1 has a key that is neither RSA nor on an elliptic curve that openssl can encrypt for" ;;
	esac
	# Nor one whose key is on this machine or on a host of the estate, whoever signed it: the
	# copy is for when these are lost, or read by somebody else.
	cf_key=$(key_of "$1") && [ -n "$cf_key" ] || fail "the key of $1 could not be read"
	for cf_o in "$STATE/ca.pem" "$STATE"/*/host.crt; do
		[ "$cf_o" != "$STATE/*/host.crt" ] || continue
		cf_k=$(key_of "$cf_o") && [ -n "$cf_k" ] || fail "$cf_o could not be read, so whether $1 has a key of this estate is not known"
		[ "$cf_k" != "$cf_key" ] || fail "$1 has the key of $cf_o, one of this estate's own. Take one whose key is kept elsewhere"
	done
	! printf '%s\n' "$cf" | openssl verify -CAfile "$STATE/ca.pem" >/dev/null 2>&1 || fail "$1 was signed by this estate. Take a certificate whose key is kept elsewhere"
	printf '%s\n' "$cf"
}

# cmd_backup_keys keyring --for <certificate> --fingerprint <SHA-256>, and keyring --opened
# <word>. On the machine of whoever keeps the copy: --verify <file> --key <private key>. On the
# keyring's host, which lost its keys: --restore <file> --key <private key> --word <word>.
cmd_backup_keys() {
	bk_usage="usage: estate.sh backup-keys keyring --for <certificate> --fingerprint <its SHA-256 fingerprint> | keyring --opened <word> | --verify <file> --key <private key> | --restore <file> --key <private key> --word <word> [--database <host:port>]"
	case ${1:-} in
		--verify )
			[ $# = 4 ] && [ "$3" = --key ] || fail "$bk_usage"
			keys_open "$2" "$4" "" ""; return ;;
		--restore )
			[ $# = 6 ] || [ $# = 8 ] && [ "$3 $5 ${7:---database}" = "--key --word --database" ] || fail "$bk_usage. The word is the one that --verify showed. If it is lost, give the digest of this file in keys-keyring.copies, on the machine that the copy was made from"
			keys_back "$2" "$4" "$6" "${8:-}"; return ;;
	esac
	[ "${1:-}" != custody ] || fail "custody's keys are in its HashiCorp Vault, and this does not copy them yet. See docs/ESTATE.md, \"What each host generates for itself\""
	[ "${1:-}" = keyring ] && [ $# -ge 3 ] || fail "$bk_usage"
	load_inventory
	promote_sides keyring
	bk_d="$STATE/$A_NAME"
	case $2 in
		--opened )
			[ $# = 3 ] || fail "$bk_usage"
			case $3 in *[!0-9a-f]* | "" ) fail "the word that --verify shows has 32 letters and digits, 0 to 9 and a to f" ;; esac
			[ "${#3}" = 32 ] || fail "the word that --verify shows has 32 letters and digits"
			bk_p=$(printf '%s' "$3" | openssl dgst -sha256 -r | cut -d' ' -f1)
			bk_l=$(awk -v p="$bk_p" '$1 == p { l = $0 } END { print l }' "$bk_d/keys-keyring.copies" 2>/dev/null) || bk_l=""
			[ -n "$bk_l" ] || fail "that is the word of no copy that was made from this machine"
			bk_f=$(printf '%s' "$bk_l" | cut -d' ' -f2)
			audit "keyring: the copy $bk_f was opened: the word in it was given"
			printf '%s\n' "$bk_l" >>"$bk_d/keys-keyring.opened"; on_disk "$bk_d/keys-keyring.opened"
			say "recorded: $bk_f opens"
			bk_now=$(answer keys_ask which) && bk_now=$(printf '%s\n' "$bk_now" | grep -v '^left=') || bk_now=""
			case $bk_now in
				kek=* ) case $(in_use "$(printf '%s' "$bk_l" | cut -d' ' -f3-)" "$bk_now") in
					all ) say "it has every key that the vault uses now" ;;
					some ) warn "the vault has a key by now that this copy lacks. Make a new one" ;;
					none ) warn "it has no key that the vault uses now, and would not bring this vault back. Make a new one" ;;
				esac ;;
				kms ) warn "the vault's keys are in a KMS by now, and this copy opens the vault without it, until a KEK is added. Once you have run forget, have it destroyed" ;;
				* ) warn "whether the vault still uses its keys is not known${bk_now:+: ${bk_now#unsure }}" ;;
			esac ;;
		--for )
			[ $# = 5 ] && [ "$4" = --fingerprint ] || fail "say for whom, by the fingerprint that they read to you: estate.sh backup-keys keyring --for $3 --fingerprint <SHA-256>. On their machine: openssl x509 -noout -fingerprint -sha256 -in $(basename "$3")"
			for_pem=$(cert_for "$3" "$5") || exit 1
			same_holder "${KEYRING_DUMPS_FINGERPRINT:-}" "$5"
			mkdir -p "$bk_d"
			bk_f="$bk_d/keys-keyring-$(date -u +%Y%m%dT%H%M%SZ).cms"
			bk_b=$(answer keys_ask pack) || { cat "$STATE/.asked" >&2; fail "keyring: $A_NAME made no copy"; }
			if [ "$bk_b" = kms ]; then
				say "keyring: its keys are in a KMS, so there is nothing to copy here: $A_NAME has them only as that KMS wrapped them, and none opens without it. Whoever runs the KMS backs it up$([ ! -s "$bk_d/keys-keyring.copies" ] || echo ". Copies made before the move open the vault without the KMS: see estate.sh verify")"; return
			fi
			grep '^opened: \|^note: ' "$STATE/.asked" || true
			bk_says() { sed -n "s/^copy: $1 //p" "$STATE/.asked"; }
			(umask 077; printf '%s\n' "$bk_b" | openssl base64 -d >"$bk_f.new") || true
			bk_sum=$(openssl dgst -sha256 -r <"$bk_f.new" | cut -d' ' -f1) bk_p=$(bk_says proof)
			[ -n "$bk_p" ] && [ "$bk_sum" = "$(bk_says file)" ] || { rm -f "$bk_f.new"; fail "keyring: the copy did not arrive whole. Run this again"; }
			mv "$bk_f.new" "$bk_f"; on_disk "$bk_f"
			printf '%s %s %s\n' "$bk_p" "$(basename "$bk_f")" "$(bk_says key | sed 's/.*=//' | paste -sd' ' -)" >>"$bk_d/keys-keyring.copies"; on_disk "$bk_d/keys-keyring.copies"
			audit "keyring: a copy of its keys, $(basename "$bk_f"), for the certificate with the SHA-256 fingerprint $(printf '%s' "$5" | tr -d ': ' | tr A-F a-f)"
			say "keyring: $bk_f"
			say "  vault $(bk_says vault), $(bk_says key | wc -l | tr -d ' ') keys, against the vault's rows: $(bk_says rows)"
			say "Send that file and estate.sh to whoever has the private key. There: sh estate.sh backup-keys --verify $(basename "$bk_f") --key <private key>"
			say "It shows them a word. When they read it to you: estate.sh backup-keys keyring --opened <word>" ;;
		* ) fail "$bk_usage" ;;
	esac
}

# keys_open <file> <private key> <directory or ""> <word or "">: whether a copy opens and is
# whole. Anybody who has the holder's certificate can make a file that does. Only the word, or
# its digest, says that it is the one which this estate made, and it is looked at first. It is
# opened in memory and no key is shown. Nothing is written, but for the files of KEYS_FILES into
# that directory, once all of the copy was found right.
keys_open() {
	bk_o=${OPENSSL:-openssl}
	case $("$bk_o" version) in "OpenSSL "[3-9]* ) ;; * ) fail "this needs OpenSSL 3 or later, and $bk_o is $("$bk_o" version). macOS's own cannot open such a file. Name another: OPENSSL=/opt/homebrew/bin/openssl sh estate.sh backup-keys --verify ..." ;; esac
	command -v python3 >/dev/null 2>&1 || fail "this needs python3"
	python3 -I -c '
import hashlib, io, os, re, subprocess, sys, tarfile
tool, file, key, known, into, word = sys.argv[1:]
def no(why): sys.exit("error: " + why + ". This copy does not count")
run = subprocess.run([tool, "cms", "-decrypt", "-binary", "-inform", "DER", "-in", file, "-inkey", key], stdout=subprocess.PIPE)
if run.returncode: no("it does not open with that key, or was changed or cut short")
held = {}
for m in (tar := tarfile.open(fileobj=io.BytesIO(run.stdout))).getmembers():
    if m.isdir(): continue
    if m.name in held or not m.isfile() or m.name != "LIST" and m.name not in known.split(): no("it has " + repr(m.name) + ", which is not a file of a keyring")
    held[m.name] = tar.extractfile(m).read()
listing = held.pop("LIST", None)
if listing is None: no("it has no list of what is in it")
lines = listing.decode().splitlines()
sums = {l[66:]: l[:64] for l in lines if len(l) > 66 and l[64:66] == "  "}
says = {k: v for k, _, v in (l.partition(" ") for l in lines if l[64:66] != "  ")}
if word and word not in (says.get("word"), hashlib.sha256(says.get("word", "").encode()).hexdigest()):
    no("the word in it is another: it is not the copy that you were given that word for, and may be made by somebody else")
if set(sums) != set(held): no("it does not have the files that its list names")
for name, data in held.items():
    if hashlib.sha256(data).hexdigest() != sums[name]: no(name + " is not what the list says")
for name in ("kek", "kek-restricted"):
    try: whole = len(bytes.fromhex(held["etc/xogta/keyring/" + name].decode().strip())) == 32
    except (KeyError, ValueError): whole = False
    if not whole: no(name + " is no key")
if not all(says.get(k) for k in ("vault", "word", "rows", "kek-version")): no("its list does not say which vault it is of")
plain = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=(\x27([^\x27\n]|\x27\\\x27\x27)*\x27|[A-Za-z0-9_./:@%+,=-]*)")
for name, data in held.items():
    if name.endswith(".env") and not all(plain.fullmatch(l) for l in data.decode("utf-8", "replace").splitlines() if l and not l.startswith("#")):
        no(name + " has a line that is not NAME and a value, and a shell reads it")
if into:
    for name, data in held.items():
        with open(os.path.join(into, name.replace("/", "%")), "xb") as f: f.write(data)
    with open(os.path.join(into, "LIST"), "xb") as f: f.write(listing)
    sys.exit()
for k in ("vault", "host", "made", "kek-version"): print("  " + k + " " + says.get(k, "?"))
print("  keys " + ", ".join(sorted(n.rsplit("/", 1)[1] for n in held if "/kek" in n)))
print("  word " + says["word"])
print("It opens, and is whole. Read that word to whoever made the copy: they do not have it, and whether the vault still uses these keys is known there."
    + ("" if says["rows"] == "checked" else " THESE KEYS WERE NOT CHECKED AGAINST THE ROWS OF THE VAULT: the release there could not."))
' "$bk_o" "$1" "$2" "$(echo $KEYS_FILES)" "$3" "$4"
}

# KEYS_BACK, on the keyring's host: the files of a copy that keys_open found right, from $d to
# their places. Only where there is no KEK and no key set, only for this vault, and only keys
# that open its rows. What else is there already stays.
KEYS_BACK='
part() { printf "%s/%s" "$d" "$(printf %s "$1" | tr / %)"; }
# Made before the first file and removed after the last. While it is there an earlier run was
# cut short: a KEK that is the one of the copy is from that run, and no obstacle.
mark=/etc/xogta/restoring-keys
for f in kek kek-restricted kek-prior kek-restricted-prior kms; do
	[ -e "$K/$f" ] || continue
	[ ! -e "$mark" ] || ! cmp -s "$K/$f" "$(part "etc/xogta/keyring/$f")" || continue
	fail "$K/$f is there. A copy is put back only where every key is lost: it could take the place of one that nothing else has. Nothing was changed"
done
[ ! -e /etc/xogta/keyring-kms.env ] || fail "/etc/xogta/keyring-kms.env is there: the keys of this vault are in a KMS. Nothing was changed"
says() { sed -n "s/^$1 //p" "$d/LIST"; }
# The database, by the settings there are. By those of the copy only at the address that the
# operator says: it is what confirms that these are the keys of this vault.
dsn_at=$K/dsn
if [ ! -s "$dsn_at" ]; then
	dsn_at=$(part etc/xogta/keyring/dsn); at=$(dsn_clean "$dsn_at") || at=""
	at=${at#*@}; at=${at%%/*}
	[ -n "$at" ] || fail "neither this host nor the copy says where the database of the vault is. Nothing was changed"
	[ "$DATABASE" = "$at" ] || fail "this host has no settings of the database, and those in the copy name $at. If that is where the database of this vault is, run this again with --database $at. Nothing was changed"
fi
mkdir "$d/k"; cp "$dsn_at" "$d/k/dsn" # which the vault is asked by from here on
id=$(vault_of "$d/k/dsn") && [ -n "$id" ] || fail "the database did not say which vault it is of, so whether these are its keys is not known. Bring it up first. Nothing was changed"
[ "$id" = "$(says vault)" ] || fail "this database is of the vault $id, and the copy of $(says vault). Nothing was changed"
for f in kek kek-restricted kek-prior kek-restricted-prior; do [ ! -e "$(part "etc/xogta/keyring/$f")" ] || cp "$(part "etc/xogta/keyring/$f")" "$d/k/$f"; done
rc=0; opens_rows "$(says kek-version)" "$d/k" || rc=$?
case $rc in 0 ) say "these keys open the rows of the vault" ;; 2 ) warn "this release of the keyring cannot check whether these keys open the rows of the vault" ;; * ) fail "these keys do not open the rows of this vault (above): it had others since the copy was made. Nothing was changed" ;; esac
put_file "$mark" 0600 root:root </dev/null
roots_own "$K" keyvault
for f in $FILES; do
	p=$(part "$f"); [ -e "$p" ] || continue
	if [ -e "/$f" ]; then say "/$f is there, and stays"; continue; fi
	case $f in etc/xogta/keyring/* ) put_file "/$f" 0400 keyvault:keyvault <"$p" ;; * ) put_file "/$f" 0600 root:root <"$p" ;; esac
	say "put back: /$f"
done
sync
rm -f "$mark"; sync /etc/xogta
say "Its KEK was version $(says kek-version), which the unit has to name: -kek-version $(says kek-version). Now, on the machine you run the estate from: put KEK_VERSION=$(says kek-version) on the line of this host in the inventory if its unit is lost, and run ONLY=<this host> estate.sh install. Then remove the private key and the copy from this host, and the word from the history of this shell"
'
keys_back() {
	[ "$(id -u)" = 0 ] && [ -d /etc/xogta ] || fail "--restore is for the keyring's host, as root"
	case $3 in *[!0-9a-f]* | "" ) fail "the word has letters and digits, 0 to 9 and a to f" ;; esac
	[ "${#3}" = 32 ] || [ "${#3}" = 64 ] || fail "the word has 32 letters and digits, and its digest 64"
	kb_lib=$(release_lib_here) || exit 1
	(
		eval "$kb_lib"; eval "$KEYS_HOST"
		in_memory
		keys_open "$1" "$2" "$d" "$3" || exit 1
		# shellcheck disable=SC2034 # read in KEYS_BACK
		DATABASE=$4 FILES=$KEYS_FILES; eval "$KEYS_BACK"
	)
}
# release_lib_here: lib.sh on a host: beside this script, or of the release installed there.
release_lib_here() {
	for r in "$(dirname "$0")/lib.sh" /opt/xogta/keyring/current/role/lib.sh; do if [ -r "$r" ]; then cat "$r"; return; fi; done
	fail "no lib.sh beside $0, nor in /opt/xogta/keyring/current/role"
}

# --------------------------------------------------------------- key custody
#
# An estate is installed with the vaults' keys in files: the keyring's KEKs in hex, custody's
# in its Vault's KV. Each vault can then be moved into a KMS, and later from one KMS to
# another. KMS_DIR has a directory for each KMS, by the name you give it:
#
#   KMS_DIR/<name>/kms.conf        KMS=, one of vault-transit, ranger-kms, aws-kms, gcp-kms, azure-keyvault,
#                                  and the four keys there: KEY_OPERATIONAL=, KEY_RESTRICTED=,
#                                  KEY_K_INDEX=, KEY_DEK=
#                 approver.pub     what "approver-new" printed for the one who decides over it
#                 keyring/, custody-hmac/, custody-vault/   the services' logins: kms.env, and
#                                  the files it names
#                 custodian/       the login that may wrap. It stays here, and is lent to the
#                                  vault host's memory for one command
#
# KMS=<name> in the inventory says where the vaults are meant to be. Where they are is what
# the vault hosts say; no push and no install moves one.

kms_dir() { # kms_dir <name>: its directory, or why not
	case $1 in "" | *[!A-Za-z0-9._-]* | .* ) fail "which KMS: the name of a directory in $KMS_DIR" ;; esac
	[ -s "$KMS_DIR/$1/kms.conf" ] || fail "no $KMS_DIR/$1/kms.conf: which KMS that is, and its keys"
	[ -s "$KMS_DIR/$1/approver.pub" ] || fail "no $KMS_DIR/$1/approver.pub: what approver-new printed for this KMS"
	for kd_l in $(kms_logins) ; do
		[ -s "$KMS_DIR/$1/${kd_l%%:*}/kms.env" ] || fail "no $KMS_DIR/$1/${kd_l%%:*}/kms.env: a login of $vault to that KMS"
	done
	echo "$KMS_DIR/$1"
}
# kms_logins: this vault's, and where in a key set each goes.
kms_logins() { case $vault in keyring ) echo keyring:. ;; * ) echo custody-hmac:k_index custody-vault:dek ;; esac; }
approver_of() { cut -d. -f2 "$KMS_DIR/$1/approver.pub" 2>/dev/null | sed 's/^\(....\)\(....\)\(....\)\(....\).*/\1-\2-\3-\4/'; }

# lent: the directory for this vault's command on its host, in memory. It is also what keeps a
# second one away, by this vault's name, whoever starts it.
lent() { echo "/run/xogta/key-custody-$vault"; }
# lend <name> <what>...: into the vault host's memory, for one command: target (the KMS, its
# approver and the vault's logins), custodian, previous-custodian.
lend() {
	l_name=$1; shift
	SEND_ONLY_IF=$(mine) # send_dir
	l_dir=$(kms_dir "$l_name") || exit 1
	for l_what in "$@"; do
		case $l_what in
			target )
				{ grep -v '^NAME=' "$l_dir/kms.conf"; printf 'NAME=%s\n' "$l_name"; } | give to/kms.conf
				give to/approver.pub <"$l_dir/approver.pub"
				for l_l in $(kms_logins); do send_dir "$l_dir/${l_l%%:*}" "$A_PUB" "$(lent)/to/identity/${l_l#*:}"; done ;;
			custodian | previous-custodian )
				[ -s "$l_dir/custodian/kms.env" ] || fail "no $l_dir/custodian/kms.env: the login that may wrap"
				case $l_what in custodian ) l_to=to ;; * ) l_to=previous ;; esac
				send_dir "$l_dir/custodian" "$A_PUB" "$(lent)/$l_to/custodian" ;;
		esac
	done
}
give() { # give <path>: stdin, as a file of what is lent
	ssh "$SSH_USER@$A_PUB" "$(mine) && umask 077 && mkdir -p '$(lent)/$(dirname "$1")' && cat >'$(lent)/$1'" || fail "could not send $1 to $A_NAME"
}
# lending: before anything is lent or changed. mkdir makes it or fails, so of two commands one
# goes on. It says whose it is, by a word that every step after it has to have, and who has it
# since when.
lending() {
	lock_word=$(openssl rand -hex 8)
	ln_who=$(printf '%s %s@%s %s' "$lock_word" "${USER:-unknown}" "$(uname -n)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" | tr -cd 'A-Za-z0-9@._: -')
	ln_rc=0; ln_said=$(ssh -o ConnectTimeout=10 "$SSH_USER@$A_PUB" "mkdir -p /run/xogta && if mkdir -m 0700 $(lent) 2>/dev/null; then if pgrep -f '/xogta/release/install[.]sh --role' >/dev/null; then rm -rf $(lent); echo xogta-installing; elif echo '$ln_who' >$(lent)/owner && $(mine); then echo xogta-ours; else rm -rf $(lent); echo xogta-unwritten; fi; elif test -d $(lent); then echo xogta-taken; cut -d' ' -f2- $(lent)/owner 2>/dev/null; fi" </dev/null) || ln_rc=$?
	case "
$ln_said
" in
		*"
xogta-ours
"* ) ;;
		*"
xogta-taken
"* ) fail "$vault: another key-custody command is at work on $A_NAME, or one was cut short: $(whose "$(printf '%s\n' "$ln_said" | awk '$0 == "xogta-taken" { seen = 1 } seen')"). Nothing has been changed. When it has ended: estate.sh key-custody $vault clear" ;;
		*"
xogta-installing
"* ) fail "$vault: an install is at work on $A_NAME. Nothing has been changed" ;;
		*"
xogta-unwritten
"* ) fail "$vault: $A_NAME could not write in /run/xogta: is /run full? Nothing has been changed" ;;
		* ) fail "$vault: $A_NAME did not answer ($ln_rc). Nothing has been changed" ;;
	esac
	trap take_back EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM HUP
}
# whose <answer>: who has the lock, of an answer whose first line says that it is there.
whose() { printf '%s\n' "$1" | sed 1d | grep . || echo "it does not say whose"; }
# mine: what each step on the host begins with: that the lock is still this command's.
mine() { echo "grep -q '^$lock_word ' $(lent)/owner"; }
# at_work: the commands of this vault that change something and run on the host now, as a
# pattern for pgrep. It does not find the shell that asks.
at_work() { echo "/$vault/current/role/key-custody[.]sh (move|request|switch|retire|add|use|rewrap|remove|rotate|reseal|back|forget|identity)"; }
# take_back [<test>]: what was lent, and the lock, while the test for whose it is holds there:
# this command's, if none is given.
# Not while the command still runs there, or something it started, which a connection that
# broke does not end, and not when the host does not say: a second command would begin beside
# it. Ends with 1 then, and the lock stays. 2 is that it is another one's.
take_back() {
	trap - EXIT INT TERM HUP
	tb=$(ssh -o ConnectTimeout=10 "$SSH_USER@$A_PUB" "if ! { ${1:-$(mine)}; } 2>/dev/null; then echo xogta-not-ours; elif p=\$(pgrep -f '$(at_work)'); then echo xogta-running; echo \$p; elif test \$? != 1; then :; elif p=\$(grep -lsa 'KEY_CUSTODY_LOCK=$lock_word' /proc/[0-9]*/environ | sed 's#.*/\([0-9]*\)/environ#\1#'); test -n \"\$p\"; then echo xogta-running; echo \$p; elif rm -rf $(lent) && ! test -e $(lent); then echo xogta-gone; fi" </dev/null) || tb=""
	case "
$tb
" in
		*"
xogta-gone
"* ) return 0 ;;
		*"
xogta-not-ours
"* ) warn "$vault: the lock on $A_NAME was cleared, or taken by another command, in the meantime"; return 2 ;;
		*"
xogta-running
"* ) warn "$vault: the command, or something it started, is STILL RUNNING on $A_NAME (process $(printf '%s\n' "$tb" | awk 'seen { print } $0 == "xogta-running" { seen = 1 }')), and no other one begins until it has ended. Then: estate.sh key-custody $vault clear, and estate.sh status" ;;
		* ) warn "$vault: $A_NAME does not answer, or could not remove $(lent), and the command may still be running there. No other one begins before: estate.sh key-custody $vault clear, and then estate.sh status" ;;
	esac
	return 1
}

# is_now <A|B>: primary or standby when it is up, or why it is neither.
is_now() { if [ "$(of "$1" up)" = yes ]; then of "$1" kind; else echo "$(of "$1" kind), not up"; fi; }

# standby_has_the_rows: both sides give the same fingerprint, one of them a
# standby. A write between the two questions changes one answer, so it asks again.
standby_has_the_rows() {
	pside=$(is_now A) sside=$(is_now B)
	case $pside/$sside in
		primary/standby | standby/primary ) ;;
		* ) warn "$vault: $A_NAME/$A_CL is $pside and $B_NAME/$B_CL is $sside: there is no standby to check"; return 1 ;;
	esac
	for _ in 1 2 3 4 5; do
		if one=$(ask_side A ACT=fingerprint DB="$DB") && two=$(ask_side B ACT=fingerprint DB="$DB") && is_hex 32 "$one" && [ "$one" = "$two" ]; then
			say "  standby: the same vault id and the same wrapped rows as the primary"
			return 0
		fi
		sleep 2
	done
	warn "$vault: the standby does not hold what the primary's keys were checked by"
	return 1
}

# is_hex <digits> <text>: whether that is what it is. Two texts that are the same show
# something only when they are what was asked for: two errors, and nothing twice, are alike.
is_hex() { case $2 in *[!0-9a-f]* | "" ) return 1 ;; esac; [ "${#2}" = "$1" ]; }

# in_order: a restart of the services is safe to ask for: the pair is as pair_state wants it.
in_order() {
	case $CAN in ok* ) ;; * ) fail "$vault: $SAY. Nothing has been changed: this restarts the vault, and its pair is to be in order first. $WAY" ;; esac
}
# will_wait: said before anything restarts.
will_wait() {
	ww=$(vault_says took 2>/dev/null) || ww=""
	if [ -n "$ww" ]; then ww="It took $ww s the last time"; else ww="How long that takes was not measured on $A_NAME yet"; fi
	say "$vault: it restarts, and new $TAKES wait until it is up. $ww. If it does not come up it goes back by itself, and that takes some minutes more"
}

on_vault() { # on_vault <command>: the vault host's key-custody.sh
	ssh "$SSH_USER@$A_PUB" "sh /opt/xogta/$vault/current/role/key-custody.sh $1"
}

# vault_says <command>: what it answers there, from our own line on: a login can print something
# before it. Without that line it is no answer.
vault_says() { said "echo xogta-answer; sh /opt/xogta/$vault/current/role/key-custody.sh $1"; }
said() { # said <remote command, that begins with our line>
	vs_rc=0; vs_out=$(ssh "$SSH_USER@$A_PUB" "$1" </dev/null) || vs_rc=$?
	case "
$vs_out
" in *"
xogta-answer
"* ) ;; * ) return 1 ;; esac
	printf '%s\n' "$vs_out" | awk 'seen { print } $0 == "xogta-answer" { seen = 1 }' || return 1
	return "$vs_rc"
}
# vault_copy <file>: what key-custody.sh copies, a tar, which is sent as text for the same reason.
vault_copy() {
	said "t=/run/xogta/copy-$vault; umask 077; mkdir -p /run/xogta && sh /opt/xogta/$vault/current/role/key-custody.sh copy >\$t && echo xogta-answer && base64 <\$t; rc=\$?; rm -f \$t; exit \$rc" >"$1.text" &&
		openssl base64 -d <"$1.text" >"$1" && [ -s "$1" ] && rm "$1.text"
}

# locked <command>: on_vault, for one that changes something. The host refuses it without the lock.
locked() { ssh "$SSH_USER@$A_PUB" "KEY_CUSTODY_LOCK=$lock_word sh /opt/xogta/$vault/current/role/key-custody.sh $1"; }
# work <what> <command>: with a line in the operator's log before it, and one of how it ended.
# $ids goes to its stdin. A connection that broke is no end of it: then nothing is known, and
# the lock stays.
work() {
	wk_what=${1%%:*}
	audit "key-custody $vault $1"
	if printf '%s\n' "$ids" | locked "$2"; then audit "key-custody $vault $wk_what: done"; return 0; fi
	wk_rc=0; take_back || wk_rc=$?
	if [ "$wk_rc" = 1 ]; then
		audit "key-custody $vault $wk_what: NOT KNOWN how it ended; it may still be running on $A_NAME"
		fail "$vault: it is not known how that ended (above)"
	fi
	return 1
}
# where_it_is: the KMS in use, the previous one and the digest of the key sets, as
# "one/two/digest"; "//" for a vault on files.
where_it_is() {
	wi_1=$(vault_says "kms current") && wi_2=$(vault_says "kms previous") || return 1
	wi_3=""; [ -z "$wi_1" ] || { wi_3=$(vault_says digest) && is_hex 64 "$wi_3" || return 1; }
	printf '%s/%s/%s\n' "$wi_1" "$wi_2" "$wi_3"
}
# changes <what> <command>: work that changes where the keys are, or which there are. When it
# fails the host is asked, as its last step can be a restart or a check after what it has done.
# Whatever has changed is copied. Then the lock is given back.
changes() {
	ch_was=$(where_it_is) || fail "$A_NAME does not say which KMS $vault is on. Nothing has been changed"
	if work "$1" "$2"; then take_back || true; keep_copy; return 0; fi
	if ! ch_is=$(where_it_is); then
		audit "key-custody $vault $wk_what: failed, and $A_NAME does not say which KMS the vault is on"
		warn "$vault: $A_NAME does not say which KMS it is on now. When it answers: estate.sh status, and then estate.sh key-custody $vault check, which takes a copy"
	elif [ "$ch_is" != "$ch_was" ]; then
		audit "key-custody $vault $wk_what: failed after its key sets had changed; the vault is on ${ch_is%%/*}"
		warn "$vault: the key sets HAVE changed, and the vault is on ${ch_is%%/*} now. What failed came after that (above). A copy is taken"
		keep_copy
	else audit "key-custody $vault $wk_what: did not go through"; fi
	return 1
}
as_installer() { # the installer's AppRole of custody's Vault, as key-custody.sh reads it
	[ "$vault" = custody ] || return 0
	op="$STATE/$A_NAME/vault-operator.env"
	ai=$(for k in VAULT_INSTALLER_ROLE_ID VAULT_INSTALLER_SECRET_ID; do
		sed -n "s/^$k='\{0,1\}\([^']*\)'\{0,1\}\$/\1/p" "$op" 2>/dev/null
	done)
	[ "$(printf '%s\n' "$ai" | grep -c .)" = 2 ] || fail "$op does not hold the installer's AppRole, which this needs to read the keys in custody's Vault (restore it from your secure store)"
	printf '%s\n' "$ai"
}

# keep_copy: what $A_NAME needs if it is lost, into $STATE: the key sets, and how it reaches
# its database. Never a key in the clear, nor what logs in to a KMS: that is in KMS_DIR, and
# whoever had both could open the keys.
# A copy may be the only one there is, so it is never replaced by one of another
# vault, and one that differs is kept beside the new one, by the time it was put aside.
keep_copy() {
	copy="$STATE/$A_NAME/copy-$vault"
	id=$(vault_says id) && is_hex 32 "$(printf '%s' "$id" | tr -d '-')" || fail "$vault: $A_NAME does not say which vault it is; no copy was made, and the one in $copy stays"
	if [ -d "$copy" ] && [ "$(cat "$copy/vault-id" 2>/dev/null)" != "$id" ]; then
		fail "$vault: $copy is of vault $(cat "$copy/vault-id" 2>/dev/null || echo "(it does not say)"), and $A_NAME holds vault $id. Nothing was replaced: it may be the only copy of that vault's keys. If you no longer need them, move the directory away"
	fi
	rm -rf "${copy:?}.new"
	(umask 077; mkdir -p "$copy.new" && vault_copy "$copy.new/tar" && copy_fits "$copy.new/tar" && tar -C "$copy.new" --no-same-owner -xf "$copy.new/tar" && rm "$copy.new/tar" && copy_links "$copy.new" && printf '%s\n' "$id" >"$copy.new/vault-id") || { rm -rf "${copy:?}.new"
		fail "$vault: could not copy what a lost $A_NAME would need; the copy in $copy stays"; }
	sync # it may be the only one, once the host is lost
	if [ -d "$copy" ]; then
		# A Mac's says "Directory loop detected" of the link to the key set in use, and compares all the same. When it
		# cannot compare, both are kept.
		if diff -r "$copy" "$copy.new" >/dev/null 2>&1; then rm -rf "${copy:?}.new"; return 0; fi
		mv "$copy" "$copy.$(date -u +%Y%m%dT%H%M%SZ)"
	fi
	mv "$copy.new" "$copy"
	sync "$STATE/$A_NAME"
}

# copy_fits <tar>: what a vault's host sent has files below etc/xogta, by plain names, and the one link there is, to its key set in use.
copy_fits() {
	cf_n=$(tar -tf "$1") && cf_l=$(tar -tvf "$1") && [ -n "$cf_n" ] || return 1
	! printf '%s\n' "$cf_n" | grep -qvE '^etc(/xogta(/[A-Za-z0-9._-]+)*)?/?$' && ! printf '%s\n' "$cf_n" | grep -qE '(^|/)[.][.]?(/|$)' &&
		! printf '%s\n' "$cf_l" | grep '^[^-d]' | grep -qvE "^l.* etc/xogta/$vault/kms/active -> set-[A-Za-z0-9]+\$" && return 0
	warn "$A_NAME sent a copy with something in it that no vault has. Look at that host: it was changed, or somebody works there"; return 1
}

# copy_links <directory>: the same of what was unpacked, as a line about an archive can be made to look like another.
copy_links() {
	cl_l=$(find "$1" ! -type f ! -type d) && [ "$(find "$1" -type f -links +1 | wc -l)" -eq 0 ] || return 1
	[ -z "$cl_l" ] || { [ "$cl_l" = "$1/etc/xogta/$vault/kms/active" ] && readlink "$cl_l" | grep -qxE 'set-[A-Za-z0-9]+'; } || { warn "$A_NAME sent a copy with something in it that no vault has: a link"; return 1; }
}

# copy_digest: the digest of the key sets in the copy, as files_digest in lib.sh makes it of
# the vault host's own.
copy_digest() {
	(
		cd "$STATE/$A_NAME/copy-$vault" || exit 1
		find "etc/xogta/$vault-kms.env" "etc/xogta/$vault/kms" \( -type f -o -type l \) 2>/dev/null | LC_ALL=C sort | while read -r f; do
			if [ -L "$f" ]; then printf '%s -> %s\n' "$f" "$(readlink "$f")"
			else printf '%s %s\n' "$f" "$(openssl dgst -sha256 -r <"$f" | cut -d' ' -f1)"; fi
		done
	) | openssl dgst -sha256 -r | cut -d' ' -f1
}

# RESTORE_CHECK: on the new host, whether the key set in $d opens with the logins beside it,
# by the program of the release that push brought. With THROUGH=previous it first goes back to
# the previous KMS, which needs that one alone. All of it in $d, which nothing uses yet.
RESTORE_CHECK='
base=$d/etc/xogta/$VAULT/kms
t=$(mktemp -d /opt/xogta/release/.check.XXXXXX); trap "rm -rf $t" EXIT
(cd /opt/xogta/release && grep -F " $(basename "$ARCHIVE")" SHA256SUMS | sha256sum -c --quiet -) >&2
case $VAULT in keyring ) tool=artio-keyringd as=key-set ;; * ) tool=tok-keys as=set ;; esac
tar -C "$t" --strip-components=2 --wildcards -xzf "/opt/xogta/release/$ARCHIVE" "*/bin/$tool"
ks() {
	c=$1; shift
	"$t/$tool" "$as" "$c" -base "$base" "$@" 2>"$t/log" || {
		sed -n "s/.*\"level\":\"ERROR\",\"msg\":\"[^\"]*\",\"error\":\"\(.*\)\"}\$/  \1/p" "$t/log" >&2
		grep -v "^{" "$t/log" | sed "s/^/  /" >&2
		return 1
	}
}
if [ "$THROUGH" = previous ]; then
	[ -d "$base/active/previous" ] || { echo "the copy has no previous KMS" >&2; exit 1; }
	next=$(ks back) && ks activate -prepared "$next" && ks tidy || exit 1
fi
if [ $VAULT = keyring ]; then ks check; else for k in k_index dek; do ks check -kind $k; done; fi
'

# cmd_restore <vault> [--through=previous]: a vault host that was lost and replaced. Its
# database went on at the standby, promoted; what the host itself had is in the copy.
cmd_restore() {
	load_inventory
	through=current
	case ${2:-} in "" ) ;; --through=previous ) through=previous ;; * ) fail "usage: estate.sh restore custody|keyring [--through=previous]" ;; esac
	promote_sides "${1:-}"
	copy="$STATE/$A_NAME/copy-$vault"
	kept=$(find "$STATE/$A_NAME" -maxdepth 1 -name "copy-$vault.*" 2>/dev/null | sort | tail -n 1)
	[ -n "$(ls "$copy" 2>/dev/null)" ] || [ -z "$kept" ] || fail "$vault: there is no copy in $copy, and an older one in $kept. If that is the one to restore, rename it to $copy"
	[ -n "$(ls "$copy" 2>/dev/null)" ] || fail "$vault: there is no copy in $copy. Restore the files docs/ESTATE.md names from your own backup"
	first=${DSN_FILES%% *}
	ssh "$SSH_USER@$A_PUB" "test -d /etc/xogta/tls" </dev/null || fail "$A_NAME has nothing of the estate yet: run ONLY=$A_NAME sh estate.sh push first"
	has=$(said "echo xogta-answer; if ! test -e /etc/xogta/restoring-$vault && { test -s $first || ls -d /etc/postgresql/*/$A_CL >/dev/null 2>&1; }; then echo yes; else echo no; fi") || has=""
	case $has in
		no ) ;;
		yes ) fail "$A_NAME has a $vault already ($first or its cluster). Nothing has been changed; restore is for a host that has none" ;;
		* ) fail "$A_NAME does not say whether it has a $vault. Nothing has been changed" ;;
	esac
	pair_state "$vault"
	[ "$(is_now B)" = primary ] || fail "$vault: $B_NAME/$B_CL is $(is_now B), and restore needs it as the primary. $WAY"
	set="$copy/etc/xogta/$vault/kms/active" in_kms=no
	if [ -e "$copy/etc/xogta/$vault-kms.env" ]; then
		in_kms=yes
		for side_ in current previous; do
			[ -d "$set/$side_" ] || continue
			login=$(cat "$set/$side_/identity/name" 2>/dev/null) || login=""
			case $login in "" | *[!A-Za-z0-9._-]* | .* ) fail "$vault: $copy does not say which KMS its $side_ keys are in" ;; esac
			if [ "$side_" = "$through" ]; then
				(kms_dir "$login" >/dev/null) || fail "$vault: the copy's keys are in the KMS $login, and its logins are needed. Nothing has been changed"
			fi
		done
		[ "$through" = current ] || [ -d "$set/previous" ] || fail "$vault: the copy has no previous KMS to go through"
	elif [ "$through" = previous ]; then fail "$vault: its keys were not in a KMS"; fi
	step "$vault: what $A_NAME had, from $copy"
	# First beside where it goes, in a place that nothing uses: the copy, and the logins.
	new=/etc/xogta/restore-$vault.new
	COPYFILE_DISABLE=1 tar -C "$copy" --exclude='._*' -cf - etc | ssh "$SSH_USER@$A_PUB" "set -eu; umask 077
		rm -rf $new; mkdir $new; tar -C $new --no-same-owner -xf -" || fail "$vault: could not send the copy to $A_NAME. Nothing has been changed"
	if [ "$in_kms" = yes ]; then
		for side_ in current previous; do
			[ -d "$set/$side_" ] || continue
			login=$(cat "$set/$side_/identity/name")
			for l_l in $(kms_logins); do
				# The other KMS may be what is lost, its logins too.
				[ -s "$KMS_DIR/$login/${l_l%%:*}/kms.env" ] || { warn "no $KMS_DIR/$login/${l_l%%:*}/kms.env: $A_NAME gets no login to the KMS $login"; continue; }
				send_dir "$KMS_DIR/$login/${l_l%%:*}" "$A_PUB" "$new/etc/xogta/$vault/kms/active/$side_/identity/${l_l#*:}"
			done
		done
		printf 'set -eu; d=%s VAULT=%s THROUGH=%s ARCHIVE=xogta-%s-%s-linux-%s.tar.gz\n%s' "$new" "$vault" "$through" "$vault" "$VERSION" "$ARCH" "$RESTORE_CHECK" |
			ssh "$SSH_USER@$A_PUB" "sh -s" || {
			ssh "$SSH_USER@$A_PUB" "rm -rf $new" </dev/null || true
			other_way=""
			[ "$through" = previous ] || [ ! -d "$set/previous" ] || other_way=". If that KMS is lost, the previous one opens them as well: estate.sh restore $vault --through=previous"
			fail "$vault: the keys do not open on $A_NAME (above). Nothing has been changed$other_way"
		}
	fi
	# Then into place, with the database's new address in it, what names the database last.
	# The mark is there until all of it is: one that was cut short is run again, and no vault
	# starts on half of it.
	# A key set that is there and is not of a restore that was cut short can have a key which the copy lacks. It is set aside.
	ssh "$SSH_USER@$A_PUB" "set -eu; umask 077
		k=/etc/xogta/$vault-kms.set-aside-$(date -u +%Y%m%dT%H%M%SZ)
		[ -e /etc/xogta/restoring-$vault ] || [ ! -e /etc/xogta/$vault/kms ] || { mv /etc/xogta/$vault/kms \"\$k\"; echo \"   warning: there was a key set on this host. It is in \$k. Remove it when the vault is open\" >&2; }
		d=/etc/xogta/restoring-$vault; mkdir -p \"\$d\"; find \"\$d\" -mindepth 1 -delete
		mv $new/etc \"\$d/etc\"; rmdir $new
		for f in $DSN_FILES; do
			sed 's#@[^/@]*/#@$B_IP:$B_PORT/#' \"\$d\$f\" >\"\$d\$f.new\"; grep -q '@$B_IP:$B_PORT/' \"\$d\$f.new\"
			chmod --reference=\"\$d\$f\" \"\$d\$f.new\"; mv \"\$d\$f.new\" \"\$d\$f\"
		done
		sync
		rm -rf /etc/xogta/$vault/kms # of a restore that was cut short
		tar -C \"\$d\" $(for f in $DSN_FILES; do printf " --exclude=%s" "${f#/}"; done) -cf - etc | tar -C / --no-same-owner --no-overwrite-dir -xf -
		sync
		for f in $DSN_FILES; do mkdir -p \"\$(dirname \"\$f\")\"; mv \"\$d\$f\" \"\$f\"; done
		sync; find \"\$d\" -delete; sync /etc/xogta" </dev/null || fail "$vault: could not restore to $A_NAME. Run this again: it begins from the copy"
	audit "restore $vault: $A_NAME from $copy, on the database of $B_NAME/$B_CL$([ "$in_kms" = no ] || echo ", through the $through KMS")"
	say "$vault: restored, on the database at $B_IP:$B_PORT"
	if [ "$in_kms" = yes ]; then
		say "Next: ONLY=$A_NAME sh estate.sh install"
	elif [ "$vault" = keyring ]; then
		say "The KEKs were hex files and are not in the copy: put kek and kek-restricted (and any prior list) from your backup into /etc/xogta/keyring on $A_NAME, and KEK_VERSION=<number> on its line in the inventory, which is 1 if the KEK was never rotated. Next: ONLY=$A_NAME sh estate.sh install"
	else
		say "The keys were in the Vault on $A_NAME and are not in the copy: put /var/lib/vault back from your backup. Next: ONLY=$A_NAME sh estate.sh install"
	fi
}

KEY_CUSTODY_USAGE='usage: estate.sh key-custody custody|keyring <command>
  move <kms>               from files into that KMS. The files stay until forget
  check                    open every key now, on the primary, and compare the standby
  forget                   destroy the files; check first, and that is final
  request <kms>            from here to another KMS: print the request for the approver of the
                           KMS in use, to be signed on their own machine
  switch <kms> <approval>  that move. The KMS in use now stays as the previous one
  back                     to the previous KMS, or before forget to the files; asks nobody
  request-retire           the request to give up the previous KMS, for its approver
  retire <approval>        that
  identity <kms>           take the logins of that KMS in KMS_DIR, once they open the keys
  add <kind>               a new key: operational, restricted; k_index, dek
  rewrap                   every key wrapped again, by the KMS keys as they are now
  remove <kind>.<version>  a key that no row needs any more
  reseal                   custody only: every card sealed again, under the newest DEK
  rotate <phase> ...       custody only: a phase of the rotation of k_index
  tidy [--kms-lost=<set>]  remove the key sets that earlier changes left on the vault host, once the one in use is
                           shown to have the same keys. <set> is one whose KMS is lost for good, by your word
  clear                    what a command that was cut short left on the vault host: until then
                           no other one of this vault begins'

cmd_key_custody() {
	load_inventory
	what=${2:-} arg=${3:-}
	case $what in
		reseal ) [ $# = 2 ] && [ "$1" = custody ] || fail "$KEY_CUSTODY_USAGE" ;;
		check | clear | forget | back | request-retire | rewrap ) [ $# = 2 ] || fail "$KEY_CUSTODY_USAGE" ;;
		tidy ) [ $# = 2 ] || { [ $# = 3 ] && case $arg in --kms-lost=set-*[!0-9a-f]* ) false ;; --kms-lost=set-* ) [ "${#arg}" = 31 ] ;; * ) false ;; esac; } || fail "$KEY_CUSTODY_USAGE" ;;
		move | request | identity | add | remove | retire ) [ $# = 3 ] || fail "$KEY_CUSTODY_USAGE" ;;
		switch ) [ $# = 4 ] || fail "$KEY_CUSTODY_USAGE" ;;
		rotate ) [ $# -ge 3 ] && [ "$1" = custody ] || fail "$KEY_CUSTODY_USAGE" ;;
		* ) fail "$KEY_CUSTODY_USAGE" ;;
	esac
	case $what in add | remove ) case $arg in *[!a-z0-9_.]* ) fail "$KEY_CUSTODY_USAGE" ;; esac ;; esac
	case $what in
		switch ) approval=$4 ;;
		retire ) approval=$arg ;;
		* ) approval="" ;;
	esac
	[ -z "$approval" ] || [ -s "$approval" ] || fail "no approval in $approval"
	pair_state "${1:-}"
	# Read once: the KMS in use, which a KMS_DIR that lacks it does not hide.
	now="" ids=""
	case $what in move | clear ) ;; * ) now=$(vault_says "kms current") || fail "$A_NAME does not say which KMS $vault is on. Nothing has been changed" ;; esac
	case $what in
	clear )
		busy=$(said "echo xogta-answer; pgrep -af '$(at_work)' || test \$? = 1") || fail "$A_NAME does not say whether a command is running. Nothing has been changed"
		[ -z "$busy" ] || fail "$vault: a command is running on $A_NAME, and nothing was cleared: $busy"
		# The directory is the lock, whatever it says of its owner: a full /run, or a
		# connection that broke, leaves one that says nothing. cksum is for one that is not
		# the same any more when it is removed.
		sum="cat $(lent)/owner 2>/dev/null | cksum"
		held=$(said "echo xogta-answer; if test -d $(lent); then echo xogta-there; cut -d' ' -f2- $(lent)/owner 2>/dev/null || true; fi") && was=$(said "echo xogta-answer; $sum") ||
			fail "$A_NAME does not say what is there. Nothing has been changed"
		[ -n "$held" ] || { say "$vault: there is nothing to clear on $A_NAME"; return 0; }
		held=$(whose "$held")
		lock_word=$(said "echo xogta-answer; cut -d' ' -f1 $(lent)/owner 2>/dev/null || true" | tr -cd '0-9a-f') || lock_word=""
		audit "key-custody $vault clear: of $held"
		take_back "test -d $(lent) && test \"\$($sum)\" = '$was'" || fail "$vault: nothing was cleared"
		say "$vault: gone from $A_NAME is what this left: $held. Look at \"estate.sh status\", and take a copy with \"estate.sh key-custody $vault check\"" ;;
	move )
		kms_dir "$arg" >/dev/null
		in_order
		standby_has_the_rows || fail "$vault: nothing has been moved"
		ids=$(as_installer) || exit 1
		will_wait
		lending
		lend "$arg" target custodian
		changes "move: from files to $arg, approver $(approver_of "$arg")" move || fail "$vault: the move did not go through (above)"
		standby_has_the_rows || warn "keep the files until \"estate.sh key-custody $vault check\" is clean"
		say "$vault: moved. When \"estate.sh key-custody $vault check\" is clean: estate.sh key-custody $vault forget" ;;
	check )
		on_vault check </dev/null && standby_has_the_rows || fail "$vault: not clean; keep the old copies"
		keep_copy
		say "$vault: clean, on the primary and the standby" ;;
	forget )
		# A host of an earlier release does not know the question. Then it is as it was.
		if [ "$(vault_says left)" = none ]; then
			say "$vault: there is nothing left to destroy: forget has run here before, and the keys are in $now. Nothing was changed$(gone=$(vault_says "kms previous") && [ -n "$gone" ] && echo ". To give up $gone, the KMS before this one: estate.sh key-custody $vault request-retire" || true)"; return 0
		fi
		on_vault "check forget" </dev/null && standby_has_the_rows || fail "$vault: not clean; the old copies stay"
		ids=$(as_installer) || exit 1
		lending
		# From here on the key set is the only form of the keys, so it is in two places
		# first, and the vault host compares its own with this copy.
		keep_copy
		copied=$(copy_digest) && is_hex 64 "$copied" || fail "$vault: the copy in $copy could not be read; the old copies stay"
		# What "estate.sh backup-keys" made is written down there: a line for each, its second
		# word the file's name.
		if [ -s "$STATE/$A_NAME/keys-$vault.copies" ]; then
			backups=$(awk 'NF >= 2 { print "  " $2 }' "$STATE/$A_NAME/keys-$vault.copies") || backups="  (their list, $STATE/$A_NAME/keys-$vault.copies, could not be read)"
			warn "$vault: these copies of its keys, made by backup-keys, still open it without any KMS or approver:
$backups
Have whoever holds one destroy it, or add new keys (key-custody $vault add) and write no row under the old ones. This command does not reach them.
They open every dump of its database as well, older and newer ones: the move wrapped the same keys. That ends 30 dumps after no row is under them any more"
		fi
		work "forget: the files on $A_NAME are destroyed, $now keeps the keys" "forget $copied" || {
			audit "key-custody $vault forget: did not go through to its end"; fail "$vault: the old copies were not all destroyed. Run this again"; }
		keep_copy ;; # that they were is a part of it
	request | request-retire )
		if [ "$what" = request ]; then
			gone=$(vault_says "kms previous") || fail "$A_NAME does not say which KMS $vault was on before. Nothing has been changed"
			[ -z "$gone" ] || fail "$vault: $gone, the KMS before this one, is not retired, and a vault is on two at most. Retire it first: estate.sh key-custody $vault request-retire, and with its approver's signature estate.sh key-custody $vault retire <approval>. Nothing has been changed"
		fi
		lending
		if [ "$what" = request ]; then
			kms_dir "$arg" >/dev/null
			lend "$arg" target
			asks=switch to=" to $arg" by=$now
		else
			asks=retire to=""
			by=$(vault_says "kms previous") && [ -n "$by" ] || fail "$A_NAME names no previous KMS of $vault. Nothing has been changed"
		fi
		file="$STATE/$A_NAME/request-$vault-$asks"
		said "echo xogta-answer; KEY_CUSTODY_LOCK=$lock_word sh /opt/xogta/$vault/current/role/key-custody.sh request $asks" >"$file.new" || { rm -f "$file.new"; fail "$vault: no request was made"; }
		mv "$file.new" "$file"
		audit "key-custody $vault request $asks$to: for the approver of $by, $(approver_of "$by")"
		say "$vault: the request is in $file, open for 24 hours. The approver of $by signs it on their own machine:"
		say "  tok-keys set approve -kms ... -kms-key ... -identity ... -approver-key ... -request $(basename "$file") >approval" ;;
	switch )
		kms_dir "$arg" >/dev/null
		in_order
		standby_has_the_rows || fail "$vault: nothing has been moved"
		will_wait
		lending
		give to/approval <"$approval"
		lend "$arg" target custodian
		changes "switch: from $now to $arg, approver $(approver_of "$arg")" switch || fail "$vault: the switch did not go through to its end (above)"
		say "$vault: on $arg. When you no longer need $now: estate.sh key-custody $vault request-retire" ;;
	back )
		in_order
		will_wait
		lending
		changes "back: from $now" back || fail "$vault: the way back did not go through to its end (above)" ;;
	retire )
		gone=$(vault_says "kms previous") && [ -n "$gone" ] || fail "$A_NAME names no previous KMS of $vault. Nothing has been changed"
		lending
		give to/approval <"$approval"
		changes "retire: $gone, approver $(approver_of "$gone")" retire || fail "$vault: giving up $gone did not go through to its end (above)"
		old=$(grep -lxF "$gone" "$STATE/$A_NAME/copy-$vault".*/etc/xogta/"$vault"/kms/set-*/*/identity/name 2>/dev/null | sed 's#/etc/xogta/.*##' | sort -u)
		[ -z "$old" ] || warn "these older copies have a key set that $gone opens, for as long as its keys exist:
$(printf '%s\n' "$old" | sed 's/^/  /')
Remove them when no backup of the database needs a key that is in them alone" ;;
	identity )
		case $arg in
			"$now" ) side_="" ;;
			"$(vault_says "kms previous")" ) side_=" previous" ;;
			* ) fail "$vault is not on $arg, nor was it before. To move there: estate.sh key-custody $vault request $arg" ;;
		esac
		lending
		lend "$arg" target
		changes "identity: of $arg" "identity$side_" || fail "$vault: the logins stay as they were" ;;
	tidy )
		arg=${arg#--kms-lost=}
		lending
		work "tidy${arg:+ $arg: its KMS is lost for good, said by $(printf %s "${USER:-unknown}" | tr -cd 'A-Za-z0-9._-')}" "tidy $arg" || fail "$vault: what stays is said above" ;;
	add | rewrap )
		in_order
		was=$(vault_says "kms previous") || fail "$A_NAME does not say whether $vault has a previous KMS. Nothing has been changed"
		lending
		lend "$now" custodian
		[ -z "$was" ] || lend "$was" previous-custodian
		work "$what${arg:+ $arg}: in $now${was:+ and $was}" "$what $arg" || { audit "key-custody $vault $what: did not go through"; fail "$vault: its keys are as they were"; }
		# A new key is in two places before a row needs it.
		keep_copy
		[ "$what" = add ] || return 0
		will_wait
		work "use the new key" use || fail "$vault: the new key is in its set, and the vault did not come up on it (above)"
		[ "$arg" != k_index ] || say "No card is indexed under it yet: go on with the rotation (artio-custody's README, \"Rotation\"), with estate.sh key-custody custody rotate <phase>" ;;
	remove )
		in_order
		will_wait
		lending
		changes "remove $arg: from $now" "remove $arg" || fail "$vault: $arg was not removed"
		warn "a backup, a dump or a data directory that was set aside can still need $arg. So can $STATE/$A_NAME/copy-$vault.*, which still have it" ;;
	reseal | rotate )
		in_order
		if [ "$what" = reseal ]; then runs="reseal $(printf %s "${USER:-unknown}" | tr -cd 'A-Za-z0-9._-')"
		else
			shift 2
			case $* in *[!A-Za-z0-9._/:,=\ -]* ) fail "$KEY_CUSTODY_USAGE" ;; esac
			runs="rotate $*"
		fi
		lending
		work "$runs" "$runs" || { audit "key-custody $vault $what: did not go through"; fail "$vault: that did not go through to its end"; } ;;
	esac
}

CMD=${1:-}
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
	backup-keys ) shift; cmd_backup_keys "$@" ;;
	keyring-dumps ) shift; cmd_keyring_dumps "$@" ;;
	discard-copies ) shift; cmd_discard_copies "$@" ;;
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
	renew-store-credentials ) shift; cmd_renew_store ;;
	* ) sed -n '2,65p' "$0"; exit 2 ;;
esac
