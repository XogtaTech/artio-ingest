#!/bin/sh
# Rehearse the whole estate on one Linux box, in containers.
#
#   sh rehearse-lxd.sh up        make the containers and write an inventory
#   sh rehearse-lxd.sh install   run estate.sh push + install against them
#   sh rehearse-lxd.sh smoke     a 1M-row run through every source, into Iceberg,
#                                and a bounded sample of the first source's table
#                                (REVEAL_ROWS, default 1,000) read back to clear
#                                values under the reveal grant (REHEARSE_REVEAL=no
#                                skips that)
#   sh rehearse-lxd.sh reboot cu restart a container, prove its services return
#   sh rehearse-lxd.sh down      delete the containers
#   sh rehearse-lxd.sh purge     delete the containers, the network and the profile
#
# One box first: REHEARSE_BOXES replaces the eight-box set, in the same
# "name:roles:extras" shape (extras comma-separated), so a single container
# carrying several roles can be installed and proven before the rest:
#
#   REHEARSE_BOXES="one:keyring,custody,target,source:CUSTODY_PG_PORT=5442,CUSTODY_PG_STANDBY_PORT=5443"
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

HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
PROFILE=${LXD_PROFILE:-xogta}
NET=${LXD_NETWORK:-xogtabr0}
SUBNET=${LXD_SUBNET:-10.77.9}
# The estate's private network: a second interface on every container. See
# private_nic for why it is not simply the bridge.
PRIVATE_SUBNET=${LXD_PRIVATE_SUBNET:-10.77.10}
IMAGE=${LXD_IMAGE:-ubuntu:24.04}
# The same defaults estate.sh uses, exported so the two cannot disagree: the
# release and the inventory are found from where the rehearsal is run, which
# is where package-estate.sh's output was copied (or, in a checkout, the
# repository root, where package-estate.sh writes dist-estate by default).
DIST=${ESTATE_DIST:-./dist-estate}
INVENTORY=${INVENTORY:-./estate.inventory}
export ESTATE_DIST="$DIST" INVENTORY

# name role extras — the same shape the real inventory has, so the rehearsal
# and the session differ in addresses and nothing else.
DEFAULT_BOXES="kr:keyring:
kr-sb:standby,orchestra:STANDBY_OF=keyring
cu:custody:
cu-sb:standby:STANDBY_OF=custody
src1:source:SOURCE_KIND=ebcdic
src2:source:SOURCE_KIND=postgres
src3:source:SOURCE_KIND=kafka
tgt:target:"
BOXES=${REHEARSE_BOXES:-$DEFAULT_BOXES}

# REHEARSE_PROXY: auto (the default) starts rehearse-proxy.py when a container
# cannot reach the internet, yes always starts it, no never does.
PROXY=${REHEARSE_PROXY:-auto}
PROXY_PORT=${REHEARSE_PROXY_PORT:-3128}
PROXY_PID=./rehearse-proxy.pid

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
  # artio-keyringd and HashiCorp Vault lock their memory. Root in an
  # unprivileged container has no CAP_IPC_LOCK that the kernel honours, so the
  # rlimit is what lets them; LXD's default leaves it at 8 MB.
  limits.kernel.memlock: unlimited
  security.nesting: "true"
  security.syscalls.intercept.mknod: "true"
  security.syscalls.intercept.setxattr: "true"
  linux.kernel_modules: ip_tables,ip6_tables,nf_nat,overlay,br_netfilter
  raw.lxc: |-
    lxc.apparmor.profile=unconfined
    lxc.cgroup2.devices.allow=a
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
		name=${spec%%:*}; rest=${spec#*:}; role=${rest%%:*}; extras=$(printf '%s' "${rest#*:}" | tr ',' ' ')
		ip="$SUBNET.$i"
		if ! lxc info "$name" >/dev/null 2>&1; then
			lxc launch "$IMAGE" "$name" -p "$PROFILE" >/dev/null
			lxc network attach "$NET" "$name" eth0 eth0 >/dev/null 2>&1 || true
			lxc config device set "$name" eth0 ipv4.address "$ip" >/dev/null 2>&1 || true
			lxc restart "$name" >/dev/null
		fi
		private_nic "$name" "$PRIVATE_SUBNET.$i"
		ssh-keygen -q -f "$HOME/.ssh/known_hosts" -R "$ip" >/dev/null 2>&1 || true
		printf '%s %s %s %s %s\n' "$name" "$role" "$ip" "$PRIVATE_SUBNET.$i" "$extras" >>"$INVENTORY.hosts"
		say "  $name ($role) $ip, private $PRIVATE_SUBNET.$i"
		i=$((i + 1))
	done

	step "egress"
	egress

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
			# LXD gives a container a new cloud-init instance-id when its NICs
			# change, and cloud-init then makes new ssh host keys at the next
			# boot, which estate.sh rightly refuses. The image's first boot is
			# done; nothing here needs cloud-init again.
			touch /etc/cloud/cloud-init.disabled
		" >/dev/null 2>&1 || say "  (ssh setup on $name needs a retry)"
	done

	step "inventory"
	{
		printf 'ESTATE_NAME=rehearsal\n'
		printf 'VERSION=%s\n' "${VERSION:-$(cat "$DIST/latest.txt" 2>/dev/null || echo 0.1.0-dev)}"
		printf 'SSH_USER=root\n'
		printf 'TRANSPORT=vlan\n'
		printf 'PRIVATE_CIDR=%s.0/24\n' "$PRIVATE_SUBNET"
		printf 'PARTITIONS=16\n'
		# local or manual: how custody's Vault unseals after "reboot cu".
		printf 'VAULT_UNSEAL=%s\n' "${VAULT_UNSEAL:-local}"
		printf 'HOSTS="\n'
		cat "$INVENTORY.hosts"
		printf '"\n'
	} >"$INVENTORY"
	rm -f "$INVENTORY.hosts"
	say "wrote $INVENTORY"
	say ""
	say "next: sh $HERE/estate.sh init && sh $HERE/rehearse-lxd.sh install"
}

# private_nic <name> <address> gives a container its estate address on a
# macvlan interface over the bridge, as the real hosts have a private network
# beside the one ssh arrives on. It is not the bridge itself because on a host
# that runs Docker, Docker loads br_netfilter and sets FORWARD to DROP, and
# then even container-to-container traffic on the bridge is dropped: a standby
# never reaches its primary. Frames between macvlan interfaces on one parent
# are switched by the macvlan driver and never meet the host's firewall. They
# cannot reach the host either, so eth0 stays on the bridge for ssh and egress.
private_nic() {
	lxc config device show "$1" 2>/dev/null | grep -q '^eth1:' ||
		lxc config device add "$1" eth1 nic nictype=macvlan parent="$NET" name=eth1 >/dev/null
	lxc exec "$1" -- sh -c "
		cat >/etc/netplan/60-estate-private.yaml <<EOF
network:
  version: 2
  ethernets:
    eth1:
      addresses: [$2/24]
EOF
		chmod 600 /etc/netplan/60-estate-private.yaml
		netplan apply >/dev/null 2>&1
	" >/dev/null 2>&1
	for _ in $(seq 1 20); do
		lxc exec "$1" -- ip -4 -br addr show eth1 2>/dev/null | grep -q "$2/" && return 0
		sleep 1
	done
	fail "$1: eth1 never took $2"
}

# egress makes sure the containers can install packages. On a host that also
# runs Docker, Docker's FORWARD policy is DROP and bridged traffic never leaves
# the host; opening it is a root firewall change. A container talking to the
# bridge address is INPUT, not FORWARD, so a proxy there needs no root. The
# containers get it in /etc/environment (read by ssh sessions through PAM, so
# install.sh sees it) and in apt's configuration; the estate's own addresses
# are in no_proxy, so traffic between hosts never goes near it.
egress() {
	first=${BOXES%%:*}
	if [ "$PROXY" = auto ]; then
		if lxc exec "$first" -- timeout 8 bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' >/dev/null 2>&1; then
			say "  containers reach the internet directly"; return 0
		fi
		say "  no route out of the bridge (Docker's FORWARD policy?); using a proxy on $SUBNET.1:$PROXY_PORT"
	elif [ "$PROXY" != yes ]; then
		return 0
	fi
	if ! { [ -s "$PROXY_PID" ] && kill -0 "$(cat "$PROXY_PID")" 2>/dev/null; }; then
		command -v python3 >/dev/null 2>&1 || fail "the proxy needs python3 on this host"
		nohup python3 "$HERE/rehearse-proxy.py" "$SUBNET.1" "$PROXY_PORT" >./rehearse-proxy.log 2>&1 &
		echo $! >"$PROXY_PID"
		sleep 1
		kill -0 "$(cat "$PROXY_PID")" 2>/dev/null || fail "the proxy did not start; see ./rehearse-proxy.log"
	fi
	url="http://$SUBNET.1:$PROXY_PORT"
	noproxy="localhost,127.0.0.1,::1,$SUBNET.0/24,$PRIVATE_SUBNET.0/24,.rehearsal,.lxd"
	for spec in $BOXES; do
		name=${spec%%:*}
		lxc exec "$name" -- sh -c "
			sed -i '/^[A-Za-z_]*_proxy=/Id' /etc/environment
			printf '%s\n' http_proxy=$url https_proxy=$url HTTP_PROXY=$url HTTPS_PROXY=$url \
				no_proxy=$noproxy NO_PROXY=$noproxy >>/etc/environment
			printf 'Acquire::http::Proxy \"%s\";\nAcquire::https::Proxy \"%s\";\n' $url $url \
				>/etc/apt/apt.conf.d/90rehearse-proxy
		"
	done
}

stop_proxy() {
	if [ -s "$PROXY_PID" ]; then
		kill "$(cat "$PROXY_PID")" 2>/dev/null || true
		rm -f "$PROXY_PID"
		say "proxy stopped"
	fi
}

cmd_install() {
	[ -d "$DIST" ] || fail "no release at $DIST; build one with package-estate.sh"
	sh "$HERE/estate.sh" init
	sh "$HERE/estate.sh" push
	sh "$HERE/estate.sh" install
	sh "$HERE/estate.sh" status
	sh "$HERE/estate.sh" verify
}

# reboot <name>: restart a container the way a host loses power, and prove its
# services come back. On the custody host that is the unseal choice: with
# VAULT_UNSEAL=local the gateway answers again with nobody involved; with
# manual it must not until "estate.sh unseal" has been run, and then must.
cmd_reboot() {
	name=${1:?usage: rehearse-lxd.sh reboot <container>}
	ip=$(public_of "$name")
	unseal=$(sed -n 's/^VAULT_UNSEAL=//p' "$INVENTORY" | tail -1)
	unseal=${unseal:-local}
	step "$name: restart"
	# LXD refuses to start a container whose macvlan eth1 shares a parent with
	# its eth0 ("Instance DNS name conflict"), though it accepts the same NIC
	# hot-plugged into a running one, which is how cmd_up adds it. So eth1 is
	# taken out for the start and hot-plugged straight back, a few seconds
	# into boot. The services that bind the private address meanwhile fail
	# and are restarted by systemd (Restart=on-failure), as they would be on
	# a host whose network came up late.
	private=$(awk -v n="$name" '$1 == n { print $4 }' "$INVENTORY")
	lxc stop "$name" 2>/dev/null || true   # already stopped is fine
	lxc config device remove "$name" eth1 >/dev/null 2>&1 || true
	lxc start "$name"
	private_nic "$name" "$private"
	for _ in $(seq 1 60); do
		ssh -o ConnectTimeout=3 "root@$ip" true 2>/dev/null && break
		sleep 2
	done
	# ready: every enabled xogta unit active, the custody gateway ready, and
	# on an orchestra host what estate.sh status checks: every control-plane
	# pod Ready (or Completed) with none waiting, and the Master API answering
	# 200 on https /health/ready, verified against the estate CA. Its stunnel
	# unit comes back seconds after boot while k3s is still starting the pods,
	# so a unit check alone reported an orchestra host back ~70 s before its
	# API answered.
	ready() {
		ssh "root@$ip" '. /etc/xogta/estate.conf; ok=yes
			for p in $(systemctl list-unit-files "xogta-*.service" --no-legend | awk "{print \$1}"); do
				systemctl is-enabled -q "$p" || continue
				case $p in xogta-vault-unseal.service ) continue ;; esac
				# A unit skipped by its own condition (xogta-thp in a container).
				# ConditionResult is "no" too for a unit not yet started this
				# boot, whose condition was never checked: only a checked one
				# (a condition timestamp) is skipped.
				[ "$(systemctl show -p ConditionResult --value "$p")" = no ] &&
					[ "$(systemctl show -p ConditionTimestampMonotonic --value "$p")" != 0 ] && continue
				systemctl is-active -q "$p" || { echo "  $p: $(systemctl is-active "$p")"; ok=no; }
			done
			[ -e /etc/systemd/system/xogta-tok-gateway.service ] &&
				{ curl -fs -o /dev/null "http://$THIS_BIND_IP:9464/ready" || { echo "  gateway not ready"; ok=no; }; }
			if [ -e /etc/systemd/system/xogta-orchestra-api-tls.service ]; then
				pods=$(k3s kubectl -n "${ARTIO_ORCHESTRA_NS:-artio-orchestra}" get pods --no-headers 2>/dev/null || true)
				notready=$(printf "%s\n" "$pods" | awk "NF >= 3 { split(\$2, r, \"/\"); if (!((\$3 == \"Running\" && r[1] == r[2]) || \$3 == \"Completed\")) print \$1 }")
				if [ -z "$pods" ]; then echo "  orchestra: no pods yet"; ok=no
				elif [ -n "$notready" ]; then echo "  orchestra pods not ready:" $notready; ok=no; fi
				api=$(sed -n "s/^accept = //p" /etc/xogta/stunnel/artio-orchestra-api.conf)
				code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 --cacert /etc/xogta/tls/ca.pem "https://$api/health/ready" 2>/dev/null || true)
				[ "$code" = 200 ] || { echo "  orchestra api https://$api/health/ready: ${code:-no answer}"; ok=no; }
			fi
			[ $ok = yes ]'
	}
	waited=0
	until ready >/dev/null 2>&1; do
		waited=$((waited + 5))
		[ "$waited" -ge 180 ] && break
		sleep 5
	done
	if ssh "root@$ip" 'test -e /etc/systemd/system/xogta-tok-gateway.service' && [ "$unseal" = manual ]; then
		if ready >/dev/null 2>&1; then
			fail "$name: VAULT_UNSEAL=manual, but the custody services came back without an unseal"
		fi
		say "  sealed after the restart, services waiting, as VAULT_UNSEAL=manual should be"
		ONLY=$name sh "$HERE/estate.sh" unseal
		waited=0
		until ready >/dev/null 2>&1; do
			waited=$((waited + 5))
			[ "$waited" -ge 180 ] && { ready || true; fail "$name: services did not return after the unseal"; }
			sleep 5
		done
		say "  $name: every service back after the operator's unseal"
	else
		ready || fail "$name: services did not return within 3 minutes of the restart"
		say "  $name: every service back by itself (VAULT_UNSEAL=$unseal) after ${waited}s"
	fi
}

# public_of <name>: the address ssh reaches a container on, from the inventory.
# lxc list would print both interfaces' addresses.
public_of() { awk -v n="$1" '$1 == n { print $3 }' "$INVENTORY"; }

# sources_of: the source hosts in the inventory, in order, as "name kind".
sources_of() {
	awk '$2 ~ /(^|,)source(,|$)/ {
		k = "ebcdic"; for (i = 5; i <= NF; i++) if ($i ~ /^SOURCE_KIND=/) k = substr($i, 13)
		print $1, k }' "$INVENTORY"
}
# role_host <role>: the first host carrying it.
role_host() { awk -v r="$1" '{ n = split($2, a, ","); for (i = 1; i <= n; i++) if (a[i] == r) { print $1; exit } }' "$INVENTORY"; }

cmd_smoke() {
	# Small enough to finish in minutes on one box, large enough that every
	# stage runs: seeding, minting, the five protections, the manifest, the
	# delivery to the object store, and the commit to the target's Iceberg
	# catalog with the rows read back. Every source host in the inventory
	# runs, whatever it is called; the ebcdic ones premint first.
	rows=${1:-1000000}
	label=${2:-smoke}
	cards=$((rows * 2 / 5)); customers=$((rows * 3 / 10))
	srcs=$(sources_of)
	[ -n "$srcs" ] || fail "no source hosts in $INVENTORY"
	tgt=$(role_host target)
	failed=""
	printf '%s\n' "$srcs" | while read -r h kind; do
		step "$h ($kind): seed $rows"
		ssh -o StrictHostKeyChecking=accept-new "root@$(public_of "$h")" \
			"sh /opt/xogta/source/current/role/run.sh seed $rows $cards $customers" </dev/null ||
			say "  seed failed on $h"
		if [ "$kind" = ebcdic ]; then
			step "$h: premint"
			ssh "root@$(public_of "$h")" \
				"sh /opt/xogta/source/current/role/run.sh premint $rows $cards $customers" </dev/null ||
				say "  premint failed on $h"
		fi
	done
	for h in $(printf '%s\n' "$srcs" | awk '{print $1}'); do
		step "$h: job $label"
		if ! ssh "root@$(public_of "$h")" \
			"sh /opt/xogta/source/current/role/run.sh job $label $rows && \
			 sh /opt/xogta/source/current/role/run.sh verify $label" </dev/null; then
			say "  job failed on $h"; failed="$failed $h"; continue
		fi
		[ -n "$tgt" ] || continue
		step "$tgt: commit $h's $label to Iceberg and read it back"
		t=$(printf '%s' "$h" | tr -c 'A-Za-z0-9_\n' _)
		ssh "root@$(public_of "$h")" "cat /srv/xogta/results/$label/manifest.json" </dev/null |
			ssh "root@$(public_of "$tgt")" "mkdir -p /srv/xogta/loads && cat >/srv/xogta/loads/$h-$label.json" &&
		ssh "root@$(public_of "$tgt")" \
			"sh /opt/xogta/target/current/role/load.sh /srv/xogta/loads/$h-$label.json bench.${label}_$t" </dev/null ||
			{ say "  load failed for $h"; failed="$failed $h"; }
	done
	# The reverse path: the first source's table read back on the target,
	# card numbers through Custody and the sealed column through Keyring,
	# under the estate's grant, and matched to the vaults' audit. A sample
	# of REVEAL_ROWS rows (reveal.sh, default 1,000), not the table: a clear
	# reveal stays under the grant's bulk_above (10,000 a window by default),
	# and the table's 400k cards would be refused `bulk`, as designed.
	first=$(printf '%s\n' "$srcs" | awk 'NR == 1 {print $1}')
	if [ -n "$tgt" ] && [ "${REHEARSE_REVEAL:-yes}" != no ]; then
		step "$tgt: reveal $first's $label"
		t=$(printf '%s' "$first" | tr -c 'A-Za-z0-9_\n' _)
		sh "$HERE/estate.sh" reveal "$tgt" "bench.${label}_$t" "$label-reveal" both ||
			{ say "  reveal failed"; failed="$failed reveal"; }
	fi
	step "harvest"
	sh "$HERE/estate.sh" harvest
	[ -z "$failed" ] || fail "smoke failed on:$failed"
}

cmd_down() {
	need_lxd
	for spec in $BOXES; do
		name=${spec%%:*}
		lxc delete --force "$name" >/dev/null 2>&1 || true
	done
	say "containers deleted; the network and profile are left for the next run"
}

cmd_purge() {
	cmd_down
	stop_proxy
	lxc profile delete "$PROFILE" >/dev/null 2>&1 || true
	lxc network delete "$NET" >/dev/null 2>&1 || true
	say "profile $PROFILE and network $NET deleted"
}

case ${1:-} in
	up )      shift; cmd_up "$@" ;;
	install ) shift; cmd_install "$@" ;;
	smoke )   shift; cmd_smoke "$@" ;;
	reboot )  shift; cmd_reboot "$@" ;;
	down )    shift; cmd_down "$@" ;;
	purge )   shift; cmd_purge "$@" ;;
	* ) sed -n '2,29p' "$0"; exit 2 ;;
esac
