#!/bin/sh
# Rehearse the whole estate on one Linux box, in containers.
#
#   sh rehearse-lxd.sh up        make the containers and write an inventory
#   sh rehearse-lxd.sh install   run estate.sh push + install against them
#   sh rehearse-lxd.sh smoke     a 1M-row run through all three sources
#   sh rehearse-lxd.sh down      delete the containers
#
# Why this exists: the install path is systemd, apt, Postgres clusters,
# nftables and TLS between hosts, and none of that can be rehearsed on a
# laptop. Eight containers on one machine exercise the same scripts, the same
# certificates and the same cross-host replication — at volumes that fit in
# 32 GB — so the things that break, break here rather than in hour one of a
# leased session with a clock on it.
#
# What it does not rehearse: the hardware. Throughput numbers from this are
# meaningless; correctness and the install path are the point.
#
# Run it ON the Linux box (it uses the local LXD), with estate.sh and a built
# release beside it.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PROFILE=${LXD_PROFILE:-xogta}
NET=${LXD_NETWORK:-xogtabr0}
SUBNET=${LXD_SUBNET:-10.77.9}
IMAGE=${LXD_IMAGE:-ubuntu:24.04}
DIST=${ESTATE_DIST:-$HERE/../dist-estate}
INVENTORY=${INVENTORY:-./estate.inventory}

# name role extras — the same shape the real inventory has, so the rehearsal
# and the session differ in addresses and nothing else.
BOXES="kr:keyring:
kr-sb:standby,orchestra:STANDBY_OF=keyring
cu:custody:
cu-sb:standby:STANDBY_OF=custody
src1:source:SOURCE_KIND=ebcdic
src2:source:SOURCE_KIND=postgres
src3:source:SOURCE_KIND=kafka
tgt:target:"

say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

need_lxd() {
	command -v lxc >/dev/null 2>&1 || fail "lxd is not installed: snap install lxd && lxd init --auto"
	lxc info >/dev/null 2>&1 || fail "cannot talk to lxd; is your user in the lxd group?"
}

cmd_up() {
	need_lxd
	step "network"
	lxc network show "$NET" >/dev/null 2>&1 ||
		lxc network create "$NET" ipv4.address="$SUBNET.1/24" ipv4.nat=true ipv6.address=none >/dev/null

	step "profile"
	# Containers that run Postgres, lock memory, and (on the orchestra box) k3s
	# need more than the default profile allows.
	lxc profile show "$PROFILE" >/dev/null 2>&1 || lxc profile create "$PROFILE" >/dev/null
	cat <<EOF | lxc profile edit "$PROFILE"
name: $PROFILE
description: xogtatech estate rehearsal
config:
  limits.memory: ${LXD_MEMORY:-3GB}
  limits.cpu: ${LXD_CPU:-4}
  security.nesting: "true"
  security.syscalls.intercept.mknod: "true"
  security.syscalls.intercept.setxattr: "true"
  linux.kernel_modules: ip_tables,ip6_tables,nf_nat,overlay,br_netfilter
  raw.lxc: |-
    lxc.apparmor.profile=unconfined
    lxc.cgroup.devices.allow=a
    lxc.cap.drop=
devices:
  root:
    path: /
    pool: default
    size: ${LXD_DISK:-20GB}
    type: disk
  eth0:
    name: eth0
    network: $NET
    type: nic
EOF

	step "containers"
	# Recreated containers get new host keys, and ssh is right to refuse a
	# changed one. The real estate must never skip that check, so the
	# rehearsal forgets the old keys instead of weakening it.
	i=10
	: >"$INVENTORY.hosts"
	for spec in $BOXES; do
		name=${spec%%:*}; rest=${spec#*:}; role=${rest%%:*}; extras=${rest#*:}
		ip="$SUBNET.$i"
		if ! lxc info "$name" >/dev/null 2>&1; then
			lxc launch "$IMAGE" "$name" -p "$PROFILE" >/dev/null
			lxc network attach "$NET" "$name" eth0 eth0 >/dev/null 2>&1 || true
			lxc config device set "$name" eth0 ipv4.address "$ip" >/dev/null 2>&1 || true
			lxc restart "$name" >/dev/null
		fi
		ssh-keygen -q -f "$HOME/.ssh/known_hosts" -R "$ip" >/dev/null 2>&1 || true
		printf '%s %s %s %s %s\n' "$name" "$role" "$ip" "$ip" "$extras" >>"$INVENTORY.hosts"
		say "  $name ($role) $ip"
		i=$((i + 1))
	done

	step "ssh into the containers"
	# estate.sh drives hosts over ssh, so the rehearsal gives them ssh rather
	# than special-casing lxc exec — the point is to run the real path.
	[ -f "$HOME/.ssh/id_ed25519" ] || ssh-keygen -q -t ed25519 -N '' -f "$HOME/.ssh/id_ed25519"
	key=$(cat "$HOME/.ssh/id_ed25519.pub")
	for spec in $BOXES; do
		name=${spec%%:*}
		lxc exec "$name" -- sh -c "
			command -v sshd >/dev/null 2>&1 || (apt-get -qq update && DEBIAN_FRONTEND=noninteractive apt-get -qq install -y openssh-server >/dev/null)
			mkdir -p /root/.ssh && chmod 700 /root/.ssh
			grep -qF '$key' /root/.ssh/authorized_keys 2>/dev/null || echo '$key' >> /root/.ssh/authorized_keys
			chmod 600 /root/.ssh/authorized_keys
			systemctl enable --now ssh >/dev/null 2>&1 || systemctl enable --now sshd >/dev/null 2>&1
		" >/dev/null 2>&1 || say "  (ssh setup on $name needs a retry)"
	done

	step "inventory"
	{
		printf 'ESTATE_NAME=rehearsal\n'
		printf 'VERSION=%s\n' "${VERSION:-0.1.0-dev}"
		printf 'SSH_USER=root\n'
		printf 'TRANSPORT=vlan\n'
		printf 'PRIVATE_CIDR=%s.0/24\n' "$SUBNET"
		printf 'PARTITIONS=16\n'
		printf 'HOSTS="\n'
		cat "$INVENTORY.hosts"
		printf '"\n'
	} >"$INVENTORY"
	rm -f "$INVENTORY.hosts"
	say "wrote $INVENTORY"
	say ""
	say "next: sh $HERE/estate.sh init && sh $HERE/rehearse-lxd.sh install"
}

cmd_install() {
	[ -d "$DIST" ] || fail "no release at $DIST; build one with package-estate.sh"
	sh "$HERE/estate.sh" init
	sh "$HERE/estate.sh" push
	sh "$HERE/estate.sh" install
	sh "$HERE/estate.sh" status
}

cmd_smoke() {
	# Small enough to finish in minutes on one box, large enough that every
	# stage runs: seeding, minting, the five protections, the manifest, the
	# delivery to the object store.
	rows=${1:-1000000}
	cards=$((rows * 2 / 5)); customers=$((rows * 3 / 10))
	for h in src1 src2 src3; do
		step "$h: seed $rows"
		ssh -o StrictHostKeyChecking=accept-new "root@$(lxc list "$h" -c4 --format csv | awk '{print $1}')" \
			"sh /opt/xogta/source/current/role/run.sh seed $rows $cards $customers" || say "  seed failed on $h"
	done
	step "src1: premint"
	ssh "root@$(lxc list src1 -c4 --format csv | awk '{print $1}')" \
		"sh /opt/xogta/source/current/role/run.sh premint $rows $cards $customers" || say "  premint failed"
	for h in src1 src2 src3; do
		step "$h: job"
		ssh "root@$(lxc list "$h" -c4 --format csv | awk '{print $1}')" \
			"sh /opt/xogta/source/current/role/run.sh job smoke $rows && \
			 sh /opt/xogta/source/current/role/run.sh verify smoke" || say "  job failed on $h"
	done
	step "harvest"
	sh "$HERE/estate.sh" harvest
}

cmd_down() {
	need_lxd
	for spec in $BOXES; do
		name=${spec%%:*}
		lxc delete --force "$name" >/dev/null 2>&1 || true
	done
	say "containers deleted; the network and profile are left for the next run"
}

case ${1:-} in
	up )      shift; cmd_up "$@" ;;
	install ) shift; cmd_install "$@" ;;
	smoke )   shift; cmd_smoke "$@" ;;
	down )    shift; cmd_down "$@" ;;
	* ) sed -n '2,20p' "$0"; exit 2 ;;
esac
