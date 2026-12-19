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
#   sh estate.sh rejoin custody|keyring
#                          rebuild the side the vault does not use as its
#                          synchronous standby (after a forced promote)
#   sh estate.sh replication custody|keyring
#                          pg_stat_replication as the vault's primary sees it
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
#   src1    source          203.0.113.15  10.0.0.15  SOURCE_KIND=ebcdic
#   src2    source          203.0.113.16  10.0.0.16  SOURCE_KIND=postgres
#   src3    source          203.0.113.17  10.0.0.17  SOURCE_KIND=kafka
#   src4    source          203.0.113.19  10.0.0.19  SOURCE_KIND=db2
#   tgt     target          203.0.113.18  10.0.0.18
#   "
#
# A host may carry more than one role — "standby,orchestra" above — and each is
# installed in turn, into its own directory.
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
	printf '%s\n' "$HOSTS" | awk 'NF && $1 !~ /^#/' |
		# "raaga" was the orchestra role before the Artio rename; old inventories still parse.
		awk '{ n = split($2, r, ","); s = ""; for (i = 1; i <= n; i++) s = s (i > 1 ? "," : "") (r[i] == "raaga" ? "orchestra" : r[i]); $2 = s; print }'
}

# check_inventory refuses an inventory that would be silently misread. Names
# key the certificate directory and ONLY; private addresses key the firewall
# and pg_hba; and keyring, custody, target and orchestra are found by role_addr,
# which takes the first match — a second one would be installed and never
# used. source may repeat, each with its SOURCE_KIND; standby repeats once per
# vault, each with its own STANDBY_OF.
check_inventory() {
	hosts_lines | awk -v db2_license="${DB2_LICENSE:-}" '
		{
			if (NF < 4) { printf "host %s: need name, role, public and private address\n", $1; bad = 1 }
			if (seen_name[$1]++) { printf "host name %s appears twice\n", $1; bad = 1 }
			if (seen_ip[$4]++)   { printf "private address %s appears twice\n", $4; bad = 1 }
			n = split($2, r, ",")
			for (i = 1; i <= n; i++) {
				role = r[i]
				if (role !~ /^(keyring|custody|standby|source|target|orchestra)$/) {
					printf "host %s: unknown role %s\n", $1, role; bad = 1
				}
				if (role ~ /^(keyring|custody|target|orchestra)$/ && count[role]++) {
					printf "role %s appears on more than one host (%s); it is looked up by role, so only the first would be used\n", role, $1; bad = 1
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
	# shellcheck disable=SC1090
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
has_role() { case ",$1," in *",$2,"* ) return 0 ;; esac; return 1; }
primary_addr_of() { role_addr "$1"; }

# role_secret_names <roles> <extras>: the secrets.env names a host with these
# roles is given, one per line, sorted. This is the whole of what each role's
# setup.sh reads from secrets.env:
#
#   keyring    the API token it serves, its pair's replication password
#   custody    the source systems' gateway credential, its replication password
#   standby    the replication password of the vault it follows, and no other
#   source     the keyring token and the gateway credential it presents, and
#              the object store's keys when the estate has a target
#   target     the object store's keys it serves
#   orchestra  the registry pull credentials, when the inventory gives them
#
# push writes each host a secrets.env of exactly these, and verify checks it.
role_secret_names() {
	for r in $(printf '%s' "$1" | tr ',' ' '); do
		case $r in
			keyring ) printf '%s\n' ARTIO_KEYRING_API_TOKEN KEYRING_REPL_PASS ;;
			custody ) printf '%s\n' CUSTODY_SOURCE_CREDENTIAL CUSTODY_REPL_PASS ;;
			standby )
				case " $2 " in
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
				done ;;
		esac
	done | sort -u
}

# write_host_secrets: $STATE/<name>/secrets.env, the lines of the estate's
# secrets.env that this host's roles use. Rewritten on every init, so a host
# whose roles change gets the new set on its next push.
write_host_secrets() {
	name=$1 role=$2 public=$3 private=$4 extras=$5
	names=$(role_secret_names "$role" "$extras")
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
		printf 'ESTATE_NAME=%s\nTHIS_ROLE=%s\nTHIS_BIND_IP=%s\n' "$ESTATE_NAME" "$role" "$private"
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
				DB2_LICENSE DB2_IMAGE DB2_IMAGE_TAR DB2_CLIDRIVER_TGZ DB2_CLIDRIVER_URL; do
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
		hosts_lines | while read -r pname prole ppublic pprivate pextras; do
			[ -n "${pname:-}" ] || continue
			[ "$pname" = "$name" ] && continue
			printf '%s %s/32 %s:%s\n' "$(cat "$STATE/$pname/wg.pub")" "$pprivate" "$ppublic" "$MESH_PORT"
		done >>"$d/wg.peers"
	fi
}

cmd_init() {
	load_inventory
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
	ssh "$SSH_USER@$public" "chmod 600 /etc/xogta/secrets.env /etc/xogta/tls/host.key; \
		[ -f /etc/xogta/wg.key ] && chmod 600 /etc/xogta/wg.key; true"
}

cmd_push() {
	load_inventory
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
				 rm -f /run/xogta/vault-operator.env; exit \$rc" <"$opfile" 2>&1 || rc=$?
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
	mv -f "$kept.new" "$kept"
	rm -f "$kept.handoff"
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

cmd_install() {
	load_inventory
	known_hosts_prime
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
	install_lines | awk '$2 ~ /(^|,)(keyring|custody|standby)(,|$)/' | {
		while read -r name roles public private extras; do
			[ -n "${name:-}" ] || continue
			vault_roles=$(printf '%s' "$roles" | tr ',' '\n' |
				grep -E '^(keyring|custody|standby)$' | paste -sd, -)
			install_one "$name" "$vault_roles" "$public" </dev/null &
		done
		wait
	}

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
	rm -f "$STATE/.install.pids"
	failed=$(install_failed)
	rm -f "$STATE"/.install-rc.*
	[ -z "$failed" ] || fail "install failed on:$failed (host.role; see the output above)"
	say "every role installed"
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
	# shellcheck disable=SC2029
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
		hosts_lines | while read -r n r pub priv ex; do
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

# -------------------------------------------------------------------- verify
#
# Each host holds the credentials of its own roles and nothing else: its
# secrets.env names exactly role_secret_names, nothing under /etc/xogta holds a
# Vault token or the installer's credential, the installer state of earlier
# releases is gone, and only a custody host with VAULT_UNSEAL=local keeps an
# unseal key. Read on the host by a script sent over stdin, so no value is
# ever printed: only names.

# The check run on each host. WANT and UNSEAL come from the command line.
VERIFY_SCRIPT='
bad=""
have=$(sed -n "s/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p" /etc/xogta/secrets.env 2>/dev/null | sort -u | paste -sd" " -)
[ "$have" = "$WANT" ] || bad="$bad secrets.env names [$have], its roles use [$WANT];"
[ "$(stat -c %a /etc/xogta/secrets.env 2>/dev/null)" = 600 ] || bad="$bad secrets.env is not 0600;"
for f in /etc/xogta/vault-init.env /etc/xogta/custody-creds.env /etc/xogta/custody-approle.env \
	/run/xogta/vault-operator.env /run/xogta/vault-handoff.env; do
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
if [ -n "$bad" ]; then echo "FAIL$bad"; else echo "ok: [$have]"; fi
'

verify_host() {
	name=$1 roles=$2 public=$3 private=$4 extras=$5
	want=$(role_secret_names "$roles" "$extras" | paste -sd' ' -)
	unseal=none
	if has_role "$roles" custody; then unseal=$VAULT_UNSEAL; fi
	# shellcheck disable=SC2029
	out=$(printf '%s' "$VERIFY_SCRIPT" | ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
		"$SSH_USER@$public" "WANT='$want' UNSEAL=$unseal sh -s" 2>&1) || out="FAIL unreachable: $out"
	printf '  %-8s %-18s %s\n' "$name" "$roles" "$out"
	case $out in *FAIL*) echo "$name" >>"$STATE/.verify-failed" ;; esac
	true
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
	# shellcheck disable=SC2016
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
		df -h /srv/pg /srv/xogta 2>/dev/null | awk "NR>1 {printf \"  disk %s %s used of %s\n\", \$6, \$5, \$2}"
		true
	' 2>/dev/null || say "  unreachable"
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
# Run it again to fail back: the sides have simply swapped.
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
# custody's HashiCorp Vault live there only, so a dead vault host is a
# reinstall (estate.sh install) against the promoted database, not this.

# PROMOTE_SCRIPT runs on one side, as root, with ACT and the side's settings
# in the environment. lib.sh comes from whichever role installed this host.
# shellcheck disable=SC2016
PROMOTE_SCRIPT='
set -eu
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
start_units() {
	systemctl ${START_VERB:-start} $UNITS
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
		systemctl stop $UNITS >/dev/null 2>&1 || true
		for u in $UNITS; do
			if systemctl is-active --quiet "$u"; then fail "$u is still active after systemctl stop"; fi
		done
		echo "stopped: $UNITS"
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
	pg_ctlcluster "$PG_VERSION" "$CL" promote >/dev/null
	n=0; until [ "$(q "SELECT pg_is_in_recovery()")" = f ]; do
		n=$((n + 1)); [ $n -lt 60 ] || fail "$CL did not leave recovery"; sleep 1
	done
	# A promoted standby serves the estate certificate, answers on the
	# private address, and admits its new standby and (when the services are
	# on another host) the vault application role, all over TLS.
	pg_tls "$CL"
	conf=/etc/postgresql/$PG_VERSION/$CL/conf.d/40-xogta-promoted.conf
	if [ "$PEER" != 127.0.0.1 ]; then
		printf "listen_addresses = '"'"'localhost,%s'"'"'\n" "$THIS_BIND_IP" >"$conf"
	else
		: >"$conf"
	fi
	chmod 0644 "$conf"
	hba=/etc/postgresql/$PG_VERSION/$CL/pg_hba.conf
	sed -i "/# xogta promoted/,\$d" "$hba"
	{
		printf "# xogta promoted\n"
		printf "host replication replicator 127.0.0.1/32 scram-sha-256\n"
		[ "$PEER" = 127.0.0.1 ] || printf "hostssl replication replicator %s/32 scram-sha-256\n" "$PEER"
		[ -z "$APP_FROM" ] || printf "hostssl %s %s %s/32 scram-sha-256\n" "$DB" "$APPROLE" "$APP_FROM"
	} >>"$hba"
	pg_ctlcluster "$PG_VERSION" "$CL" restart >/dev/null
	q "SELECT 1 FROM pg_replication_slots WHERE slot_name='"'"'standby1'"'"'" | grep -q 1 ||
		q "SELECT pg_create_physical_replication_slot('"'"'standby1'"'"')" >/dev/null
	echo "promoted: $CL on $THIS_BIND_IP:$PORT is the primary" ;;
rebuild )
	. /etc/xogta/secrets.env
	eval "pass=\${${REPL_VAR}:-}"
	[ -n "$pass" ] || fail "secrets.env has no $REPL_VAR"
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
		sed "s#@[^/@]*/#@$DSN_HOST:$DSN_PORT/#" "$f" >"$f.new"
		chmod --reference="$f" "$f.new"; chown --reference="$f" "$f.new"
		mv -f "$f.new" "$f"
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
dsn )
	set -- $DSN_FILES
	sed -n "s#.*@\([^/@]*\)/.*#\1#p" "$1" | head -1 ;;
replication )
	q "SELECT application_name, client_addr, state, sync_state, replay_lag FROM pg_stat_replication" ;;
esac
'

# promote_on <public> <env assignments...>: run PROMOTE_SCRIPT on a host.
promote_on() {
	h=$1; shift
	# shellcheck disable=SC2029
	printf '%s' "$PROMOTE_SCRIPT" | ssh -o ConnectTimeout=10 "$SSH_USER@$h" "env $* sh -s"
}

# promote_sides <vault>: sets the two sides and what the vault host runs.
promote_sides() {
	vault=$1
	case $vault in
		custody )
			DB=tokenization APPROLE=tok_app REPL_VAR=CUSTODY_REPL_PASS
			UNITS="xogta-tok-gateway xogta-tok-tokenize xogta-tok-vaultsvc"
			START_UNITS="xogta-tok-vaultsvc xogta-tok-tokenize xogta-tok-gateway"
			DSN_FILES="/etc/xogta/custody/tokenize-dsn /etc/xogta/custody/vaultsvc-dsn"
			READY_PORTS="9465 9466 9464" ;;
		keyring )
			DB=keyring APPROLE=keyvault_app REPL_VAR=KEYRING_REPL_PASS
			UNITS="xogta-artio-keyringd" START_UNITS=$UNITS
			DSN_FILES=/etc/xogta/keyring/dsn
			READY_PORTS=${KEYRING_ADMIN_PORT:-18091} ;;
		* ) fail "usage: estate.sh promote custody|keyring" ;;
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

side_state() { promote_on "$1" ACT=state CL="$2" PORT="$3" 2>/dev/null || echo unreachable; }

# A note in $STATE/fence-audit.log, made before the action it records, so a
# forced promotion is on file even when what follows fails.
audit() {
	printf '%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${USER:-unknown}" "$*" >>"$STATE/fence-audit.log" ||
		fail "could not write $STATE/fence-audit.log; nothing has been changed"
}

cmd_promote() {
	load_inventory
	want="" down=""
	for arg in "$@"; do
		case $arg in
			--old-primary-is-down=* ) down=${arg#*=} ;;
			-* ) fail "usage: estate.sh promote custody|keyring [--old-primary-is-down=powered-off|isolated]" ;;
			* ) [ -z "$want" ] || fail "usage: estate.sh promote custody|keyring"; want=$arg ;;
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
	if [ "$b" = standby ]; then
		# Fail over: the standby side becomes the primary.
		N_NAME=$B_NAME N_PUB=$B_PUB N_CL=$B_CL N_PORT=$B_PORT N_IP=$B_IP
		O_NAME=$A_NAME O_PUB=$A_PUB O_CL=$A_CL O_PORT=$A_PORT O_STATE=$a O_PEER=$A_PEER_IP
		DSN_HOST=$B_IP; [ "$B_IP" = 127.0.0.1 ] && DSN_HOST=localhost
		APP_FROM=$A_IP; [ "$B_IP" = 127.0.0.1 ] && APP_FROM=""
	elif [ "$a" = standby ]; then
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
			step "$vault: stop the vault services"
			promote_on "$A_PUB" ACT=fence CL="''" UNITS="'$UNITS'" ||
				fail "$vault: the services on $A_NAME did not stop; nothing has been promoted"
		fi
	else
		[ -z "$down" ] || fail "$vault: $O_NAME/$O_CL answers ($O_STATE), so it is fenced by stopping it, not by --old-primary-is-down; run without it"
		step "$vault: stop the vault services and fence the old primary"
		promote_on "$A_PUB" ACT=fence CL="''" UNITS="'$UNITS'" ||
			fail "$vault: the services on $A_NAME did not stop; nothing has been promoted"
		if ! promote_on "$O_PUB" ACT=fence CL="$O_CL" PORT="$O_PORT" UNITS="''"; then
			if [ "$(side_state "$O_PUB" "$O_CL" "$O_PORT")" = primary ]; then
				promote_on "$A_PUB" ACT=start UNITS="'$START_UNITS'" READY_PORTS="'$READY_PORTS'" ||
					warn "the services on $A_NAME did not come back; start them by hand"
				fail "$vault: $O_NAME/$O_CL could not be fenced and is still the primary; the services are back on it and nothing has been promoted"
			fi
			fail "$vault: $O_NAME/$O_CL could not be verified stopped; nothing has been promoted and the services on $A_NAME are stopped. Stop it, or power the host off and use --old-primary-is-down"
		fi
	fi
	step "$vault: promote $N_CL"
	promote_on "$N_PUB" ACT=promote CL="$N_CL" PORT="$N_PORT" PEER="$O_PEER" \
		DB="$DB" APPROLE="$APPROLE" APP_FROM="'$APP_FROM'" || fail "the promotion failed"
	if [ "$O_STATE" = unreachable ]; then
		if [ "$O_PUB" = "$A_PUB" ]; then
			warn "$vault: the vault host $A_NAME is the one that is down: reinstall it against $N_NAME/$N_CL (estate.sh install)"
			return 0
		fi
		step "$vault: point the services at the new primary"
		promote_on "$A_PUB" ACT=repoint DSN_FILES="'$DSN_FILES'" DSN_HOST="$DSN_HOST" DSN_PORT="$DSN_PORT" \
			UNITS="'$START_UNITS'" READY_PORTS="''" || fail "the services could not be repointed"
		warn "$vault has no standby: it does not mint until $O_NAME is back and estate.sh rejoin $vault has run"
		return 0
	fi
	step "$vault: rebuild $O_CL as the synchronous standby"
	promote_on "$O_PUB" ACT=rebuild CL="$O_CL" PORT="$O_PORT" PEER="$N_IP" PEERPORT="$N_PORT" \
		REPL_VAR="$REPL_VAR" || fail "the rebuild of $O_CL failed"
	promote_on "$N_PUB" ACT=sync CL="$N_CL" PORT="$N_PORT" || fail "the pair did not become synchronous"
	step "$vault: point the services at the new primary"
	promote_on "$A_PUB" ACT=repoint DSN_FILES="'$DSN_FILES'" DSN_HOST="$DSN_HOST" DSN_PORT="$DSN_PORT" \
		UNITS="'$START_UNITS'" READY_PORTS="'$READY_PORTS'" || fail "the services did not come back"
	cmd_replication_on "$N_PUB" "$N_PORT"
}

# cmd_rejoin <vault>: after a promote that could not fence the old primary,
# rebuild that side as the standby of the one the vault's DSN files name. The
# DSN files decide, not the database: a host that comes back after a forced
# promote may well start as a primary too, and it is the stale one.
cmd_rejoin() {
	load_inventory
	promote_sides "${1:-}"
	dsn=$(promote_on "$A_PUB" ACT=dsn DSN_FILES="'$DSN_FILES'") || fail "could not read the vault's DSN on $A_NAME"
	host=${dsn%:*} port=${dsn##*:}
	if [ "$B_IP" != 127.0.0.1 ] && [ "$host" = "$B_IP" ]; then
		N_NAME=$B_NAME N_PUB=$B_PUB N_CL=$B_CL N_PORT=$B_PORT N_IP=$B_IP
		O_NAME=$A_NAME O_PUB=$A_PUB O_CL=$A_CL O_PORT=$A_PORT
	elif [ "$port" = "$A_PORT" ]; then
		N_NAME=$A_NAME N_PUB=$A_PUB N_CL=$A_CL N_PORT=$A_PORT N_IP=$A_PEER_IP
		O_NAME=$B_NAME O_PUB=$B_PUB O_CL=$B_CL O_PORT=$B_PORT
	elif [ "$port" = "$B_PORT" ]; then
		N_NAME=$B_NAME N_PUB=$B_PUB N_CL=$B_CL N_PORT=$B_PORT N_IP=$B_IP
		O_NAME=$A_NAME O_PUB=$A_PUB O_CL=$A_CL O_PORT=$A_PORT
	else
		fail "$vault: the DSN names $dsn, which is neither side"
	fi
	n=$(side_state "$N_PUB" "$N_CL" "$N_PORT")
	o=$(side_state "$O_PUB" "$O_CL" "$O_PORT")
	say "$vault: the vault uses $N_NAME/$N_CL ($n); $O_NAME/$O_CL is $o"
	[ "$n" = primary ] || fail "$vault: $N_NAME/$N_CL is $n, not a primary; nothing to rejoin to"
	[ "$o" != unreachable ] || fail "$vault: $O_NAME is still unreachable"
	if [ "$o" = standby ]; then
		say "$vault: $O_NAME/$O_CL is already a standby; nothing to do"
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

case ${1:-} in
	init )    shift; cmd_init "$@" ;;
	push )    shift; cmd_push "$@" ;;
	install ) shift; cmd_install "$@" ;;
	status )  shift; cmd_status "$@" ;;
	up )      shift; cmd_init; cmd_push; cmd_install; cmd_status; cmd_verify ;;
	verify )  shift; cmd_verify "$@" ;;
	unseal )  shift; cmd_unseal "$@" ;;
	harvest ) shift; cmd_harvest "$@" ;;
	watch )   shift; cmd_watch "$@" ;;
	promote ) shift; cmd_promote "$@" ;;
	rejoin )  shift; cmd_rejoin "$@" ;;
	replication ) shift; cmd_replication "$@" ;;
	* ) sed -n '2,40p' "$0"; exit 2 ;;
esac
