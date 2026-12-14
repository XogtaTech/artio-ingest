#!/bin/sh
# Bring up an estate across several hosts, from this machine.
#
#   sh estate.sh init      issue the CA, the certificates, the keys, the config
#   sh estate.sh push      copy each host its release and its configuration
#   sh estate.sh install   run install.sh on each host, in dependency order
#   sh estate.sh status    ask each host what it is running
#   sh estate.sh harvest   copy every log, metric and artifact to this machine
#
# Any of these takes ONLY="name name" to act on some hosts and not others:
#
#   ONLY="src1 tgt" sh estate.sh harvest
#   sh estate.sh watch     harvest on a loop, so a lost box loses minutes
#   sh estate.sh up        all four, in that order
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
# copied anywhere but the host it belongs to.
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
	hosts_lines | awk '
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
					if (kind != "" && kind !~ /^(ebcdic|postgres|kafka)$/) {
						printf "source %s: SOURCE_KIND must be ebcdic, postgres or kafka\n", $1; bad = 1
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
			for k in APACHE_MIRROR KAFKA_TGZ KAFKA_VERSION KAFKA_SHA512; do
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
	say "wrote estate.conf for each host"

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
	scp -q "$STATE/secrets.env" "$SSH_USER@$public:/etc/xogta/secrets.env"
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
		# The exit status is written to a file because it would otherwise be
		# lost to the pipe: sed's status is the pipeline's, so a role that
		# failed used to leave "estate.sh install" reporting success.
		{
			rc=0
			ssh -o StrictHostKeyChecking=accept-new "$SSH_USER@$public" \
				"sh /opt/xogta/release/install.sh --role $role \
				 --archive /opt/xogta/release/$archive \
				 --checksums /opt/xogta/release/SHA256SUMS" 2>&1 || rc=$?
			echo "$rc" >"$STATE/.install-rc.$name.$role"
		} | sed "s/^/[$name $role] /"
	done
}

# install_failed lists the host/role pairs whose install exited non-zero.
install_failed() {
	for f in "$STATE"/.install-rc.*; do
		[ -r "$f" ] || continue
		[ "$(cat "$f")" = 0 ] || printf ' %s' "${f#"$STATE"/.install-rc.}"
	done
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
	hosts_lines | awk '$2 ~ /(^|,)(keyring|custody|standby)(,|$)/' | {
		while read -r name roles public private extras; do
			[ -n "${name:-}" ] || continue
			vault_roles=$(printf '%s' "$roles" | tr ',' '\n' |
				grep -E '^(keyring|custody|standby)$' | paste -sd, -)
			install_one "$name" "$vault_roles" "$public" </dev/null &
		done
		wait
	}

	step "target"
	hosts_lines | awk '$2 ~ /(^|,)target(,|$)/' |
		while read -r name roles public private extras; do
			[ -n "${name:-}" ] || continue
			install_one "$name" target "$public" </dev/null
		done

	step "control plane"
	hosts_lines | awk '$2 ~ /(^|,)orchestra(,|$)/' |
		while read -r name roles public private extras; do
			[ -n "${name:-}" ] || continue
			install_one "$name" orchestra "$public" </dev/null
		done

	# The source hosts check both vaults at the end of their own install, so
	# they go last. They are independent of each other and run together.
	step "source systems"
	hosts_lines | awk '$2 ~ /(^|,)source(,|$)/' | {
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

case ${1:-} in
	init )    shift; cmd_init "$@" ;;
	push )    shift; cmd_push "$@" ;;
	install ) shift; cmd_install "$@" ;;
	status )  shift; cmd_status "$@" ;;
	up )      shift; cmd_init; cmd_push; cmd_install; cmd_status ;;
	harvest ) shift; cmd_harvest "$@" ;;
	watch )   shift; cmd_watch "$@" ;;
	* ) sed -n '2,40p' "$0"; exit 2 ;;
esac
