#!/bin/sh
# Shared shell for the estate role installers. Sourced, never executed.
#
# Everything here runs on the host being installed, as root, on a machine that
# may have nothing on it yet. It is POSIX sh for the same reason install.sh is:
# the first thing a fresh OVH image has is /bin/sh, and the second thing it has
# is opinions about which shell is really bash.
#
# Debian and Ubuntu only. RHEL derivatives are refused by name rather than
# attempted, because a half-supported package manager fails somewhere in the
# middle, with a Postgres already half installed.

say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

need_root() {
	[ "$(id -u)" = 0 ] || fail "this must run as root (it installs packages and systemd units)"
}

# os_check sets $OS_ID and $OS_CODENAME, or refuses.
os_check() {
	[ -r /etc/os-release ] || fail "no /etc/os-release: unsupported system"
	# shellcheck disable=SC1091 # /etc/os-release is the host's own file, read at run time
	. /etc/os-release
	OS_ID=$ID
	OS_CODENAME=${VERSION_CODENAME:-}
	case $OS_ID in
		debian | ubuntu ) ;;
		* ) fail "unsupported distribution '$OS_ID'; this installs on debian or ubuntu" ;;
	esac
	[ -n "$OS_CODENAME" ] || fail "no VERSION_CODENAME in /etc/os-release"
}

# A fresh host is often running unattended-upgrades in its first minutes, and
# apt-get gives up at once on the dpkg lock it holds ("Could not get lock
# /var/lib/dpkg/lock-frontend"), which failed a role's packages step in a
# rehearsal. DPkg::Lock::Timeout makes apt wait for the lock instead.
apt_quiet() {
	DEBIAN_FRONTEND=noninteractive apt-get -qq -o Dpkg::Use-Pty=0 -o DPkg::Lock::Timeout=600 "$@"
}

pkg_install() {
	if [ -z "${APT_UPDATED:-}" ]; then
		# apt checks signatures as its own user. An installer before v1.10.6
		# left the keys the roles add root-only on a WireGuard host, and then
		# every update fails, this one first.
		for k in pgdg hashicorp grafana; do
			[ ! -f "/usr/share/keyrings/$k.gpg" ] || chmod 0644 "/usr/share/keyrings/$k.gpg"
		done
		apt_quiet update; APT_UPDATED=1
	fi
	apt_quiet install -y --no-install-recommends "$@" >/dev/null
}

rand_hex() { openssl rand -hex "${1:-32}"; }

# custody_vault_principals <tokenize credential> <gateway credential> <gateway
# fetch ceiling>: Artio Custody vaultsvc's principals file, on stdout. The
# tokenize service stores; the gateway fetches (for /v1/reveal/detokenize),
# reads attributes, and reads and charges the reveal grant counters, which
# vaultsvc keeps for it (vault:reveal-state: the gateway holds no database).
# Without vault:reveal-state every reveal is refused 503 "state" and vaultsvc
# logs "forbidden: gateway lacks vault:reveal-state".
# test/custody-principals-test.sh holds the lists to these.
custody_vault_principals() {
	cat <<EOF
{
  "$1": {
    "Name": "tokenize-service",
    "Capabilities": ["vault:store"],
    "MaxRows": 1000000, "CDEAttested": true
  },
  "$2": {
    "Name": "gateway",
    "Capabilities": ["vault:fetch", "vault:attributes", "vault:attributes:bin", "vault:reveal-state"],
    "MaxRows": $3, "CDEAttested": true
  }
}
EOF
}

# host_arch prints this host's architecture as release archives name it.
host_arch() {
	case $(uname -m) in
		x86_64 | amd64 ) echo amd64 ;;
		aarch64 | arm64 ) echo arm64 ;;
		* ) fail "unsupported architecture $(uname -m); the estate installs on amd64 or arm64" ;;
	esac
}

# fetch_pinned URL SHA256 DEST downloads URL to DEST and keeps it only if its
# sha256 is SHA256. Every third-party file a role runs or installs comes
# through here, at a pinned version whose checksum is written in the role, so
# a moved branch or a replaced release asset is refused rather than run as
# root. It returns 1 when the download fails and 2 when the checksum differs
# (DEST is removed); the caller decides whether that is fatal.
fetch_pinned() {
	fp_url=$1 fp_want=$2 fp_dest=$3
	[ -n "$fp_want" ] || { warn "no sha256 given for $fp_url"; return 2; }
	curl -fsSL --proto '=https,file' --connect-timeout 20 --retry 3 -o "$fp_dest" "$fp_url" || {
		rm -f "$fp_dest"
		warn "could not download $fp_url"
		return 1
	}
	fp_got=$(sha256sum "$fp_dest" | awk '{print $1}')
	if [ "$fp_got" != "$fp_want" ]; then
		rm -f "$fp_dest"
		warn "$fp_url has sha256 $fp_got, not $fp_want"
		return 2
	fi
}

# put_file <path> <mode> [<user:group>] writes a file from stdin so that a power cut
# leaves the old one or the new one, whole. A file written in place and not synced can
# come back empty: a certificate did, and Postgres would not start with it. Every file a
# host cannot start without, or cannot get back, is written with this
# (test/safe-writes-test.sh).
put_file() {
	pf_new="$(dirname "$1")/.$(basename "$1").new"
	(umask 077; cat >"$pf_new")
	[ -z "${3:-}" ] || chown "$3" "$pf_new"
	chmod "$2" "$pf_new"
	sync "$pf_new"
	mv -f "$pf_new" "$1"
	sync "$(dirname "$1")"
}

# add_to_file <path> adds stdin to a file in the same way.
add_to_file() {
	af_as="644 root:root"
	[ ! -e "$1" ] || af_as=$(stat -c '%a %U:%G' "$1")
	{ [ ! -e "$1" ] || cat "$1"; cat; } | put_file "$1" "${af_as% *}" "${af_as#* }"
}

# write_secret_env writes a root-only environment file for a systemd unit.
# Secrets reach a service through EnvironmentFile and never through a command
# line, because /proc/<pid>/cmdline is world-readable and `ps` is how a key
# ends up in a screenshot.
write_secret_env() {
	path=$1; shift
	(umask 077; mkdir -p "$(dirname "$path")")
	{
		# Values are single-quoted. These files are read two ways: systemd's
		# EnvironmentFile=, which strips one layer of quotes, and "set -a; .
		# file" in the install steps, which is the shell. Unquoted, a Postgres
		# DSN carrying "?sslmode=disable&application_name=..." ends the
		# assignment at the "&" — the shell runs it as a background job, so the
		# variable is never set in the parent, and the step that needed it
		# reported the value as missing while the file plainly contained it.
		for kv in "$@"; do
			k=${kv%%=*}
			v=${kv#*=}
			# A single quote inside a single-quoted string is closed, escaped
			# and reopened; systemd and the shell both read this back correctly.
			case $v in
				*\'* ) v=$(printf '%s' "$v" | sed "s/'/'\\\\''/g") ;;
			esac
			printf "%s='%s'\n" "$k" "$v"
		done
	} | put_file "$path" 0600 root:root
}

# ------------------------------------------------- keys kept in a KMS --
#
# KEY_CUSTODY in the inventory names a KMS (docs/ESTATE.md, "Keys in a KMS"). A
# service's identity there is a directory: kms.env, one VAR=value to a line as
# the KMS's own clients name them, and the files those name, written @file. No
# value may hold a space. Nothing here knows which KMS it is.

# kms_env <directory>: its variables, with @file made a path.
kms_env() {
	[ -s "$1/kms.env" ] || fail "no $1/kms.env: the KMS identity is missing (KMS_DIR in the inventory)"
	! grep -v '^#' "$1/kms.env" | grep -q '[^#]* ' || fail "$1/kms.env has a space in a line; it is VAR=value, unquoted"
	sed -e '/^#/d' -e '/^$/d' -e "s#=@#=$1/#" "$1/kms.env"
}

# kms_identity <name> <user> [<function>]: what push brought for a service's KMS
# identity becomes that service's alone, in /etc/xogta/kms/<name>, with <name>.env
# beside it for its unit. push leaves it aside and does not replace what a running
# service reads: it would belong to root, and the service's next start would fail.
#
# One that differs from what the service has is taken only when it opens the keys,
# which the function shows, given the directory. An inventory that names another KMS
# is not a move to it: the keys here would not open again.
kms_identity() {
	pushed=/etc/xogta/kms.pushed/$1 own=/etc/xogta/kms/$1
	install -d -m 0755 /etc/xogta/kms
	if [ -s "$pushed/kms.env" ] && [ "$(files_digest "$pushed" .)" != "$(files_digest "$own" . 2>/dev/null)" ]; then
		ki_new=/etc/xogta/kms/$1.new
		rm -rf "/etc/xogta/kms/$1.new"
		install -d -m 0500 -o "$2" -g "$2" "$ki_new"
		for f in "$pushed"/*; do install -m 0400 -o "$2" -g "$2" "$f" "$ki_new/${f##*/}"; done
		if [ ! -s "$own/kms.env" ] || "$3" "$ki_new"; then
			sync # as put_file does for one file: whole before it takes the other's place
			rm -rf "/etc/xogta/kms/$1"
			mv -T "$ki_new" "$own"
			sync /etc/xogta/kms
		else
			rm -rf "/etc/xogta/kms/$1.new"
			warn "the KMS identity this push brought for $1 does not open its keys now. $1 keeps the one it has. If the identity was renewed, check it; to move the keys to another KMS, change nothing here by hand (docs/ESTATE.md, \"Keys in a KMS\")"
		fi
	fi
	[ -s "$own/kms.env" ] || fail "no $own/kms.env: the KMS identity is missing (KMS_DIR in the inventory, then push)"
	# shellcheck disable=SC2046 # one VAR=value to a word
	write_secret_env "$own.env" $(kms_env "$own")
}

# comes_up <url> <seconds> <unit>...: waits for the url to answer 200, and stops
# waiting once systemd has had to start one of the units again three times: what
# ends it at once, each time, is nothing that waiting mends.
comes_up() {
	cu_url=$1 cu_left=$2; shift 2
	while [ "$cu_left" -gt 0 ]; do
		wait_http "$cu_url" 1 && return 0
		for u in "$@"; do
			n=$(systemctl show "$u" -p NRestarts --value 2>/dev/null || echo 0)
			[ "${n:-0}" -lt 3 ] || { warn "$u was started ${n} times and ends each time"; return 1; }
		done
		cu_left=$((cu_left - 1))
	done
	return 1
}

# files_digest <root> <names>: one digest of every file under them, which two
# copies share only if they hold the same files with the same contents.
files_digest() (
	cd "$1" || exit 1
	# shellcheck disable=SC2086 # one name to a word
	for f in $(find $2 -type f 2>/dev/null | LC_ALL=C sort); do
		printf '%s %s\n' "$f" "$(openssl dgst -sha256 -r <"$f" | cut -d' ' -f1)"
	done | openssl dgst -sha256 -r | cut -d' ' -f1
)

local_db() { # local_db <port> <database> <query>, as postgres on this host
	printf '%s' "$3" | su postgres -c "psql -p $1 -d $2 -qtA -v ON_ERROR_STOP=1"
}

# db_elsewhere <dsn file>: host:port of the vault's database when it is on another
# host, which a failover leaves it on. Nothing when it is here or not yet anywhere.
db_elsewhere() {
	[ -s "$1" ] || return 0
	de_at=$(sed -n 's#.*@\([^/@]*\)/.*#\1#p' "$1" | head -1)
	case $de_at in localhost:* | 127.0.0.1:* | "" ) ;; * ) echo "$de_at" ;; esac
}

# pg_follow <cluster> <port> <host:port> <password>: this host's side of a pair
# whose primary is elsewhere. A cluster that is here is left as it is: rejoin is
# what rebuilds a stale one.
pg_follow() {
	if pg_lsclusters -h | awk '{print $1, $2}' | grep -q "^$PG_VERSION $1$" && ! pg_unfinished "$1"; then
		say "the vault's database is on $3; $1 here stays as it is (estate.sh rejoin rebuilds it)"
		return 0
	fi
	say "the vault's database is on $3; $1 here becomes its standby"
	pg_create_standby "$1" "$2" "${3%:*}" "${3##*:}" "$4"
	pg_tls "$1"
	pg_ctlcluster "$PG_VERSION" "$1" restart >/dev/null 2>&1 || true
}

# unit_log <unit>: its journal since it last started.
unit_log() {
	journalctl -u "$1" --since "$(systemctl show "$1" -p ExecMainStartTimestamp --value)" -o cat --no-pager
}

# vault_db <dsn file> <query>: asks the database a vault's DSN names, wherever
# its primary is now. The password goes in the environment, not on a command
# line.
vault_db() (
	dsn=$(cat "$1") rest=${dsn#*://}
	PGUSER=${rest%%:*} rest=${rest#*:}
	PGPASSWORD=${rest%%@*} rest=${rest#*@}
	at=${rest%%/*} rest=${rest#*/}
	PGHOST=${at%:*} PGPORT=${at##*:} PGDATABASE=${rest%%\?*}
	PGSSLMODE=verify-full PGSSLROOTCERT=/etc/xogta/tls/ca.pem
	export PGUSER PGPASSWORD PGHOST PGPORT PGDATABASE PGSSLMODE PGSSLROOTCERT
	psql -qtAc "$2"
)

ensure_user() {
	id -u "$1" >/dev/null 2>&1 && return 0
	useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$1"
}

# docker_install puts Docker on this host when it has none, for the two things
# the estate runs from an image outside Kubernetes: a source host's Db2 and an
# Orchestra Agent. A Docker already here is used as it is.
docker_install() {
	if ! command -v docker >/dev/null 2>&1; then
		# A Docker installed here stays out of the firewall: both containers use
		# the host's network, and without these it adds iptables chains and a
		# bridge that the estate's nftables table neither needs nor expects.
		install -d -m 0755 /etc/docker
		[ -s /etc/docker/daemon.json ] ||
			printf '{\n  "iptables": false,\n  "ip6tables": false,\n  "bridge": "none"\n}\n' >/etc/docker/daemon.json
		pkg_install docker.io
		systemctl restart docker
	fi
	# Behind a proxy, the daemon pulls through it too: it does not read the
	# environment this script runs in. Without one, nothing is written.
	if [ -n "${https_proxy:-${HTTPS_PROXY:-}}" ]; then
		install -d -m 0755 /etc/systemd/system/docker.service.d
		put_file /etc/systemd/system/docker.service.d/xogta-proxy.conf 0644 <<PROXY
[Service]
Environment="HTTP_PROXY=${http_proxy:-${HTTP_PROXY:-}}" "HTTPS_PROXY=${https_proxy:-${HTTPS_PROXY:-}}" "NO_PROXY=${no_proxy:-${NO_PROXY:-}}"
PROXY
		systemctl daemon-reload
		systemctl restart docker
	fi
}

# install_unit writes a unit from stdin and enables it. The caller starts it,
# so a role can write every unit first and then bring them up in order.
install_unit() {
	name=$1
	put_file "/etc/systemd/system/$name" 0644
	systemctl daemon-reload
	# A unit an earlier install left crash-looping has used up its start limit,
	# and systemd would refuse the restart that follows.
	systemctl reset-failed "$name" >/dev/null 2>&1 || true
	systemctl enable "$name" >/dev/null 2>&1 || true
}

# wait_http polls a URL until it answers 200, or gives up. A service that is
# "started" is not a service that is ready, and the next step of an install
# usually needs ready. wait_http <url> [tries] [ca file] [cert] [key]: with a CA
# file the server's certificate is verified against it, and with a certificate
# and its key this host presents them.
wait_http() {
	url=$1 tries=${2:-60} cafile=${3:-} wh_cert=${4:-} wh_key=${5:-}
	while [ "$tries" -gt 0 ]; do
		if [ -n "$cafile" ]; then
			code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 --cacert "$cafile" \
				${wh_cert:+--cert "$wh_cert" --key "$wh_key"} "$url" 2>/dev/null || true)
		else
			code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$url" 2>/dev/null || true)
		fi
		[ "$code" = 200 ] && return 0
		[ $((tries % 30)) -ne 20 ] || say "  still waiting for $url (${code:-no answer})"
		tries=$((tries - 1))
		sleep 1
	done
	return 1
}

# --------------------------------------------------------------- host tuning --
#
# Two sockets of DDR4 make this a NUMA machine, and the defaults on a NUMA
# machine are wrong for a database in three specific ways.
host_tune() {
	pkg_install numactl
	# Transparent huge pages: Postgres asks for explicit huge pages (see
	# pg_tune) and THP on top of that causes stalls while khugepaged
	# defragments under a write-heavy load. Off at boot, not just now.
	install_unit xogta-thp.service <<'EOF'
[Unit]
Description=disable transparent huge pages (explicit huge pages are used instead)
DefaultDependencies=no
After=sysinit.target local-fs.target
Before=postgresql.service
# A container cannot write these files; the host it runs on owns the setting.
ConditionVirtualization=!container

[Service]
Type=oneshot
RemainAfterExit=true
ExecStart=/bin/sh -c 'echo never > /sys/kernel/mm/transparent_hugepage/enabled; echo never > /sys/kernel/mm/transparent_hugepage/defrag'

[Install]
WantedBy=basic.target
EOF
	systemctl start xogta-thp.service >/dev/null 2>&1 || true

	# A machine with 256 GB should not be swapping a vault's buffers out, and
	# zone_reclaim on a NUMA box makes the kernel reclaim locally rather than
	# use the other socket's memory — which for a shared buffer pool is the
	# wrong trade.
	put_file /etc/sysctl.d/61-xogta-host.conf 0644 <<'EOF'
vm.swappiness = 1
vm.zone_reclaim_mode = 0
vm.dirty_background_ratio = 3
vm.dirty_ratio = 10
EOF
	sysctl -q --system >/dev/null 2>&1 || true
	# Logs are evidence here, and these boxes are returned at the end of the
	# session: a log that was rate-limited away, or that lived only in a ring
	# buffer, is a question nobody can answer afterwards.
	mkdir -p /etc/systemd/journald.conf.d
	put_file /etc/systemd/journald.conf.d/xogta.conf 0644 <<'EOF'
[Journal]
Storage=persistent
Compress=yes
RateLimitIntervalSec=0
RateLimitBurst=0
SystemMaxUse=40G
SystemMaxFileSize=1G
MaxRetentionSec=0
ForwardToSyslog=no
EOF
	systemctl restart systemd-journald >/dev/null 2>&1 || true
	say "host: THP off, swappiness 1, NUMA zone reclaim off, journal persistent and unthrottled$(numa_nodes)"
}

numa_nodes() {
	n=$(ls -d /sys/devices/system/node/node[0-9]* 2>/dev/null | wc -l | tr -d ' ')
	[ "${n:-0}" -gt 1 ] && printf ', %s NUMA nodes' "$n"
}

# pg_numa_interleave <cluster>: spread a cluster's shared memory across both
# sockets instead of filling one.
#
# A 64 GB buffer pool allocated on one node means every backend on the other
# socket reads across the interconnect, and on DDR4 that is the difference
# between a local read and one that costs twice as much. Interleaving makes
# every backend equally far away, which is the best answer without pinning
# backends to nodes.
pg_numa_interleave() {
	cluster=$1
	[ "$(ls -d /sys/devices/system/node/node[0-9]* 2>/dev/null | wc -l)" -gt 1 ] || return 0
	unit="postgresql@$PG_VERSION-$cluster"
	mkdir -p "/etc/systemd/system/$unit.service.d"
	put_file "/etc/systemd/system/$unit.service.d/10-numa.conf" 0644 <<EOF
[Service]
ExecStart=
ExecStart=/usr/bin/numactl --interleave=all /usr/bin/pg_ctlcluster --skip-systemctl-redirect $PG_VERSION-$cluster start
EOF
	systemctl daemon-reload
}

# ------------------------------------------------------------------ storage --
#
# These hosts have a small boot disk and several large NVMe devices. Left
# alone, Postgres and a 228 GiB extract both land on the boot disk and the
# install fails hours later, out of space, in the middle of a run.
#
# storage_prepare <mountpoint> [stripe]
#   Claims every unmounted, unpartitioned NVMe that is not the boot device,
#   makes one filesystem and mounts it. With "stripe" and more than one device
#   it builds a RAID 0 first: for scratch that is read back once, twice the
#   spindles is twice the read throughput, and losing a striped array loses a
#   file that is regenerated rather than data that matters.
storage_prepare() {
	mountpoint=$1 mode=${2:-single}
	mkdir -p "$mountpoint"
	# The services below it run as their own users. An installer before v1.10.6
	# left it root-only on a WireGuard host.
	chmod 0755 "$mountpoint"
	if mountpoint -q "$mountpoint" 2>/dev/null; then
		say "$mountpoint is already a mount: $(df -h "$mountpoint" | awk 'NR==2 {print $2 " on " $1}')"
		return 0
	fi
	pkg_install util-linux xfsprogs mdadm

	root_dev=$(findmnt -no SOURCE / | sed 's/p\?[0-9]*$//')
	devs=""
	for d in /dev/nvme?n1 /dev/nvme??n1; do
		[ -b "$d" ] || continue
		case $d in "$root_dev"* ) continue ;; esac
		# Anything holding a filesystem, a partition or an array is left alone:
		# this must never eat a disk that already has something on it.
		lsblk -no FSTYPE,MOUNTPOINT "$d" 2>/dev/null | tr -d ' \n' | grep -q . && continue
		devs="$devs $d"
	done
	# shellcheck disable=SC2086 # $devs holds /dev/nvme*n1 paths from the glob above (no spaces); set -- splits them into one argument each
	set -- $devs
	[ $# -gt 0 ] || { warn "no spare NVMe found; $mountpoint stays on the boot disk"; return 0; }

	if [ "$mode" = stripe ] && [ $# -gt 1 ]; then
		say "striping $* into /dev/md0"
		mdadm --create /dev/md0 --run --level=0 --raid-devices=$# "$@" >/dev/null 2>&1
		target=/dev/md0
		mdadm --detail --scan >>/etc/mdadm/mdadm.conf 2>/dev/null || true
	else
		target=$1
		[ $# -gt 1 ] && say "using $1 for $mountpoint; $(shift; echo "$*") left unused"
	fi

	mkfs.xfs -f -q "$target" >/dev/null
	uuid=$(blkid -s UUID -o value "$target")
	grep -q "$uuid" /etc/fstab 2>/dev/null ||
		printf 'UUID=%s %s xfs noatime,nodiratime 0 2\n' "$uuid" "$mountpoint" | add_to_file /etc/fstab
	mount "$mountpoint"
	say "$mountpoint: $(df -h "$mountpoint" | awk 'NR==2 {print $2}') on $target"
}

# pg_move_datadir <cluster> <parent>: put a cluster's data on the fast disk.
# Called before the cluster holds anything, so this is a move of an empty
# directory rather than a copy of a database.
pg_move_datadir() {
	cluster=$1 parent=$2
	old="/var/lib/postgresql/$PG_VERSION/$cluster"
	new="$parent/postgresql/$PG_VERSION/$cluster"
	[ -d "$old" ] || return 0
	case $(readlink -f "$old") in "$new" ) return 0 ;; esac
	pg_ctlcluster "$PG_VERSION" "$cluster" stop >/dev/null 2>&1 || true
	install -d -o postgres -g postgres -m 0750 "$(dirname "$new")"
	# mv into an existing directory puts the cluster *inside* it, which is how
	# /srv/pg/postgresql/17/keyring/keyring came to exist: a second run moved a
	# fresh PGDATA into the previous run's leftovers, then failed with
	# "unable to remove target: Directory not empty" and left both behind.
	# The authoritative copy is the one initdb just made; the leftover is kept
	# under a dated name rather than deleted, because a data directory from a
	# failed install is sometimes the only record of what it did.
	if [ -e "$new" ]; then
		stale="$new.stale-$(date -u +%Y%m%dT%H%M%SZ)"
		mv "$new" "$stale"
		warn "moved a data directory left by an earlier run to $stale ($(du -sh "$stale" 2>/dev/null | cut -f1))"
	fi
	mv "$old" "$new"
	ln -sfn "$new" "$old"
	chown -h postgres:postgres "$old"
}

# tls_prepare makes the estate CA readable by the accounts that must verify
# against it — postgres for replication, the service users for their clients.
#
# A CA certificate is public by definition; the private key beside it is not,
# and stays 0600. /etc/xogta arrives 0700 from the operator's push, which is
# right for the secrets in it and wrong for the one file every service needs:
# without this, pg_basebackup fails with "root certificate file does not
# exist", which is true only in the sense that postgres cannot see it.
tls_prepare() {
	chmod 0755 /etc/xogta /etc/xogta/tls 2>/dev/null || true
	chmod 0644 /etc/xogta/tls/ca.pem /etc/xogta/tls/host.crt 2>/dev/null || true
	chmod 0600 /etc/xogta/tls/host.key 2>/dev/null || true
	# Everything secret in /etc/xogta keeps its own mode; these are the files
	# that are secret, and they are 0600 whoever wrote them.
	for f in /etc/xogta/*.env /etc/xogta/wg.key; do
		[ -e "$f" ] && chmod 0600 "$f" 2>/dev/null || true
	done
}

# --------------------------------------------------------------- transport --
#
# Two ways for the hosts to reach each other, and the choice is about what the
# private network already gives you:
#
#   vlan       the provider's private network. Services bind their private
#              address; every hop is still TLS, verified against the estate CA.
#   wireguard  a tunnel the estate builds itself, for hosts that share nothing
#              but the public internet.
#
# TLS is not the tunnel's job in either case. It was, before these services had
# TLS listeners at all — and a 10 Gbit private network is worth measuring
# without a tunnel's CPU cost in the middle of it.
#
# address_before_interface: a program may listen on this host's private address
# before the interface that carries it is up. After a restart the two come up in
# any order. Postgres binds what is there, warns about the rest and never tries
# again, so a vault whose tunnel came second had no standby and did not mint.
# Waiting for the interface instead would keep a host with a broken tunnel from
# starting its database at all. The kernel reads this before any service
# starts. estate.sh push writes the same file, so a host that is already
# installed gets it without an install.
address_before_interface() {
	printf '# Written by the Artio estate installer: listen on the estate address before its interface is up.\nnet.ipv4.ip_nonlocal_bind = 1\n' |
		put_file "${SYSCTL_DIR:-/etc/sysctl.d}/62-xogta-address.conf" 0644
	sysctl -q -w net.ipv4.ip_nonlocal_bind=1 >/dev/null ||
		fail "net.ipv4.ip_nonlocal_bind cannot be set here; after a restart the services would miss the estate address"
}

# net_setup <transport>: brings the private address up, or checks it is there.
net_setup() {
	address_before_interface
	case ${1:-wireguard} in
		vlan )
			# The address is the provider's to hand out; this only refuses to
			# continue if the host cannot actually use it, which is a much
			# better error than a connection refused an hour into a run.
			ip -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -qx "$THIS_BIND_IP" ||
				fail "$THIS_BIND_IP is not an address of this host; check the VLAN interface"
			say "private network: $THIS_BIND_IP (vlan, no tunnel)"
			;;
		wireguard )
			wg_install
			[ -r /etc/xogta/wg.key ] || fail "missing /etc/xogta/wg.key (estate.sh writes it)"
			[ -r /etc/xogta/wg.peers ] || fail "missing /etc/xogta/wg.peers (estate.sh writes it)"
			wg_configure "${MESH_IF:-wg0}" "$THIS_BIND_IP/${MESH_PREFIX:-24}" \
				"${MESH_PORT:-51820}" /etc/xogta/wg.key /etc/xogta/wg.peers
			say "mesh: $THIS_BIND_IP on ${MESH_IF:-wg0}"
			;;
		* ) fail "unknown transport '$1' (vlan or wireguard)" ;;
	esac
}

# ---------------------------------------------------------------- wireguard --

wg_install() {
	pkg_install wireguard-tools
	modprobe wireguard 2>/dev/null || true
}

# wg_configure <iface> <cidr> <listen-port> <private-key-file> <peers-file>
# peers-file holds one "<pubkey> <allowed-ips> <endpoint-or-->" per line.
wg_configure() {
	iface=$1 cidr=$2 port=$3 keyfile=$4 peers=$5
	conf=${WG_DIR:-/etc/wireguard}/$iface.conf
	mkdir -p "${WG_DIR:-/etc/wireguard}"
	# put_file's umask is in a subshell: it must not outlive the key. It did, and
	# everything the role made afterwards was root-only.
	{
		printf '[Interface]\n'
		printf 'Address = %s\n' "$cidr"
		printf 'ListenPort = %s\n' "$port"
		printf 'PrivateKey = %s\n' "$(cat "$keyfile")"
		while read -r pub allowed endpoint; do
			[ -n "$pub" ] || continue
			printf '\n[Peer]\nPublicKey = %s\nAllowedIPs = %s\n' "$pub" "$allowed"
			[ "$endpoint" = "-" ] || printf 'Endpoint = %s\nPersistentKeepalive = 25\n' "$endpoint"
		done <"$peers"
	} | put_file "$conf" 0600
	if systemctl is-active --quiet "wg-quick@$iface"; then
		# Up already: "enable --now" would leave it as it is, and a host added
		# to the inventory would be in the file and never in the tunnel.
		# syncconf applies the difference and keeps the sessions there are,
		# so a vault's replication does not drop for it.
		wg-quick strip "$conf" >"$conf.strip" && wg syncconf "$iface" "$conf.strip" ||
			{ rm -f "$conf.strip"; fail "wireguard would not take the new peers ($conf)"; }
		rm -f "$conf.strip"
		systemctl enable "wg-quick@$iface" >/dev/null 2>&1 || true
	else
		systemctl enable --now "wg-quick@$iface" >/dev/null 2>&1 || systemctl restart "wg-quick@$iface"
	fi
	ip -brief addr show "$iface" >/dev/null 2>&1 || fail "wireguard interface $iface did not come up"
}

# ----------------------------------------------------------------- postgres --
#
# Both vaults run a synchronous primary/standby pair. The pair is what the
# vaults' own gates check — artio-keyringd refuses to mint without a standby in
# sync — so it is not optional and not a later step.

PG_VERSION=${PG_VERSION:-17}

pg_install() {
	pkg_install curl ca-certificates gnupg
	if [ ! -f /usr/share/keyrings/pgdg.gpg ]; then
		curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc |
			gpg --dearmor -o /usr/share/keyrings/pgdg.gpg
		printf 'deb [signed-by=/usr/share/keyrings/pgdg.gpg] https://apt.postgresql.org/pub/repos/apt %s-pgdg main\n' \
			"$OS_CODENAME" >/etc/apt/sources.list.d/pgdg.list
		APT_UPDATED=
	fi
	pkg_install "postgresql-$PG_VERSION" "postgresql-client-$PG_VERSION" "postgresql-contrib-$PG_VERSION"
	# Debian creates a "main" cluster on install. The roles create their own
	# with their own tuning, so the default is removed rather than left running
	# on 5432 holding memory nothing uses.
	if pg_lsclusters -h 2>/dev/null | grep -q "^$PG_VERSION *main "; then
		pg_dropcluster --stop "$PG_VERSION" main
	fi
}

# mem_mb prints total RAM in MiB. The tuning below is a share of it, because
# the numbers that mattered in testing were ratios: the standby needs its
# indexes in memory or replay falls behind and every commit waits for it.
# mem_mb is what this host may actually use: /proc/meminfo, unless a cgroup
# limit says less. Sizing a buffer pool from the machine's memory while running
# under a smaller limit is how a standby gets killed by the kernel halfway
# through a run — which is not a hypothetical.
mem_mb() {
	total=$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)
	for f in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes; do
		[ -r "$f" ] || continue
		lim=$(cat "$f" 2>/dev/null)
		case $lim in
			max | "" | *[!0-9]* ) continue ;;
		esac
		lim=$((lim / 1048576))
		# A limit at or above the machine's memory is no limit at all.
		[ "$lim" -gt 0 ] && [ "$lim" -lt "$total" ] && total=$lim
	done
	printf '%d' "$total"
}

# pg_tune writes the settings that took cold minting from 16k to 69k keys a
# second on the same hardware (see docs/ESTATE.md, "Why these settings").
#   $1 cluster name, $2 role: primary | standby
pg_tune() {
	cluster=$1 kind=$2
	total=$(mem_mb)
	# A quarter of RAM when the pair shares a host, a third when this host runs
	# one cluster of its own. What matters is that the standby's replay finds
	# its pages in memory: starve it and every commit on the primary waits for
	# a disk read on the standby.
	if [ "${PG_ONE_CLUSTER_PER_HOST:-no}" = yes ]; then
		buffers=$((total / 3))
	else
		buffers=$((total / 4))
	fi
	[ "$buffers" -lt 256 ] && buffers=256
	# Above ~32 GB of buffers, 4 KiB pages cost gigabytes of page tables and
	# the TLB misses show up as CPU. Huge pages are requested rather than
	# required, so a host that cannot reserve them still starts.
	if [ "$buffers" -gt 32768 ]; then
		pages=$(( (buffers + 2047) / 2 ))    # 2 MiB huge pages, plus headroom
		sysctl -q -w "vm.nr_hugepages=$pages" 2>/dev/null || true
		grep -q '^vm.nr_hugepages' /etc/sysctl.d/60-xogta-pg.conf 2>/dev/null ||
			printf 'vm.nr_hugepages = %s\n' "$pages" | put_file /etc/sysctl.d/60-xogta-pg.conf 0644
	fi
	cpus=$(nproc 2>/dev/null || echo 8)
	conf="${PG_ETC:-/etc/postgresql}/$PG_VERSION/$cluster/conf.d/10-xogta.conf"
	mkdir -p "$(dirname "$conf")"
	chmod 0755 "$(dirname "$conf")"
	{
		printf 'shared_buffers = %sMB\n' "$buffers"
		printf 'effective_cache_size = %sMB\n' "$((total / 2))"
		# Measured on 25 Sep (estate-lab/results-mint-20260925, "The dominant
		# cost is checkpoint-driven WAL amplification"): with max_wal_size
		# too small, checkpoints are forced by WAL volume rather than the
		# timer, full_page_writes re-emits every touched page after each,
		# and custody wrote ~100 GB of WAL for a 2.9 GB database while every
		# backend queued on WALInsert. 64GB / 30min / compression on made
		# checkpoints timer-driven: 6.2 GB of WAL per 10M, premint 38k ->
		# 75k mints/s, and the "vault size" decay gone. The CPU compression
		# costs was free on boxes 87-99% idle. A crash now replays up to
		# 64 GB of WAL, which is the price; budget the disk for it.
		printf 'max_wal_size = 64GB\n'
		printf 'min_wal_size = 2GB\n'
		printf 'checkpoint_timeout = 30min\n'
		printf 'checkpoint_completion_target = 0.9\n'
		printf 'wal_compression = lz4\n'
		printf 'huge_pages = try\n'
		# The vault services open a pool per process and the estate may hold
		# several source systems at once; 200 was the single-host number and
		# 500 the three-source one. Six sources size artio-keyringd's pool at 256
		# and custody's vaultsvc and tokenize at 256 each (512 on one
		# cluster), so 1000 leaves room for the exporter and an operator —
		# on 25 Sep two pools of 600 against 1200 locked the operator out.
		# A hot standby refuses to start with max_connections below its
		# primary's, so this one default serves both; override it per host
		# only in pairs.
		printf 'max_connections = %s\n' "${PG_MAX_CONNECTIONS:-1000}"
		# The same rule, so not this host's core count: with 4 cores on one
		# side and 12 on the other, the old primary could not rejoin after a
		# failover and the vault was left with no standby. A slot costs a few
		# hundred bytes; max_parallel_workers is what follows the cores.
		printf 'max_worker_processes = %s\n' "${PG_MAX_WORKER_PROCESSES:-256}"
		printf 'max_parallel_workers = %s\n' "$((cpus / 2))"
		printf 'max_parallel_maintenance_workers = 4\n'
		# An index build or a vacuum on tens of millions of rows should use the
		# machine rather than the default 64 MB.
		printf 'maintenance_work_mem = 2GB\n'
		printf 'work_mem = 64MB\n'
		# NVMe: a random read costs about what a sequential one does, and the
		# planner's 1990s default of 4.0 says otherwise.
		printf 'random_page_cost = 1.1\n'
		# The write-back and read-ahead settings are the standby's, and they
		# are what keeps replay off the disk. Harmless on a primary, which is
		# why both get them rather than the install having two shapes.
		printf 'bgwriter_lru_maxpages = 1000\n'
		printf 'bgwriter_delay = 10ms\n'
		printf 'bgwriter_lru_multiplier = 4\n'
		printf 'maintenance_io_concurrency = 128\n'
		printf 'effective_io_concurrency = 64\n'
		printf 'wal_decode_buffer_size = 16MB\n'
		printf 'wal_keep_size = 2GB\n'
		# What a slow run needs afterwards, when the box is gone: checkpoints,
		# lock waits, autovacuum, temp spills, and a timestamped prefix.
		printf 'logging_collector = on\n'
		printf "log_directory = 'log'\n"
		printf "log_filename = 'postgresql-%%Y%%m%%d.log'\n"
		printf '%s\n' "log_line_prefix = '%m [%p] %q%u@%d '"
		printf 'log_checkpoints = on\n'
		printf 'log_lock_waits = on\n'
		printf 'log_temp_files = 0\n'
		printf 'log_autovacuum_min_duration = 0\n'
		printf 'log_min_duration_statement = 5000\n'
		printf 'log_rotation_size = 0\n'
		printf 'track_io_timing = on\n'
		printf 'compute_query_id = on\n'
		# pg_stat_statements is how a run explains itself afterwards: which
		# statement took the time, how many calls, how much of it was I/O.
		printf "shared_preload_libraries = 'pg_stat_statements'\n"
		printf 'pg_stat_statements.max = 10000\n'
		printf 'pg_stat_statements.track = all\n'
		if [ "$kind" = primary ]; then
			printf 'wal_level = replica\n'
			printf 'max_wal_senders = 8\n'
			printf 'max_replication_slots = 8\n'
			# synchronous_standby_names is deliberately NOT set here. Setting
			# it before a standby exists makes the very next write — creating
			# the replication role — block forever waiting for a standby that
			# cannot attach until that role exists. pg_enable_sync turns it on
			# once the standby is actually streaming.
		else
			printf 'hot_standby = on\n'
		fi
	} | put_file "$conf" 0644 # read by the postgres user; no secret
}

# pg_create_primary <cluster> <port> <replication password> [standby cidr]
#
# A standby on another host is the deployment worth testing: it is what a real
# failover plan looks like, and it is the hop every synchronous commit waits
# for. The cidr says where that standby may connect from; without one the pair
# is local and only loopback is allowed.
pg_create_primary() {
	cluster=$1 port=$2 replpass=$3 standby_cidr=${4:-}
	if ! pg_lsclusters -h | awk '{print $1, $2}' | grep -q "^$PG_VERSION $cluster$"; then
		pg_createcluster "$PG_VERSION" "$cluster" -p "$port" >/dev/null
	fi
	pg_tune "$cluster" primary
	pg_tls_clear_stale "$cluster"
	# The pair talks over the loopback of this host: a vault's standby is on
	# the same machine as its primary in this estate, and nothing else may
	# reach the database at all.
	hba="/etc/postgresql/$PG_VERSION/$cluster/pg_hba.conf"
	grep -q 'xogta replication' "$hba" 2>/dev/null || {
		printf '# xogta replication\nhost replication replicator 127.0.0.1/32 scram-sha-256\n'
		[ -z "$standby_cidr" ] ||
			printf 'hostssl replication replicator %s scram-sha-256\n' "$standby_cidr"
	} | add_to_file "$hba"
	# A primary whose standby is elsewhere must answer on the private address.
	conf="/etc/postgresql/$PG_VERSION/$cluster/conf.d/10-xogta.conf"
	if [ -n "$standby_cidr" ] && ! grep -q '^listen_addresses' "$conf" 2>/dev/null; then
		printf "listen_addresses = 'localhost,%s'\n" "$THIS_BIND_IP" | add_to_file "$conf"
	fi
	pg_ctlcluster "$PG_VERSION" "$cluster" start >/dev/null 2>&1 ||
		pg_ctlcluster "$PG_VERSION" "$cluster" start ||
		{ tail -20 "/var/log/postgresql/postgresql-$PG_VERSION-$cluster.log" 2>/dev/null
		  fail "the $cluster cluster would not start"; }
	# Created if absent, and its password set every time. A cluster that
	# survives a re-run keeps the role from the previous one, whose password no
	# longer matches what the standby was given — which looks exactly like a
	# pg_hba problem and is not one. The password goes in on stdin, never as an
	# argument, because a psql command line is visible in ps.
	su postgres -c "psql -p $port -qtAc \"SELECT 1 FROM pg_roles WHERE rolname='replicator'\"" | grep -q 1 ||
		printf "CREATE ROLE replicator WITH REPLICATION LOGIN;\n" |
			su postgres -c "psql -p $port -q -v ON_ERROR_STOP=1" >/dev/null
	printf "ALTER ROLE replicator WITH REPLICATION LOGIN PASSWORD '%s';\n" "$replpass" |
		su postgres -c "psql -p $port -q -v ON_ERROR_STOP=1" >/dev/null
	su postgres -c "psql -p $port -qtAc \"SELECT 1 FROM pg_replication_slots WHERE slot_name='standby1'\"" | grep -q 1 ||
		su postgres -c "psql -p $port -qtAc \"SELECT pg_create_physical_replication_slot('standby1')\"" >/dev/null
}

# pg_data_of <cluster>: its data directory, by the name the disk has it under.
pg_data_of() { readlink -f "$(pg_lsclusters -h | awk -v v="$PG_VERSION" -v c="$1" '$1 == v && $2 == c { print $6 }')"; }

# pg_unfinished <cluster>: whether its directory is what a clone of ours left when it
# was cut short. pg_create_standby writes /etc/xogta/cloning-<cluster> before it makes
# one and removes it when the copy is whole. The mark alone is not enough, as a crash
# can leave it beside a finished copy that has since become the vault's primary: a copy
# that is whole has pg_control, which comes last, and one with a database of anybody's
# has a directory numbered 16384 or more.
pg_unfinished() {
	[ -e "/etc/xogta/cloning-$1" ] || return 1
	uf_data=$(pg_data_of "$1")
	[ -e "$uf_data/global/pg_control" ] || return 0
	for uf_db in "$uf_data"/base/*; do
		case ${uf_db##*/} in *[!0-9]* ) continue ;; esac
		[ "${uf_db##*/}" -lt 16384 ] || return 1
	done
}

# lsn <position>: a WAL position, 0/3000148, as text that sorts as it counts.
lsn() { printf '%08X%08X' "0x${1%/*}" "0x${1#*/}"; }

# pg_position <cluster> <data directory>: "<timeline> <received> <replayed>": the end
# of the last WAL it holds, and how far its data is. They are two questions, as a
# primary brought back from an older image writes its own WAL over what its standby has
# replayed: the first can then be behind the second, or be of the other history.
pg_position() {
	pp_bin=/usr/lib/postgresql/$PG_VERSION/bin
	pp_ctl=$(su postgres -c "$pp_bin/pg_controldata '$2'") || return 1
	pp_of() { printf '%s\n' "$pp_ctl" | sed -n "s/^$1: *//p"; }
	pp_tl=$(pp_of "Latest checkpoint's TimeLineID") pp_at=$(pp_of 'Latest checkpoint location') pp_did=0/0
	if [ "$(pp_of "Min recovery ending loc's timeline")" = "$pp_tl" ]; then pp_did=$(pp_of 'Minimum recovery ending location'); fi
	pp_up=$(su postgres -c "psql -p $(pg_lsclusters -h | awk -v v="$PG_VERSION" -v c="$1" '$1 == v && $2 == c { print $3 }') -Atqc 'SELECT pg_last_wal_replay_lsn()'" 2>/dev/null) || pp_up=""
	[ -z "$pp_up" ] || pp_did=$(later "$pp_did" "$pp_up")
	# WAL of a newer timeline than the checkpoint's begins where its history says.
	for pp_h in $(find "$2/pg_wal" -maxdepth 1 -name '*.history' 2>/dev/null | sort -r); do
		pp_t=$(printf '%d' "0x$(basename "$pp_h" .history)")
		[ "$pp_t" -gt "$pp_tl" ] || break
		pp_end=$(pg_wal_records "$2" "$pp_t" "$(awk '$1 ~ /^[0-9]+$/ { at = $2 } END { print at }' "$pp_h")" | tail -n 1)
		[ -z "$pp_end" ] || { echo "$pp_t $pp_end $pp_did"; return 0; }
	done
	pp_end=$(pg_wal_records "$2" "$pp_tl" "$pp_at" | tail -n 1)
	echo "$pp_tl $(later "$pp_at" "${pp_end:-0/0}") $pp_did"
}

# later <position> <position>: the further one.
later() { if [ "$(printf '%s\n%s\n' "$(lsn "$1")" "$(lsn "$2")" | sort | tail -n 1)" = "$(lsn "$1")" ]; then echo "$1"; else echo "$2"; fi; }

# pg_wal_records <data directory> <timeline> <position>: where each record from there
# on begins, and last where the WAL ends.
pg_wal_records() {
	su postgres -c "/usr/lib/postgresql/$PG_VERSION/bin/pg_waldump -p '$1/pg_wal' -t $2 -s $3" 2>&1 |
		sed -n -e 's/.*, lsn: \([0-9A-F]*\/[0-9A-F]*\), prev .*/\1/p' -e 's/^pg_waldump: error: .* at \([0-9A-F]*\/[0-9A-F]*\)\(:.*\)*$/\1/p'
}

# pg_wal_ends_at <data directory> <timeline> <position> any|last: whether a record of
# the WAL here ends at that position. With last, whether all of it does.
pg_wal_ends_at() {
	we_size=$(su postgres -c "/usr/lib/postgresql/$PG_VERSION/bin/pg_controldata '$1'" | sed -n 's/^Bytes per WAL segment: *//p')
	we_at=$((0x$(lsn "$3")))
	[ $((we_at % we_size)) -ne 0 ] || return 0 # the end of a segment that was full
	# At the start of a page a record begins after the page's header.
	we_ends=$(for we_o in 0 24 40; do
		printf '%016X\n' $((we_at + we_o))
		[ $((we_at % 8192)) -eq 0 ] || break
	done)
	pg_wal_records "$1" "$2" "$(printf '%X/%X' $((we_at / 4294967296)) $((we_at % 4294967296 / we_size * we_size)))" |
		awk -F/ '{ printf "%8s%8s\n", $1, substr($2, length($2) > 8 ? length($2) - 7 : 1) }' | tr ' ' 0 |
		if [ "$4" = last ]; then tail -n 1; else cat; fi | grep -qxF "$we_ends"
}

# pg_follows <cluster> <data directory> <timeline> <position> <host> <port> <passfile>:
# whether the standby here has the history of the primary there, which was at that
# position and on the same timeline. Being behind it does not say so: a primary brought
# back from an older image and used since is past its standby, with other rows.
#
# Postgres knows. A standby replays a record only if it goes on from the one before, so
# one that replays up to the primary's position follows it. One that has WAL and stays
# short of its end got that WAL from another history. One that is not connected, and has
# replayed all it has, is compared with the primary by its last segment of WAL.
# Otherwise it is no, with the reason in fo_why.
pg_follows() {
	fo_port=$(pg_lsclusters -h | awk -v v="$PG_VERSION" -v c="$1" '$1 == v && $2 == c { print $3 }')
	fo_ask() { su postgres -c "psql -p $fo_port -Atqc \"$1\"" 2>/dev/null; }
	if ! fo_ask 'SELECT 1' >/dev/null; then
		# Started, it would replay that other WAL over its rows.
		fo_why="the WAL it has is of another history than its rows"
		fo_did=$(pg_position "$1" "$2") && pg_wal_ends_at "$2" "$3" "${fo_did##* }" any || return 1
		fo_why="it is down and does not start, so it cannot show that it follows that primary"
		[ ! -f "/etc/postgresql/$PG_VERSION/$1/conf.d/20-xogta-tls.conf" ] || pg_tls_files "$1"
		pg_ctlcluster "$PG_VERSION" "$1" start >/dev/null 2>&1 || return 1
	fi
	# As long as it goes forward, and a minute more.
	fo_at="" fo_most=${PG_FOLLOW_TRIES:-30}; fo_left=$fo_most
	say "waiting for $1 to show that it follows $5:$6, by replaying to $4"
	while [ "$fo_left" -gt 0 ]; do
		fo_now=$(fo_ask 'SELECT pg_last_wal_replay_lsn()') || fo_now=""
		if [ -n "$fo_now" ] && [ "$(later "$fo_now" "$4")" = "$fo_now" ]; then return 0; fi
		[ "$fo_now" = "$fo_at" ] || { fo_at=$fo_now; fo_left=$fo_most; say "  $1 is at ${fo_at:-no position yet}"; }
		fo_left=$((fo_left - 1))
		sleep 2
	done
	[ -n "$fo_at" ] || return 1
	fo_why="its replay is paused"
	[ "$(fo_ask 'SELECT pg_is_wal_replay_paused()')" = f ] || return 1

	fo_size=$(su postgres -c "/usr/lib/postgresql/$PG_VERSION/bin/pg_controldata '$2'" | sed -n 's/^Bytes per WAL segment: *//p')
	fo_last=$((0x$(lsn "$fo_at") - 1)) # the last byte replayed
	fo_why="it has WAL that it does not replay, which is of another history than its rows"
	pg_wal_ends_at "$2" "$3" "$fo_at" last || return 1

	fo_name() { printf '%08X%08X%08X' "$1" "$(($2 / (4294967296 / fo_size)))" "$(($2 % (4294967296 / fo_size)))"; }
	fo_file=$(fo_name "$3" $((fo_last / fo_size)))
	fo_dir=$(mktemp -d)
	# pg_receivewal goes on after the last segment it finds, and ends when it has more
	# than it was asked for.
	truncate -s "$fo_size" "$fo_dir/$(fo_name "$3" $((fo_last / fo_size - 1)))"
	chown -R postgres "$fo_dir"
	say "$1 stays at $fo_at; comparing its last WAL with $5:$6"
	fo_tries=${PG_BASEBACKUP_TRIES:-60}
	while :; do
		su postgres -c "PGPASSFILE=$7 PGCONNECT_TIMEOUT=5 timeout 60 /usr/lib/postgresql/$PG_VERSION/bin/pg_receivewal -D $fo_dir -n --no-sync \
			-E $(printf '%X/%X' $((fo_last / 4294967296)) $((fo_last % 4294967296))) \
			-d 'host=$5 port=$6 user=replicator sslmode=verify-full sslrootcert=/etc/xogta/tls/ca.pem'" >"$fo_dir/err" 2>&1 && break
		# An install restarts the primary at this moment. WAL that is gone stays gone.
		fo_tries=$((fo_tries - 1))
		if [ "$fo_tries" -le 0 ] || grep -q 'already been removed' "$fo_dir/err"; then break; fi
		sleep 5
	done
	fo_got=$fo_dir/$fo_file
	[ -e "$fo_got" ] || fo_got=$fo_got.partial
	fo_ok=0
	if [ ! -e "$fo_got" ]; then
		fo_ok=1 fo_why="it is behind that primary, which no longer has the WAL that would show that it follows it"
	elif ! cmp -s -n $((fo_last % fo_size + 1)) "$fo_got" "$2/pg_wal/$fo_file"; then
		fo_ok=1 fo_why="the two have gone separate ways"
	fi
	rm -rf "$fo_dir"
	return "$fo_ok"
}

# pg_may_replace <cluster> <primary host> <primary port> <password>: ends the install
# unless the cluster here may be dropped for a copy of that primary. It may when the
# primary answers, is out of recovery, is the database this cluster is of, and has all
# that this one has. A cluster here that is not a standby is, after a failover, the
# vault's only primary, and is dropped only for promote and rejoin
# (PG_REPLACE_PRIMARY=yes), which have fenced it.
pg_may_replace() {
	mr_data=$(pg_data_of "$1")
	[ -d "$mr_data" ] || fail "$1 is listed on this host and its data directory is not there. It was not touched. Mount it, and run this again"
	if pg_unfinished "$1"; then return 0; fi
	[ -e "$mr_data/PG_VERSION" ] || fail "$1 on this host has an empty data directory. It was not touched: its disk may not be mounted. If it is of an install that broke off, drop it (pg_dropcluster $PG_VERSION $1), and run this again"
	if [ ! -e "$mr_data/standby.signal" ] && [ "${PG_REPLACE_PRIMARY:-no}" != yes ]; then
		fail "$1 on this host is a primary, not a standby: the vault failed over to it. It was not touched. Run estate.sh promote to fail back, and then install"
	fi
	mr_own=$(su postgres -c "/usr/lib/postgresql/$PG_VERSION/bin/pg_controldata '$mr_data'" | sed -n 's/^Database system identifier: *//p')
	# Its position first and the primary's after it, or a primary that goes on writing
	# would look as if it were behind.
	mr_at=$(pg_position "$1" "$mr_data") || mr_at=""
	mr_mine=${mr_at%% *} mr_did=${mr_at##* } mr_at=${mr_at#* }
	mr_at=${mr_at% *}
	[ -n "$mr_own" ] && [ -n "$mr_at" ] || fail "could not read which database $1 on this host is and how far it goes; it was not touched"
	mr_pass=$(mktemp)
	printf '%s:%s:replication:replicator:%s\n' "$2" "$3" "$4" >"$mr_pass"
	chmod 0600 "$mr_pass"; chown postgres "$mr_pass"
	mr_host=$2 mr_port=$3 mr_tries=${PG_BASEBACKUP_TRIES:-60}
	mr_ask() { # retried while it does not answer, as an install restarts it
		while :; do
			mr_rc=0
			su postgres -c "PGPASSFILE=$mr_pass PGCONNECT_TIMEOUT=5 psql -Atqc '$1' \"host=$mr_host port=$mr_port user=replicator dbname=replication replication=true sslmode=verify-full sslrootcert=/etc/xogta/tls/ca.pem\"" 2>"$mr_pass.err" || mr_rc=$?
			mr_tries=$((mr_tries - 1))
			[ "$mr_rc" = 2 ] && [ "$mr_tries" -gt 0 ] || return "$mr_rc"
			say "  waiting for $mr_host:$mr_port to answer ($(tail -n 1 "$mr_pass.err" | cut -c1-90))" >&2
			sleep 10
		done
	}
	mr_is=$(mr_ask IDENTIFY_SYSTEM) || {
		why=$(tail -n 1 "$mr_pass.err"); rm -f "$mr_pass" "$mr_pass.err"
		fail "$1 holds the vault's data and the primary at $2:$3 does not answer ($why); it was not touched. Bring that primary up, and run this again"
	}
	mr_recovering=$(mr_ask 'SHOW in_hot_standby') || mr_recovering=""
	mr_there=$(printf '%s' "$mr_is" | cut -d'|' -f1) mr_tl=$(printf '%s' "$mr_is" | cut -d'|' -f2) mr_lsn=$(printf '%s' "$mr_is" | cut -d'|' -f3)
	# Where the primary's history left the timeline this cluster is on.
	mr_fork=""
	[ "$mr_tl" = "$mr_mine" ] || mr_fork=$(mr_ask "TIMELINE_HISTORY $mr_tl" | sed 's/^[^|]*|//' | awk -v t="$mr_mine" '$1 == t { print $2 }')
	mr_err=$mr_pass.err; rm -f "$mr_err"
	mr_stop() { rm -f "$mr_pass"; fail "$1"; }
	[ "$mr_there" = "$mr_own" ] || mr_stop "$1 on this host is a copy of database $mr_own, and the primary at $2:$3 is another, $mr_there. It was not touched: it may be the only copy of the vault. If that host was replaced, see docs/ESTATE.md, \"Losing a vault host\""
	[ "$mr_recovering" = off ] || mr_stop "the database at $2:$3 is not a primary (in recovery: ${mr_recovering:-unknown}); $1 on this host was not touched"
	# On one timeline, it may not go further than the primary. On an older one, it left
	# it where the primary did; what a fenced primary wrote after that is what the
	# failover gave up, and promote and rejoin replace it.
	mr_end=$(later "$mr_at" "$mr_did") mr_ends=$mr_fork
	[ "$mr_tl" != "$mr_mine" ] || mr_ends=$mr_lsn
	if [ -z "$mr_ends" ] || [ "$(later "$mr_ends" "$mr_end")" != "$mr_ends" ]; then
		if [ -n "$mr_fork" ] && [ "${PG_REPLACE_PRIMARY:-no}" = yes ]; then rm -f "$mr_pass"; return 0; fi
		mr_stop "$1 on this host is ahead of the primary at $2:$3: timeline and position $mr_mine $mr_end here, $mr_tl $mr_lsn there. It was not touched: it may have rows that primary lacks, as when that host was brought back from an older image. Run estate.sh promote to make this one the primary"
	fi
	if [ "$mr_tl" = "$mr_mine" ] && ! pg_follows "$1" "$mr_data" "$mr_tl" "$mr_lsn" "$2" "$3" "$mr_pass"; then
		mr_stop "$1 on this host does not follow the primary at $2:$3: $fo_why. It was not touched. If that primary is the vault as it should be, drop this one and run this again: pg_dropcluster --stop $PG_VERSION $1. If its host was brought back from an older image, this one may have rows it lacks: run estate.sh promote to make this one the primary"
	fi
	rm -f "$mr_pass"
}

# holds_rows <cluster> <port> <database> <table>...: whether a table has a row, for
# an install about to make a key: it makes none for data that has one. No cluster,
# database or table is no data. A cluster that cannot be asked ends the install.
holds_rows() {
	hr_db=$3 hr_port=$2
	command -v pg_lsclusters >/dev/null 2>&1 && pg_lsclusters -h | awk '{print $2}' | grep -qx "$1" || return 1
	pg_lsclusters -h | awk '{print $1, $2}' | grep -q "^$PG_VERSION $1$" ||
		fail "$1 on this host is a cluster of another Postgres version than $PG_VERSION, so no key was made. Upgrade it, or set PG_VERSION"
	pg_ctlcluster "$PG_VERSION" "$1" start >/dev/null 2>&1 || true # it may be up
	hr_ask() {
		printf '%s' "$2" | su postgres -c "psql -p $hr_port -d $1 -qtA -v ON_ERROR_STOP=1" 2>/dev/null ||
			fail "the database $hr_db on port $hr_port could not be asked whether it holds data, so no key was made. Bring it up, and run this again"
	}
	hr_there=$(hr_ask postgres "SELECT count(*) FROM pg_database WHERE datname = '$hr_db'") || exit 1
	[ "$hr_there" != 0 ] || return 1
	shift 3
	for t in "$@"; do
		hr_there=$(hr_ask "$hr_db" "SELECT to_regclass('public.$t') IS NOT NULL") || exit 1
		[ "$hr_there" != f ] || continue
		hr_there=$(hr_ask "$hr_db" "SELECT EXISTS (SELECT 1 FROM $t)") || exit 1
		[ "$hr_there" = f ] || return 0
	done
	return 1
}

# pg_create_standby <cluster> <port> <primary host> <primary port> <password>
#
# Retries, because the primary is being installed at the same time and passes
# through three states before it is ready: not listening at all, listening with
# the distribution's default snakeoil certificate, and finally listening with
# the estate's. Only the third succeeds, and "certificate verify failed"
# against the second is a race rather than a misconfiguration — so this waits
# for it rather than failing the install.
pg_create_standby() {
	cluster=$1 port=$2 primary_host=$3 primary_port=$4 replpass=$5
	data="/var/lib/postgresql/$PG_VERSION/$cluster"
	if pg_lsclusters -h | awk '{print $1, $2}' | grep -q "^$PG_VERSION $cluster$"; then
		pg_may_replace "$cluster" "$primary_host" "$primary_port" "$replpass"
		pg_ctlcluster "$PG_VERSION" "$cluster" stop >/dev/null 2>&1 || true
		pg_dropcluster "$PG_VERSION" "$cluster"
	fi
	put_file "/etc/xogta/cloning-$cluster" 0644 </dev/null # until the copy is whole (pg_unfinished)
	pg_createcluster "$PG_VERSION" "$cluster" -p "$port" >/dev/null
	rm -rf "${data:?}/"*

	# The data directory moves to the fast disk while it is still empty, so the
	# base backup writes tens of gigabytes to NVMe rather than to the boot disk
	# and then having to be moved.
	pg_move_datadir "$cluster" "${PG_DATA_ROOT:-/srv/pg}"

	# The replication password goes to pg_basebackup in a passfile, written
	# by the shell's own printf: in PGPASSWORD on the su command line it was
	# readable by anyone listing processes for as long as the backup ran.
	passfile=$(mktemp)
	printf '%s:%s:replication:replicator:%s\n' "$primary_host" "$primary_port" "$replpass" >"$passfile"
	chmod 0600 "$passfile"
	chown postgres "$passfile"
	say "copying the database from $primary_host:$primary_port into $cluster; this takes as long as the database is large"
	tries=${PG_BASEBACKUP_TRIES:-60}
	while :; do
		if su postgres -c "PGPASSFILE=$passfile PGSSLMODE=verify-full PGSSLROOTCERT=/etc/xogta/tls/ca.pem \
			pg_basebackup -h $primary_host -p $primary_port -U replicator -D $data -R -S standby1 -X stream -c fast" \
			>/tmp/basebackup.err 2>&1; then
			break
		fi
		tries=$((tries - 1))
		if [ "$tries" -le 0 ]; then
			rm -f "$passfile"
			tail -3 /tmp/basebackup.err >&2
			fail "the base backup from $primary_host:$primary_port did not succeed"
		fi
		# Say what it is waiting on the first time and then every tenth try, so
		# a genuine failure is visible without a wall of identical lines.
		case $tries in
			59 | 50 | 40 | 30 | 20 | 10 )
				say "  waiting for $primary_host:$primary_port ($(tail -1 /tmp/basebackup.err | cut -c1-90))" ;;
		esac
		rm -rf "${data:?}/"*
		sleep 10
	done
	rm -f /tmp/basebackup.err "$passfile"

	pg_tune "$cluster" standby
	pg_tls_clear_stale "$cluster"
	# Appended by this shell, not through su -c, for the same reason: the
	# password must not be on a command line. -R wrote a primary_conninfo that
	# names the passfile just deleted; this later line overrides it.
	printf "primary_conninfo = 'host=%s port=%s user=replicator password=%s application_name=standby1 sslmode=verify-full sslrootcert=/etc/xogta/tls/ca.pem'\n" \
		"$primary_host" "$primary_port" "$replpass" | add_to_file "$data/postgresql.auto.conf"
	# All of it is on the disk before the mark goes.
	sync
	rm -f "/etc/xogta/cloning-$cluster"
	sync /etc/xogta
	pg_ctlcluster "$PG_VERSION" "$cluster" start >/dev/null
}

# pg_tls <cluster>: serve TLS from the estate's certificate.
#
# The vault reaches its database over TCP on this host's loopback, and the
# standby reaches it across the network; both carry wrapped keys and sealed
# card numbers. Without this the cluster keeps the distribution's self-signed
# certificate, the standby refuses it with "unknown ca", and the pair never
# forms — which is exactly what happened before this function existed.
# Postgres refuses to start when ssl_cert_file names a file that is not there,
# and the file it names lives in PGDATA while the configuration that names it
# lives in /etc/postgresql. Dropping a cluster takes the first and leaves the
# second, so the next run's fresh initdb meets a drop-in from the last run
# demanding a certificate that no longer exists:
#
#   FATAL: could not load server certificate file ".../server.crt"
#
# which stops the cluster before anything else in the install can run. The
# drop-in is only ever valid together with the certificates it points at, so
# when they are gone it goes too; pg_tls writes both back moments later.
pg_tls_clear_stale() {
	cluster=$1
	dir="/var/lib/postgresql/$PG_VERSION/$cluster"
	confd="/etc/postgresql/$PG_VERSION/$cluster/conf.d"
	changed=no

	conf="$confd/20-xogta-tls.conf"
	if [ -f "$conf" ] && [ ! -f "$dir/server.crt" ]; then
		rm -f "$conf"
		changed=yes
		say "  removed a TLS drop-in left by an earlier run (its certificates are gone)"
	elif [ -f "$conf" ]; then
		pg_tls_files "$cluster" # a copy that is empty or damaged keeps it from starting
	fi

	# The synchronous setting is the other piece of state that outlives its
	# cluster, and it is the more dangerous one. Bringing a pair up goes:
	# start asynchronous, give the primary its certificate, wait for the
	# standby to attach, and only then require synchronous commit. A
	# 30-xogta-sync.conf left by an earlier run names a standby that is not
	# there yet, so the very first write — CREATE ROLE replicator — waits for a
	# synchronous commit that can never happen, and the install hangs before it
	# can create the role the standby needs in order to attach. pg_enable_sync
	# writes this file back at the right moment.
	sync="$confd/30-xogta-sync.conf"
	if [ -f "$sync" ]; then
		rm -f "$sync"
		changed=yes
		say "  removed a synchronous-replication drop-in left by an earlier run"
	fi

	# A running cluster keeps the old values until it is told otherwise, so
	# deleting the file is not enough when the cluster survived the last run.
	if [ "$changed" = yes ] && pg_lsclusters -h 2>/dev/null |
		awk -v v="$PG_VERSION" -v c="$cluster" '$1==v && $2==c {print $4}' | grep -q online; then
		pg_ctlcluster "$PG_VERSION" "$cluster" reload >/dev/null 2>&1 || true
	fi
}

# copy_file <from> <to> <mode> <user:group>, unless the copy is the same already.
copy_file() {
	cmp -s "$1" "$2" || put_file "$2" "$3" "$4" <"$1"
	chown "$4" "$2"
	chmod "$3" "$2"
}

# pg_tls_files <cluster>: the estate's certificate and key where that cluster reads
# them, put again when they are not what they should be.
pg_tls_files() {
	tf_dir="/var/lib/postgresql/$PG_VERSION/$1"
	copy_file /etc/xogta/tls/host.key "$tf_dir/server.key" 0600 postgres:postgres
	copy_file /etc/xogta/tls/host.crt "$tf_dir/server.crt" 0644 postgres:postgres
	copy_file /etc/xogta/tls/ca.pem "$tf_dir/root.crt" 0644 postgres:postgres
}

# tls_for <directory> <user:group>: the same for a service, if it is on this host.
tls_for() {
	[ -d "$1" ] || return 0
	copy_file /etc/xogta/tls/host.key "$1/tls.key" 0640 "$2"
	copy_file /etc/xogta/tls/host.crt "$1/tls.crt" 0644 "$2"
	copy_file /etc/xogta/tls/ca.pem "$1/ca.pem" 0644 "$2"
}

pg_tls() {
	cluster=$1
	dir="/var/lib/postgresql/$PG_VERSION/$cluster"
	pg_tls_files "$cluster"
	conf="/etc/postgresql/$PG_VERSION/$cluster/conf.d/20-xogta-tls.conf"
	mkdir -p "$(dirname "$conf")"
	chmod 0755 "$(dirname "$conf")"
	{
		printf 'ssl = on\n'
		printf "ssl_cert_file = '%s/server.crt'\n" "$dir"
		printf "ssl_key_file = '%s/server.key'\n" "$dir"
		printf "ssl_ca_file = '%s/root.crt'\n" "$dir"
		printf 'ssl_min_protocol_version = TLSv1.2\n'
	} | put_file "$conf" 0644
	# Replication included: hostssl, so the standby's stream is encrypted and
	# verified rather than merely encrypted.
	hba="/etc/postgresql/$PG_VERSION/$cluster/pg_hba.conf"
	if ! grep -q 'xogta tls' "$hba" 2>/dev/null; then
		{
			printf '# xogta tls: encrypted only, from this host\n'
			printf 'hostssl all all 127.0.0.1/32 scram-sha-256\n'
		} | add_to_file "$hba"
	fi
}

# pg_app_role <port> <db> <role> <password>: the account a service connects as.
# Not postgres: a service that owns the cluster can drop it.
pg_app_role() {
	port=$1 db=$2 role=$3 pass=$4
	# The password goes in on stdin, never as an argument: a psql command line
	# is visible in ps to every account on the box.
	su postgres -c "psql -p $port -qtAc \"SELECT 1 FROM pg_roles WHERE rolname='$role'\"" | grep -q 1 ||
		printf "CREATE ROLE %s LOGIN;\n" "$role" |
			su postgres -c "psql -p $port -q -v ON_ERROR_STOP=1" >/dev/null
	# Set every run, like the replication role's. A role that survives a
	# re-install keeps the password from the previous one, and the services are
	# configured with the new one: the database then refuses its own
	# application with "password authentication failed", which looks like a
	# configuration error and is really a stale role.
	printf "ALTER ROLE %s LOGIN PASSWORD '%s';\n" "$role" "$pass" |
		su postgres -c "psql -p $port -q -v ON_ERROR_STOP=1" >/dev/null
	su postgres -c "psql -p $port -qtAc \"SELECT 1 FROM pg_database WHERE datname='$db'\"" | grep -q 1 ||
		su postgres -c "createdb -p $port -O $role $db"
	su postgres -c "psql -p $port -d $db -qc \"GRANT ALL ON SCHEMA public TO $role\"" >/dev/null
	# pg_stat_replication shows its columns as NULL to an unprivileged caller,
	# and both vaults read it to decide whether they may mint at all: without
	# this they see a standby with no sync_state and refuse to start. This is
	# the read-only monitoring role, not superuser.
	su postgres -c "psql -p $port -qc \"GRANT pg_read_all_stats TO $role\"" >/dev/null
}

# pg_wait_attached <port> [tries]: wait for the standby to be streaming at all,
# synchronously or not. This is the state the primary can reach on its own.
# Table privileges for an application role whose tables it does not own.
#
# GRANT ALL ON SCHEMA public lets a role create objects; it says nothing about
# objects that already exist. Artio Custody's schema is generated and applied as
# postgres, so every table belongs to postgres, and the service — connecting as
# tok_app — was refused by the first table it touched:
#
#   pgstore: reading watermark: ERROR: permission denied for table delta_watermark
#
# The default privileges line matters as much as the grants: partitions and
# tables created by postgres after this point would otherwise arrive
# unreadable, and the failure would come back at some later run.
pg_grant_app() {
	port=$1 db=$2 role=$3
	su postgres -c "psql -p $port -d $db -q -v ON_ERROR_STOP=1" >/dev/null <<SQL
GRANT USAGE ON SCHEMA public TO $role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO $role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO $role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO $role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO $role;
SQL
}

pg_wait_attached() {
	port=$1 tries=${2:-180}
	while [ "$tries" -gt 0 ]; do
		state=$(su postgres -c "psql -p $port -qtAc \"SELECT state FROM pg_stat_replication WHERE application_name='standby1'\"" 2>/dev/null || true)
		[ "$state" = streaming ] && return 0
		[ $((tries % 15)) -ne 5 ] || say "  still waiting for the standby to attach to port $port"
		tries=$((tries - 1))
		sleep 2
	done
	return 1
}

# pg_enable_sync <cluster> <port>: promote the attached standby to synchronous.
#
# Separate from cluster creation, and after it, because the order matters: a
# primary that demands a synchronous standby before one exists cannot complete
# the writes that let a standby exist.
pg_enable_sync() {
	cluster=$1 port=$2
	conf="/etc/postgresql/$PG_VERSION/$cluster/conf.d/30-xogta-sync.conf"
	printf "synchronous_standby_names = 'standby1'\n" | put_file "$conf" 0644
	su postgres -c "psql -p $port -qtAc 'SELECT pg_reload_conf()'" >/dev/null
}

# pg_wait_sync <primary port>: the pair is not up until the primary says the
# standby is synchronous. Every gate in both vaults depends on this being true.
pg_wait_sync() {
	port=$1 tries=${2:-120}
	while [ "$tries" -gt 0 ]; do
		state=$(su postgres -c "psql -p $port -qtAc \"SELECT sync_state FROM pg_stat_replication WHERE application_name='standby1'\"" 2>/dev/null || true)
		[ "$state" = sync ] && return 0
		[ $((tries % 30)) -ne 10 ] || say "  still waiting for the standby to be synchronous (it is ${state:-not attached})"
		tries=$((tries - 1))
		sleep 1
	done
	return 1
}

# pg_prewarm_all loads a database's tables and indexes into shared buffers,
# heaps first so the indexes are the ones that survive if they do not all fit.
# A cold vault reads every random page from disk instead, which is the
# difference between minting tens of thousands a second and hundreds.
pg_prewarm_all() {
	port=$1 db=$2
	su postgres -c "psql -p $port -d $db -qc 'CREATE EXTENSION IF NOT EXISTS pg_prewarm'" >/dev/null 2>&1 || return 0
	su postgres -c "psql -p $port -d $db -qtAc \"SELECT sum(pg_prewarm(relid)) FROM pg_stat_user_tables\"" >/dev/null 2>&1 || true
	su postgres -c "psql -p $port -d $db -qtAc \"SELECT sum(pg_prewarm(indexrelid)) FROM pg_stat_user_indexes\"" >/dev/null 2>&1 || true
}

# ----------------------------------------------------------------- metrics --
#
# Every service here already exposes Prometheus metrics on its admin listener,
# and until now nothing collected them. Two exporters fill the gaps the
# services cannot see: the machine itself, and Postgres.
#
# The admin listeners bind the private address rather than loopback, because a
# metric nobody can scrape is a metric nobody has. The firewall is what keeps
# that private.
metrics_node() {
	pkg_install prometheus-node-exporter
	mkdir -p /etc/systemd/system/prometheus-node-exporter.service.d
	put_file /etc/systemd/system/prometheus-node-exporter.service.d/10-bind.conf 0644 <<EOF
[Service]
Environment="ARGS=--web.listen-address=$THIS_BIND_IP:9100 --collector.processes"
EOF
	systemctl daemon-reload
	systemctl enable --now prometheus-node-exporter >/dev/null 2>&1 ||
		systemctl restart prometheus-node-exporter
	say "node exporter on $THIS_BIND_IP:9100"
}

# metrics_postgres <dsn>: the database's own view — commits, replication lag,
# buffers, checkpoints. The lag is the number that mattered most in testing.
metrics_postgres() {
	dsn=$1
	pkg_install prometheus-postgres-exporter
	write_secret_env /etc/xogta/postgres-exporter.env "DATA_SOURCE_NAME=$dsn"
	mkdir -p /etc/systemd/system/prometheus-postgres-exporter.service.d
	put_file /etc/systemd/system/prometheus-postgres-exporter.service.d/10-bind.conf 0644 <<EOF
[Service]
EnvironmentFile=/etc/xogta/postgres-exporter.env
Environment="ARGS=--web.listen-address=$THIS_BIND_IP:9187"
EOF
	systemctl daemon-reload
	systemctl enable --now prometheus-postgres-exporter >/dev/null 2>&1 ||
		systemctl restart prometheus-postgres-exporter
	say "postgres exporter on $THIS_BIND_IP:9187"
}

# metrics_server: Prometheus and Grafana on the control host. The scrape
# configuration is written by estate.sh from the inventory and delivered as
# /etc/xogta/prometheus.yml — a target list maintained apart from the estate it
# describes is a target list that goes stale.
metrics_server() {
	[ -r /etc/xogta/prometheus.yml ] || { warn "no /etc/xogta/prometheus.yml; skipping the metrics server"; return 0; }
	# Ubuntu dropped the prometheus package after 23.10, so the archive is
	# tried first and the upstream release is the fallback. Either way the
	# service is ours, with our flags: the packaged unit's are not the ones
	# that let a snapshot be carried home.
	if pkg_install prometheus 2>/dev/null && [ -x /usr/bin/prometheus ]; then
		prom_bin=/usr/bin/prometheus
	elif [ -x /usr/local/bin/prometheus ]; then
		prom_bin=/usr/local/bin/prometheus
	else
		# Pinned and checked like every other upstream download: the sha256s
		# are those of the release's sha256sums.txt. PROMETHEUS_VERSION
		# names another release, with PROMETHEUS_SHA256 for this host's
		# architecture.
		v=${PROMETHEUS_VERSION:-2.53.2}
		a=$(host_arch)
		if [ -n "${PROMETHEUS_VERSION:-}" ]; then
			[ -n "${PROMETHEUS_SHA256:-}" ] || fail "PROMETHEUS_VERSION is set: give PROMETHEUS_SHA256, the sha256 of prometheus-$v.linux-$a.tar.gz"
			want=$PROMETHEUS_SHA256
		else
			case $a in
				amd64 ) want=60c126740c9cf1206b1e72150dd17914f1c3309bb7dc78a31d4670197ed4fa69 ;;
				arm64 ) want=efe454571f621e755f6d8560e7666bd25e1b6a0c256eec8e01fec29cb0364c4c ;;
			esac
		fi
		fetch_pinned "https://github.com/prometheus/prometheus/releases/download/v$v/prometheus-$v.linux-$a.tar.gz" "$want" /tmp/prom.tgz ||
			{ warn "could not fetch prometheus; skipping the metrics server"; return 0; }
		tar xzf /tmp/prom.tgz -C /tmp
		install -m 0755 "/tmp/prometheus-$v.linux-$a/prometheus" /usr/local/bin/prometheus
		install -m 0755 "/tmp/prometheus-$v.linux-$a/promtool" /usr/local/bin/promtool
		rm -rf /tmp/prom.tgz "/tmp/prometheus-$v.linux-$a"
		prom_bin=/usr/local/bin/prometheus
		say "prometheus $v installed from upstream (not in this distribution's archive)"
	fi
	ensure_user prometheus
	install -d -o prometheus -g prometheus -m 0750 /var/lib/prometheus /etc/prometheus
	install -o prometheus -g prometheus -m 0644 /etc/xogta/prometheus.yml /etc/prometheus/prometheus.yml
	install_unit xogta-prometheus.service <<EOF
[Unit]
Description=xogtatech estate metrics
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=prometheus
Group=prometheus
ExecStart=$prom_bin --config.file=/etc/prometheus/prometheus.yml \
  --storage.tsdb.path=/var/lib/prometheus \
  --storage.tsdb.retention.time=30d \
  --web.listen-address=$THIS_BIND_IP:9090 \
  --web.enable-admin-api
Restart=on-failure
RestartSec=5s
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/var/lib/prometheus

[Install]
WantedBy=multi-user.target
EOF
	systemctl restart xogta-prometheus.service
	# The packaged one, if apt installed it, would fight ours for the port.
	systemctl disable --now prometheus >/dev/null 2>&1 || true
	# The admin API is what lets a snapshot be taken and carried home; these
	# boxes are returned at the end of the session and the series go with them
	# unless something copies them first.
	say "prometheus on $THIS_BIND_IP:9090"

	# Grafana is optional: the numbers are in Prometheus either way, and a
	# session that cannot install it should not fail for a dashboard.
	if [ ! -f /usr/share/keyrings/grafana.gpg ]; then
		curl -fsSL https://apt.grafana.com/gpg.key | gpg --dearmor -o /usr/share/keyrings/grafana.gpg 2>/dev/null || true
		printf 'deb [signed-by=/usr/share/keyrings/grafana.gpg] https://apt.grafana.com stable main\n' \
			>/etc/apt/sources.list.d/grafana.list
		APT_UPDATED=
	fi
	if pkg_install grafana 2>/dev/null; then
		mkdir -p /etc/grafana/provisioning/datasources
		cat >/etc/grafana/provisioning/datasources/xogta.yaml <<EOF
apiVersion: 1
datasources:
  - name: estate
    type: prometheus
    access: proxy
    url: http://$THIS_BIND_IP:9090
    isDefault: true
EOF
		sed -i "s/^;\?http_addr =.*/http_addr = $THIS_BIND_IP/" /etc/grafana/grafana.ini 2>/dev/null || true
		systemctl enable --now grafana-server >/dev/null 2>&1 || true
		say "grafana on $THIS_BIND_IP:3000 (admin/admin, change it)"
	else
		warn "grafana did not install; prometheus has the data regardless"
	fi
}

# ---------------------------------------------------------------- firewall --
#
# The docker networks that segmented the test environment do not exist here.
# What replaces them is: bind to the mesh, and refuse everything else.

# fw_apply <transport> <private cidr> [ssh port] [wg port]
#
# The docker networks that segmented the test environment do not exist here.
# What replaces them is: bind the private address, and drop everything else.
# Under wireguard the interface is the boundary; under vlan it is the subnet,
# because the interface also carries whatever else the provider puts on it.
fw_apply() {
	transport=$1 private_cidr=$2 ssh_port=${3:-22} wg_port=${4:-51820}
	pkg_install nftables
	if [ "$transport" = wireguard ]; then
		trusted="iifname \"${MESH_IF:-wg0}\" accept"
	else
		trusted="ip saddr $private_cidr accept"
	fi
	# A host that carries the control plane also carries k3s, whose pods reach
	# the API server and each other through cni0 and flannel.1: input from them
	# and forwarding through them must pass, or the cluster cannot start
	# (coredns, the volume provisioner and every chart wait on the API). It is
	# decided by the host's roles, not by whether k3s is installed yet, because
	# the standby role on the same host writes the firewall first.
	cluster_in="" cluster_fwd=""
	case ",${THIS_ROLE:-}," in
		*,orchestra,* )
			cluster_in='iifname { "cni0", "flannel.1" } accept'
			cluster_fwd='iifname { "cni0", "flannel.1" } accept
		oifname { "cni0", "flannel.1" } accept' ;;
	esac
	# Only this installer's own table is replaced. "flush ruleset" also wiped
	# the tables k3s keeps through iptables-nft (kube-proxy's service NAT,
	# flannel's masquerade), and so did restarting nftables.service, whose stop
	# flushes everything. The table is loaded with nft -f instead; the service
	# is only enabled, so it loads the same file at boot. "inet filter" is the
	# name an earlier installer used for this table, removed so its drop policy
	# does not outlive it.
	old_ours=no
	grep -q 'xogta estate installer' /etc/nftables.conf 2>/dev/null && old_ours=yes
	put_file /etc/nftables.conf 0755 <<EOF
#!/usr/sbin/nft -f
# Written by the xogta estate installer. The mesh is trusted; the public
# interface carries ssh and wireguard, and nothing else reaches a service.
table inet xogta
delete table inet xogta
table inet xogta {
	chain input {
		type filter hook input priority 0; policy drop;
		ct state established,related accept
		iif lo accept
		$trusted
		$cluster_in
		tcp dport $ssh_port accept
		udp dport $wg_port accept
		ip protocol icmp accept
		ip6 nexthdr ipv6-icmp accept
	}
	chain forward {
		type filter hook forward priority 0; policy drop;
		ct state established,related accept
		$cluster_fwd
	}
	chain output  { type filter hook output priority 0; policy accept; }
}
EOF
	chmod 0644 /etc/nftables.conf
	[ "$old_ours" = yes ] && nft list table inet filter >/dev/null 2>&1 &&
		nft delete table inet filter 2>/dev/null
	nft -f /etc/nftables.conf || fail "the firewall did not load (/etc/nftables.conf)"
	systemctl enable nftables >/dev/null 2>&1 || true
}

# units_ready: every xogta unit this host runs is where it should be, printing
# each that is not; false if any is not. rehearse-lxd.sh reboot asks it over
# ssh until a restarted host is back.
#
# Only units enabled by name are asked: a static unit (no [Install]) is started
# by something else, and xogta-seaweedfs-health.service is one, a Type=oneshot
# its timer runs every minute and is inactive between runs. The timer, which
# is enabled, is what is checked. A oneshot without RemainAfterExit is done
# when it has run, so inactive with Result=success after a run this boot is
# ready; a failed run, or none yet, is not. A unit skipped by its own condition (xogta-thp in a container) is not
# expected to run; ConditionResult is "no" too for a unit not yet started this
# boot, whose condition was never checked, so only a checked one (a condition
# timestamp) is skipped. xogta-vault-unseal waits for an operator under
# VAULT_UNSEAL=manual, so it is not asked.
units_ready() {
	_ur_ok=0
	for _ur_u in $(systemctl list-unit-files 'xogta-*.service' 'xogta-*.timer' --no-legend | awk '{ print $1 }'); do
		[ "$(systemctl is-enabled "$_ur_u")" = enabled ] || continue
		case $_ur_u in xogta-vault-unseal.service ) continue ;; esac
		[ "$(systemctl show -p ConditionResult --value "$_ur_u")" = no ] &&
			[ "$(systemctl show -p ConditionTimestampMonotonic --value "$_ur_u")" != 0 ] && continue
		_ur_state=$(systemctl is-active "$_ur_u") || true   # not active exits non-zero; the state is the answer
		[ "$_ur_state" = active ] && continue
		if [ "$_ur_state" = inactive ] &&
			[ "$(systemctl show -p Type --value "$_ur_u")" = oneshot ] &&
			[ "$(systemctl show -p RemainAfterExit --value "$_ur_u")" = no ] &&
			[ "$(systemctl show -p Result --value "$_ur_u")" = success ] &&
			[ "$(systemctl show -p ExecMainExitTimestampMonotonic --value "$_ur_u")" != 0 ]; then
			continue
		fi
		printf '  %s: %s\n' "$_ur_u" "$_ur_state"
		_ur_ok=1
	done
	return "$_ur_ok"
}

# until_ready <seconds> <command...>: run the command until it succeeds or the
# time is up, passing it a --timeout of at most 30 s. "kubectl wait" lists the
# pods once: when one of them is gone, which an upgrade's old pod is a moment
# later, it fails at once or waits for the gone pod until its own timeout. So
# it is asked often rather than given all the time there is.
until_ready() {
	_ur_end=$(($(date +%s) + $1)); shift
	while :; do
		_ur_left=$((_ur_end - $(date +%s)))
		[ "$_ur_left" -gt 0 ] || return 1
		[ "$_ur_left" -le 30 ] || _ur_left=30
		"$@" --timeout="${_ur_left}s" && return 0
		sleep "${UNTIL_READY_PAUSE:-3}"
	done
}

# bucket_ready <seaweed master> <bucket>: the bucket is there, made now or by an
# earlier install. "s3.bucket.create" fails for one that exists, so whether it
# is there is asked of the list, before and after. Through seaweed's own shell
# rather than an S3 client, so the install needs no second tool and no signed
# request. The store may still be starting, so it is asked a few times.
bucket_ready() {
	_br_said=""
	for _br_try in 1 2 3 4 5 last; do
		printf 's3.bucket.list\n' | timeout 60 weed shell -master "$1" 2>/dev/null |
			awk -v want="$2" '$1 == want { found = 1 } END { exit !found }' && return 0
		[ "$_br_try" != last ] || break
		[ "$_br_try" = 1 ] || sleep "${BUCKET_READY_PAUSE:-3}"
		_br_said=$(printf 's3.bucket.create -name %s\n' "$2" | timeout 60 weed shell -master "$1" 2>&1) || true
	done
	warn "$_br_said"
	return 1
}

# kube_secret <namespace> <name> [--type=<type>] <key> <value> [<key> <value> ...]
#
# Creates or replaces a Secret through k3s kubectl without a value on any
# command line: a process's argument list is readable by every user on the
# host (ps, /proc/<pid>/cmdline), and --from-literal and --docker-password put
# the value there. Each value is written, by the shell's own printf, to a 0600
# file in a 0700 directory that kubectl reads with --from-file; the manifest
# goes to kubectl apply on stdin.
#
# It runs in a subshell, so that its traps are its own: the directory is
# removed on every way out, a refused key, a failed write, kubectl failing, or
# a HUP, INT or TERM part way through. Every path is passed as one argument,
# so a TMPDIR with spaces in it works. A failure exits the subshell, so the
# function returns non-zero, which stops a caller under set -e.
kube_secret() (
	_ks_ns=$1 _ks_name=$2
	shift 2
	_ks_type=""
	case ${1:-} in --type=*) _ks_type=$1; shift ;; esac
	{ [ $# -ge 2 ] && [ $(($# % 2)) = 0 ]; } || fail "kube_secret $_ks_name: give <key> <value> pairs"
	_ks_dir=""
	trap '[ -z "$_ks_dir" ] || rm -rf -- "$_ks_dir"' EXIT
	trap 'exit 129' HUP
	trap 'exit 130' INT
	trap 'exit 143' TERM
	_ks_dir=$(mktemp -d "${TMPDIR:-/tmp}/artio-secret.XXXXXX") || fail "kube_secret $_ks_name: cannot make a temporary directory"
	chmod 0700 "$_ks_dir" || fail "kube_secret $_ks_name: cannot make $_ks_dir private"
	# Each pair is taken off the front of the arguments and its
	# --from-file=<key>=<path> put on the end, so that after the loop the
	# arguments are exactly kubectl's, each one word whatever the path holds.
	_ks_n=$(($# / 2)) _ks_i=0
	while [ "$_ks_i" -lt "$_ks_n" ]; do
		case $1 in
			"" | *[!A-Za-z0-9._-]* ) fail "kube_secret $_ks_name: key '$1' is not [A-Za-z0-9._-]" ;;
		esac
		_ks_i=$((_ks_i + 1))
		(umask 077; printf '%s' "$2" >"$_ks_dir/$_ks_i") || fail "kube_secret $_ks_name: cannot write the value of $1"
		_ks_key=$1
		shift 2
		set -- "$@" "--from-file=$_ks_key=$_ks_dir/$_ks_i"
	done
	k3s kubectl -n "$_ks_ns" create secret generic "$_ks_name" ${_ks_type:+"$_ks_type"} "$@" --dry-run=client -o yaml |
		k3s kubectl -n "$_ks_ns" apply -f - >/dev/null
)

# dockerconfigjson <registry> <username> <token>: a registry credential as
# kubernetes.io/dockerconfigjson holds it, built in the shell so neither value
# is an argument to a command (base64 reads its input on stdin). A value with a
# quote, a backslash or a control character (newline, tab, escape, DEL...) is
# refused, naming which of the three it is and never echoing it: JSON would
# need it escaped, and none belongs in a registry, username or token. Call it
# in an assignment, not inside another command's arguments, so that a refusal
# stops a caller under set -e.
dockerconfigjson() {
	for _dc_what in registry username password; do
		case $_dc_what in
			registry ) _dc_v=$1 ;;
			username ) _dc_v=$2 ;;
			password ) _dc_v=$3 ;;
		esac
		case $_dc_v in
			*[[:cntrl:]]* ) unset _dc_v; fail "dockerconfigjson: the $_dc_what contains a control character (refused; the value is not shown)" ;;
			*'"'* | *'\'* ) unset _dc_v; fail "dockerconfigjson: the $_dc_what contains a quote or a backslash (refused; the value is not shown)" ;;
		esac
	done
	unset _dc_v _dc_what
	_dc_auth=$(printf '%s:%s' "$2" "$3" | base64 | tr -d '\n')
	printf '{"auths":{"%s":{"username":"%s","password":"%s","auth":"%s"}}}' "$1" "$2" "$3" "$_dc_auth"
	unset _dc_auth
}
