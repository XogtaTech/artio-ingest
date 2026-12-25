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

# write_secret_env writes a root-only environment file for a systemd unit.
# Secrets reach a service through EnvironmentFile and never through a command
# line, because /proc/<pid>/cmdline is world-readable and `ps` is how a key
# ends up in a screenshot.
write_secret_env() {
	path=$1; shift
	# In a subshell: umask is a property of the shell, and setting it here
	# leaked into everything written afterwards — including postgresql.conf.d,
	# which Postgres then could not read, so the cluster refused to start with
	# a permission error three steps away from the cause.
	(
		umask 077
		mkdir -p "$(dirname "$path")"
		: >"$path"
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
			printf "%s='%s'\n" "$k" "$v" >>"$path"
		done
	)
	chmod 0600 "$path"
	chown root:root "$path"
}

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
		cat >/etc/systemd/system/docker.service.d/xogta-proxy.conf <<PROXY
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
	cat >"/etc/systemd/system/$name"
	chmod 0644 "/etc/systemd/system/$name"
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
	cat >/etc/sysctl.d/61-xogta-host.conf <<'EOF'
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
	cat >/etc/systemd/journald.conf.d/xogta.conf <<'EOF'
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
	cat >"/etc/systemd/system/$unit.service.d/10-numa.conf" <<EOF
[Service]
ExecStart=
ExecStart=/usr/bin/numactl --interleave=all /usr/bin/pg_ctlcluster --skip-systemctl-redirect $PG_VERSION-$cluster start
EOF
	systemctl daemon-reload
}

# ------------------------------------------------------------------ storage --
#
# These hosts can have a small boot disk and several large ones. Left alone, Postgres and a
# 228 GiB extract both land on the boot disk and the install fails hours later, out of
# space, in the middle of a run.
#
# Nothing here can know that a disk is free: a raw database device, a LUKS volume whose
# header is kept elsewhere or a disk that left an array can have data, and no partition and
# no signature. So a disk is formatted only when the inventory names it for that host:
#
#   DISKS=/dev/disk/by-id/<name>[,/dev/disk/by-id/<name>...]
#
# and only if it has nothing on it that can be seen (disk_has). Whoever names one with
# something on it has to wipe it themselves.

# looks_zero <device>: whether there are zeros alone in its first and last 16 MiB, in 64 KiB
# at each GiB, and in 64 KiB at 4,096 places evenly over it. What cannot be read is not. It
# prints where the first other byte or the error is.
looks_zero() {
	perl -e '
		use strict; use Fcntl;
		my $k = 65536; my $gib = 1 << 30; my $end = 1 << 24; my $zero = "\0" x $k;
		sysopen(my $d, $ARGV[0], O_RDONLY) or die "it cannot be opened: $!\n";
		my $size = sysseek($d, 0, 2) or die "its size cannot be told\n";
		$size >= 2 * $end or die "it is too small\n";
		my %at;
		for (my $o = 0; $o < $end; $o += $k) { $at{$o} = 1; $at{$size - $end + $o} = 1 }
		for (my $o = 0; $o + $k <= $size; $o += $gib) { $at{$o} = 1 }
		for my $i (0 .. 4095) { my $o = int($size / 4096) * $i; $o -= $o % 4096; $at{$o} = 1 if $o + $k <= $size }
		for my $o (sort { $a <=> $b } keys %at) {
			sysseek($d, $o, 0) or die "it cannot be read at $o: $!\n";
			my ($b, $got) = ("", 0);
			while ($got < $k) {
				my $n = sysread($d, $b, $k - $got, $got);
				die "it cannot be read at $o: $!\n" unless defined $n;
				die "it ends at $o\n" unless $n;
				$got += $n;
			}
			die "there is data on it, at byte $o\n" if $b ne $zero;
		}' "$1" 2>&1
}

# disk_has <device>: what speaks against formatting it, a line for each; nothing for a disk
# that is free. What cannot be read speaks against it.
disk_has() {
	dh=$(readlink -f "$1") dh_n=${dh##*/}
	[ -b "$dh" ] || { echo "there is no such disk"; return; }
	dh_type=$(lsblk -dnro TYPE "$dh" 2>/dev/null) || dh_type=unknown
	case $dh_type in
		disk | loop ) ;;
		* ) echo "it is no whole disk ($dh_type)"; return ;;
	esac
	# What this host runs on, down to the disks: through LVM, LUKS and arrays, and with
	# what btrfs and a bind mount put after the device taken off.
	for dh_m in / /boot /boot/efi swap; do
		case $dh_m in
			swap ) dh_s=$(awk 'NR > 1 && $1 ~ /^\/dev\// { print $1 }' /proc/swaps) || dh_s="?" ;;
			* ) dh_s=$(findmnt -nro SOURCE -M "$dh_m" 2>/dev/null) || { [ "$dh_m" = / ] || continue; dh_s="?"; } ;;
		esac
		printf '%s\n' "$dh_s" | sed 's/\[.*//' | sort -u | while read -r dh_x; do
			[ -n "$dh_x" ] || continue
			if [ -b "$dh_x" ] && dh_on=$(lsblk -nsro NAME "$dh_x" 2>/dev/null) && [ -n "$dh_on" ]; then
				! printf '%s\n' "$dh_on" | grep -qxF "$dh_n" || echo "$dh_m of this host is on it"
			else echo "it cannot be told which disks $dh_m of this host is on ($dh_x), and this may be one"; fi
		done
	done
	[ "$(cat "/sys/class/block/$dh_n/ro" 2>/dev/null)" = 0 ] || echo "it cannot be written to"
	dh_x=$(ls "/sys/class/block/$dh_n/holders" 2>/dev/null | paste -sd' ' -)
	[ -z "$dh_x" ] || echo "it is in use by $dh_x (an array, a volume or a multipath device)"
	dh_p=$(for dh_x in "/sys/class/block/$dh_n/"*/partition; do [ -e "$dh_x" ] && basename "$(dirname "$dh_x")"; done | xargs)
	[ -z "$dh_p" ] || echo "it has partitions: $dh_p"
	dh_x=$(lsblk -nro NAME,FSTYPE,MOUNTPOINT "$dh" 2>/dev/null) || echo "lsblk cannot read it"
	dh_x=$(printf '%s\n' "$dh_x" | awk '$2 != "" { print $2 (($3 != "") ? " at " $3 : "") }' | sort -u | paste -sd, -)
	[ -z "$dh_x" ] || echo "it holds $dh_x"
	# The disk itself, whatever lsblk says of its contents, which comes from udev and may be
	# nothing. blkid ends with 2 when there is nothing it knows.
	dh_x=0; blkid -p "$dh" >/dev/null 2>&1 || dh_x=$?
	[ "$dh_x" = 2 ] || echo "blkid finds something on it, or cannot read it"
	dh_x=$(wipefs --no-act --noheadings --output TYPE "$dh" 2>&1) || dh_x="something wipefs cannot read: $dh_x"
	[ -z "$dh_x" ] || echo "it has the signature of $(printf '%s\n' "$dh_x" | sort -u | paste -sd, -)"
	[ "$(blkid -p -s LABEL -o value "$dh" 2>/dev/null)" != artio-data ] || echo "its label is the one that an install gives. If one was cut short here, this may be its new file system: mount it and look, and if it is, put it into /etc/fstab yourself"
	dh_x=$(lsblk -bdnro SIZE "$dh" 2>/dev/null) || dh_x=0
	if [ "${dh_x:-0}" -lt 1073741824 ]; then echo "it is smaller than 1 GiB"
	else dh_x=$(looks_zero "$dh") || echo "${dh_x:-it could not be looked at}"; fi
}

# disk_id <device>: its WWN and its serial number, as "wwn|serial", each empty if it has none.
# A WWN is written in several ways, with what kind it is before it.
disk_id() {
	di_w=$(lsblk -dnro WWN "$1" 2>/dev/null) || di_w=""
	[ -n "$di_w" ] || di_w=$(cat "/sys/class/block/${1##*/}/wwid" "/sys/class/block/${1##*/}/device/wwid" 2>/dev/null | head -n 1)
	di_s=$(lsblk -dnro SERIAL "$1" 2>/dev/null) || di_s=""
	printf '%s|%s\n' "$(printf '%s' "$di_w" | tr 'A-F' 'a-f' | sed 's/^0x//; s/^[a-z0-9]*\.//' | xargs)" "$(printf '%s' "$di_s" | xargs)"
}
# same_disk <id> <id>: by the WWN where both have one, or else by the serial number, which
# the namespaces of one NVMe controller share.
same_disk() {
	sd_1=${1%%|*} sd_2=${2%%|*}
	if [ -n "$sd_1" ] && [ -n "$sd_2" ]; then [ "$sd_1" = "$sd_2" ]; else [ -n "${1#*|}" ] && [ "${1#*|}" = "${2#*|}" ]; fi
}

# disks_that_look_empty: by the names DISKS takes, with their size.
disks_that_look_empty() {
	de_seen=" "
	for de in /dev/disk/by-id/*; do
		[ -b "$de" ] || continue
		de_r=$(readlink -f "$de")
		case "$de_seen" in *" $de_r "* ) continue ;; esac
		[ "$(lsblk -dnro TYPE "$de_r" 2>/dev/null)" = disk ] && [ -z "$(disk_has "$de")" ] || continue
		de_seen="$de_seen$de_r "
		printf '%s %s\n' "$de" "$(lsblk -dnro SIZE "$de_r")"
	done
}

# storage_prepare <directory> [stripe]: the directory a role keeps its data in. Mounted
# already, it stays as it is. With DISKS for this host, those become its file system: one
# disk, or with "stripe" several as RAID 0, for data that is made again when it is lost.
storage_prepare() {
	mountpoint=$1 mode=${2:-single}
	if mountpoint -q "$mountpoint" 2>/dev/null; then
		chmod 0755 "$mountpoint"
		say "$mountpoint is already a mount: $(df -h "$mountpoint" | awk 'NR==2 {print $2 " on " $1}')"
		return 0
	fi
	# A disk that was there and is not now: another one in its place would be empty, and so
	# would the directory below it.
	if awk '$1 !~ /^#/ { p = $2; if (p != "/") sub(/\/+$/, "", p); print p }' /etc/fstab 2>/dev/null | grep -qxF "$mountpoint"; then
		mounted_again "/etc/fstab" mount "$mountpoint"
		return 0
	fi
	# What a container sees are the disks of the machine it runs on.
	sp_in=$(systemd-detect-virt -c 2>/dev/null) || true
	if [ "${sp_in:-unknown}" != none ]; then
		[ -z "${DISKS:-}" ] || fail "DISKS is set, and this is a container ($sp_in): the disks it sees are those of the machine it runs on. Nothing was formatted. Mount what it is to have at $mountpoint, and take DISKS out"
		mkdir -p "$mountpoint"; chmod 0755 "$mountpoint"
		say "$mountpoint stays on this container's own storage"
		return 0
	fi
	sp_unit=$(systemd-escape -p --suffix=mount "$mountpoint") || fail "systemd-escape does not work here, so it cannot be told whether $mountpoint has a mount unit. Nothing was formatted"
	if systemctl cat "$sp_unit" >/dev/null 2>&1; then
		mounted_again "the mount unit $sp_unit" systemctl start "$sp_unit"
		return 0
	fi
	if [ -z "${DISKS:-}" ]; then
		# The services below it run as their own users.
		mkdir -p "$mountpoint"; chmod 0755 "$mountpoint"
		warn "$mountpoint stays on $(findmnt -nro SOURCE -T "$mountpoint"), with $(df -hP "$mountpoint" | awk 'NR == 2 { print $4 }') free"
		sp_free=$(disks_that_look_empty)
		[ -z "$sp_free" ] || say "These disks look empty, which does not mean that nobody needs them:
$(printf '%s\n' "$sp_free" | sed 's/^/  /')
No disk is formatted unless you name it. To use one for $mountpoint, put DISKS=<its name above> on this host's line in the inventory, and then init, push and install (docs/ESTATE.md, \"Disks\")"
		return 0
	fi

	[ -z "$(ls -A "$mountpoint" 2>/dev/null)" ] ||
		fail "DISKS is set, and $mountpoint has files already, which a disk mounted there would hide. Nothing was formatted. Move them away first, or take DISKS out"
	pkg_install util-linux xfsprogs mdadm
	# The same names that estate.sh takes. This file can have been changed by hand.
	case $DISKS in *[!A-Za-z0-9._:+@/,-]* ) fail "DISKS has a character that no disk's name has. Nothing was formatted" ;; esac
	set -f
	# shellcheck disable=SC2046 # one name to a word
	set -- $(printf '%s' "$DISKS" | tr ',' ' ')
	set +f
	[ $# -gt 0 ] || fail "DISKS names no disk. Nothing was formatted"
	[ "$mode" = stripe ] || [ $# = 1 ] || fail "DISKS names $# disks, and $mountpoint takes one. Nothing was formatted"
	# Each name is followed once. What is checked is what is formatted.
	udevadm settle || warn "udev is still at work; a disk may not have its name yet"
	sp_bad="" sp_devs="" sp_pairs=""
	for sp_d in "$@"; do
		sp_r=""
		case $sp_d in
			/dev/disk/by-id/*/* | *-part[0-9] | *-part[0-9][0-9] | *-part[0-9][0-9][0-9] ) sp_has="it is not the name of a whole disk" ;;
			/dev/disk/by-id/?* )
				sp_r=$(readlink -f "$sp_d") || sp_r=""
				if [ -z "$sp_r" ] || [ ! -b "$sp_r" ]; then sp_has="there is no such disk"
				else sp_has=$(disk_has "$sp_r"; disk_twice "$sp_r"); fi
				case " $sp_devs " in *" $sp_r "* ) sp_has="it is named twice" ;; esac ;;
			* ) sp_has="it is not named as /dev/disk/by-id/..., and another name can be another disk after a restart" ;;
		esac
		if [ -z "$sp_has" ]; then sp_devs="$sp_devs $sp_r" sp_pairs="$sp_pairs $sp_d=$sp_r"
		else sp_bad="$sp_bad
  $sp_d: $(printf '%s\n' "$sp_has" | paste -sd';' - | sed 's/;/; /g')"; fi
	done
	[ -z "$sp_bad" ] || fail "DISKS names a disk that is not free. Nothing was formatted.$sp_bad
If nothing on it is needed any more, wipe it yourself and run this again. Look at its size and serial number first (lsblk -o NAME,SIZE,MODEL,SERIAL): what is wiped does not come back"
	say "to be formatted for $mountpoint, with nothing found on them:"
	for sp_p in $sp_pairs; do say "  ${sp_p%%=*}: $(lsblk -dno SIZE,MODEL,SERIAL "${sp_p#*=}" | xargs)"; done

	# shellcheck disable=SC2086 # one device to a word
	set -- $sp_devs
	sp_md=""
	names_hold
	if [ $# -gt 1 ]; then
		sp_n=0; while [ -e "/sys/block/md$sp_n" ]; do sp_n=$((sp_n + 1)); done
		target=/dev/md$sp_n sp_md=$target
		say "striping them into $target"
		# It asks when it sees something on a disk, and no answer is no.
		mdadm --create "$target" --level=0 --metadata=1.2 --raid-devices=$# "$@" </dev/null || fail "$target was not made (above); no file system was"
		udevadm settle || true
		# Its first block is not that of any disk.
		if ! sp_x=$(looks_zero "$target"); then
			undo_stripe "$@"
			fail "these disks are not empty where they would be the stripe ($sp_x). Nothing was formatted. Wipe them yourself if nobody needs what is there"
		fi
	else
		target=$1
	fi
	# Without force: it looks for itself, once more, and leaves a disk alone that has
	# something on it. -K: it does not tell the whole disk to forget what it has.
	mkfs.xfs -q -K -L artio-data "$target" >/dev/null || { [ -z "$sp_md" ] || undo_stripe "$@"; fail "no file system was made on $target (above)"; }
	uuid=$(blkid -s UUID -o value "$target")
	[ -n "$uuid" ] || fail "the new file system on $target has no id"
	[ -z "$sp_md" ] || mdadm --detail --brief "$target" >>/etc/mdadm/mdadm.conf
	mkdir -p "$mountpoint"
	# awk, as the last line may lack its end, and the new one would be a part of it.
	{ awk 1 /etc/fstab; printf 'UUID=%s %s xfs noatime,nodiratime 0 2\n' "$uuid" "$mountpoint"; } >/etc/fstab.new
	chmod 0644 /etc/fstab.new; sync /etc/fstab.new; mv -f /etc/fstab.new /etc/fstab; sync /etc
	systemctl daemon-reload || true
	mount "$mountpoint"
	chmod 0755 "$mountpoint"
	say "$mountpoint: $(df -h "$mountpoint" | awk 'NR==2 {print $2}') on $target, from $DISKS"
}
# mounted_again <where it is named> <command>...: what storage_prepare does for a directory
# that is to have a file system and has it not.
mounted_again() {
	ma=$1; shift
	mkdir -p "$mountpoint"
	"$@" || true
	mountpoint -q "$mountpoint" || fail "$mountpoint is in $ma, and its disk is not there or cannot be mounted. Nothing was installed, and no other disk was taken. Bring that disk back, and run this again"
	chmod 0755 "$mountpoint"
	say "$mountpoint was not mounted, and is again"
}
# names_hold: just before the first write: every name still leads to the disk that was checked.
names_hold() {
	for nh in $sp_pairs; do
		[ "$(readlink -f "${nh%%=*}")" = "${nh#*=}" ] || fail "${nh%%=*} was ${nh#*=} when it was checked, and is not now. Nothing was formatted. Run this again"
	done
}
# disk_twice <device>: whether another disk of this host is the same one, by a second path.
disk_twice() {
	dt_id=$(disk_id "$1")
	for dt in $(lsblk -dnpro NAME,TYPE | awk '$2 == "disk" || $2 == "loop" { print $1 }'); do
		[ "$dt" != "$1" ] && same_disk "$dt_id" "$(disk_id "$dt")" || continue
		echo "it has the same WWN or serial number ($dt_id) as $dt: that is one disk with two paths and no multipath device"
	done
}
# undo_stripe <disk>...: takes away the array that was just made, and what it wrote.
undo_stripe() {
	mdadm --stop "$target" && for us in "$@"; do mdadm --zero-superblock "$us"; done || warn "$target could not be taken apart; it has no file system"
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
	printf '# Written by the Artio estate installer: listen on the estate address before its interface is up.\nnet.ipv4.ip_nonlocal_bind = 1\n' \
		>"${SYSCTL_DIR:-/etc/sysctl.d}/.62-xogta-address.new" &&
		mv -f "${SYSCTL_DIR:-/etc/sysctl.d}/.62-xogta-address.new" "${SYSCTL_DIR:-/etc/sysctl.d}/62-xogta-address.conf" ||
		fail "could not write ${SYSCTL_DIR:-/etc/sysctl.d}/62-xogta-address.conf; is the disk full?"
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
	# In a subshell, as write_secret_env's: the umask must not outlive the key.
	# It did, and everything the role made afterwards was root-only.
	(
		umask 077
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
		} >"$conf"
	)
	chmod 0600 "$conf"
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
			printf 'vm.nr_hugepages = %s\n' "$pages" >/etc/sysctl.d/60-xogta-pg.conf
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
	} >"$conf"
	# Postgres reads this as the postgres user; it is configuration, not a
	# secret, and it must be readable.
	chmod 0644 "$conf"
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
		printf '# xogta replication\nhost replication replicator 127.0.0.1/32 scram-sha-256\n' >>"$hba"
		[ -n "$standby_cidr" ] &&
			printf 'hostssl replication replicator %s scram-sha-256\n' "$standby_cidr" >>"$hba"
	}
	# A primary whose standby is elsewhere must answer on the private address.
	conf="/etc/postgresql/$PG_VERSION/$cluster/conf.d/10-xogta.conf"
	if [ -n "$standby_cidr" ] && ! grep -q '^listen_addresses' "$conf" 2>/dev/null; then
		printf "listen_addresses = 'localhost,%s'\n" "$THIS_BIND_IP" >>"$conf"
		chmod 0644 "$conf"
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
		pg_ctlcluster "$PG_VERSION" "$cluster" stop >/dev/null 2>&1 || true
		pg_dropcluster "$PG_VERSION" "$cluster"
	fi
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
		"$primary_host" "$primary_port" "$replpass" >>"$data/postgresql.auto.conf"
	chown postgres:postgres "$data/postgresql.auto.conf"
	chmod 0600 "$data/postgresql.auto.conf"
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

pg_tls() {
	cluster=$1
	dir="/var/lib/postgresql/$PG_VERSION/$cluster"
	install -o postgres -g postgres -m 0600 /etc/xogta/tls/host.key "$dir/server.key"
	install -o postgres -g postgres -m 0644 /etc/xogta/tls/host.crt "$dir/server.crt"
	install -o postgres -g postgres -m 0644 /etc/xogta/tls/ca.pem "$dir/root.crt"
	conf="/etc/postgresql/$PG_VERSION/$cluster/conf.d/20-xogta-tls.conf"
	mkdir -p "$(dirname "$conf")"
	chmod 0755 "$(dirname "$conf")"
	{
		printf 'ssl = on\n'
		printf "ssl_cert_file = '%s/server.crt'\n" "$dir"
		printf "ssl_key_file = '%s/server.key'\n" "$dir"
		printf "ssl_ca_file = '%s/root.crt'\n" "$dir"
		printf 'ssl_min_protocol_version = TLSv1.2\n'
	} >"$conf"
	chmod 0644 "$conf"
	# Replication included: hostssl, so the standby's stream is encrypted and
	# verified rather than merely encrypted.
	hba="/etc/postgresql/$PG_VERSION/$cluster/pg_hba.conf"
	if ! grep -q 'xogta tls' "$hba" 2>/dev/null; then
		{
			printf '# xogta tls: encrypted only, from this host\n'
			printf 'hostssl all all 127.0.0.1/32 scram-sha-256\n'
		} >>"$hba"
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
	printf "synchronous_standby_names = 'standby1'\n" >"$conf"
	chmod 0644 "$conf"
	su postgres -c "psql -p $port -qtAc 'SELECT pg_reload_conf()'" >/dev/null
}

# pg_wait_sync <primary port>: the pair is not up until the primary says the
# standby is synchronous. Every gate in both vaults depends on this being true.
pg_wait_sync() {
	port=$1 tries=${2:-120}
	while [ "$tries" -gt 0 ]; do
		state=$(su postgres -c "psql -p $port -qtAc \"SELECT sync_state FROM pg_stat_replication WHERE application_name='standby1'\"" 2>/dev/null || true)
		[ "$state" = sync ] && return 0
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
	metrics_listen prometheus-node-exporter "--web.listen-address=$THIS_BIND_IP:9100 --collector.processes"
	say "node exporter on $THIS_BIND_IP:9100"
}

# metrics_listen <unit> <arguments> [environment file]: run a distribution's
# exporter with these arguments, and start it again on them. The packages read
# ARGS from /etc/default/<unit>, which holds ARGS="", and a file is read after
# Environment= and wins: the address went nowhere and both listened on every
# interface. So it is in a file as well, read after theirs. The address may not
# be there yet when the host starts; the packages give up after five quick
# tries, and this does not.
metrics_listen() {
	_ml_d=/etc/systemd/system/$1.service.d
	mkdir -p "$_ml_d" /etc/xogta
	printf "ARGS='%s'\n" "$2" >"/etc/xogta/$1.args"
	chmod 0644 "/etc/xogta/$1.args"
	{
		printf '[Unit]\nStartLimitIntervalSec=0\n[Service]\nRestartSec=5\n'
		[ -z "${3:-}" ] || printf 'EnvironmentFile=%s\n' "$3"
		printf 'EnvironmentFile=/etc/xogta/%s.args\n' "$1"
	} >"$_ml_d/10-bind.conf"
	systemctl daemon-reload
	systemctl enable "$1" >/dev/null 2>&1 || true
	systemctl restart "$1"
}

# metrics_postgres <dsn>: the database's own view — commits, replication lag,
# buffers, checkpoints. The lag is the number that mattered most in testing.
metrics_postgres() {
	dsn=$1
	pkg_install prometheus-postgres-exporter
	write_secret_env /etc/xogta/postgres-exporter.env "DATA_SOURCE_NAME=$dsn"
	metrics_listen prometheus-postgres-exporter "--web.listen-address=$THIS_BIND_IP:9187" /etc/xogta/postgres-exporter.env
	say "postgres exporter on $THIS_BIND_IP:9187"
}

# grafana_quiet: Grafana as packaged reports its usage to its makers once a day,
# asks grafana.com about updates every ten minutes, and downloads half a dozen
# plugins from there on its first start and keeps them up to date. An estate's
# control host does none of that. The Prometheus data source is in the package.
# The last two are asked for by the browser: the news feed and people's pictures.
grafana_quiet() {
	_gq_d=${GRAFANA_UNIT_DIR:-/etc/systemd/system/grafana-server.service.d}
	mkdir -p "$_gq_d"
	cat >"$_gq_d/10-xogta-quiet.conf" <<'EOF'
# Written by the Artio estate installer: nothing here calls Grafana's makers.
[Service]
Environment=GF_ANALYTICS_REPORTING_ENABLED=false
Environment=GF_ANALYTICS_CHECK_FOR_UPDATES=false
Environment=GF_ANALYTICS_CHECK_FOR_PLUGIN_UPDATES=false
Environment=GF_PLUGINS_PREINSTALL_DISABLED=true
Environment=GF_NEWS_NEWS_FEED_ENABLED=false
Environment=GF_SECURITY_DISABLE_GRAVATAR=true
EOF
	systemctl daemon-reload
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
		grafana_quiet
		systemctl enable grafana-server >/dev/null 2>&1 || true
		systemctl restart grafana-server >/dev/null 2>&1 || true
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
	cat >/etc/nftables.conf <<EOF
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

# store_internal_tls <directory> <user>: SeaweedFS's parts talk to each other
# over gRPC, and with this only a program holding this key pair can. S3's gRPC
# port listens where S3 does, on the estate address, and answered every host
# there; from this one, any user could make himself an S3 administrator. The CA
# is made here, signs one certificate and is thrown away: the estate's would
# not do, because every host of the estate has a certificate from it. "weed"
# reads the settings from /etc/seaweedfs, "weed shell" as root among them.
store_internal_tls() {
	_si_dir=$1
	if ! openssl verify -CAfile "$_si_dir/ca.crt" "$_si_dir/tls.crt" >/dev/null 2>&1; then
		install -d -o "$2" -g "$2" -m 0700 "$_si_dir"
		(
			umask 077
			cd "$_si_dir" || exit 1
			openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
				-subj "/CN=object store internal CA" -keyout ca.key -out ca.crt 2>/dev/null &&
				openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
					-subj "/CN=object store internal" -keyout tls.key -out tls.csr 2>/dev/null &&
				printf 'subjectAltName = IP:127.0.0.1, DNS:localhost\nextendedKeyUsage = serverAuth, clientAuth\n' >tls.ext &&
				openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 3650 \
					-extfile tls.ext -out tls.crt 2>/dev/null
			rm -f ca.key ca.srl tls.csr tls.ext
		)
		openssl verify -CAfile "$_si_dir/ca.crt" "$_si_dir/tls.crt" >/dev/null 2>&1 ||
			fail "could not make the object store's internal certificate"
		chown "$2:$2" "$_si_dir"/*
	fi
	mkdir -p "${SEAWEEDFS_CONF_DIR:-/etc/seaweedfs}"
	{
		printf '# Written by the Artio estate installer: only this host'"'"'s own parts may call each other.\n'
		printf '[grpc]\nca = "%s/ca.crt"\n' "$_si_dir"
		for _si_part in master volume filer s3 client; do
			printf '[grpc.%s]\ncert = "%s/tls.crt"\nkey = "%s/tls.key"\n' "$_si_part" "$_si_dir" "$_si_dir"
		done
	} >"${SEAWEEDFS_CONF_DIR:-/etc/seaweedfs}/security.toml"
	chmod 0644 "${SEAWEEDFS_CONF_DIR:-/etc/seaweedfs}/security.toml"
}

# store_fence <user> <file> [host that scrapes]: only root and the store's own
# user reach SeaweedFS's parts on this host. They ask nobody who he is, and one
# file written through the filer makes an S3 administrator, so on loopback they
# were open to every user of the target. SeaweedFS can sign requests to the
# filer and the volume server, but its master hands the signature to whoever
# asks it, so the kernel decides instead, by who owns the socket. The store's
# unit loads this before it starts and does not start without it. The metrics
# port serves Go's profiler too, so only the host that scrapes it gets there.
store_fence() {
	_sf_uid=$(id -u "$1") _sf_metrics=${4:+, $(id -u "${4:-root}")}
	cat >"$2" <<EOF
# Written by the Artio estate installer (store_fence in lib.sh).
table inet artio_store
delete table inet artio_store
table inet artio_store {
	chain local {
		type filter hook output priority 0; policy accept;
		oif lo tcp dport { $MASTER_PORT, $VOLUME_PORT, 8888, $((MASTER_PORT + 10000)), $((VOLUME_PORT + 10000)), 18888, $((S3_PORT + 10000)) } meta skuid != { 0, $_sf_uid } reject
		oif lo tcp dport $METRICS_PORT meta skuid != { 0, $_sf_uid$_sf_metrics } reject
		ip daddr 127.0.0.0/8 tcp dport $S3_PORT meta skuid != { 0, $_sf_uid } reject
	}
	chain estate {
		type filter hook input priority -5; policy accept;
		iif != lo ${3:+ip saddr != $3 }tcp dport $METRICS_PORT drop
	}
}
EOF
	chmod 0644 "$2"
	nft -f "$2" || fail "could not load $2; the object store must not run without it"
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
