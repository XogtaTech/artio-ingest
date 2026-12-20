#!/bin/sh
# Stand up the five-box mint estate from nothing.
#
#   sh bootstrap5.sh <src_pub>:<src_priv> <cuP>:<priv> <cuS>:<priv> <krP>:<priv> <krS>:<priv>
#
# Roles, in the order the arguments are given:
#   1 source          runs the extract; writes Parquet to its own disk
#   2 custody primary pg + hmacsvc + vaultsvc + tokenize + gateway
#   3 custody standby pg only — synchronous commit is what this session measures
#   4 keyring primary pg + keyvaultd
#   5 keyring standby pg only
#
# No target box: yesterday's control showed S3 and local disk are identical
# (208,333 vs 207,900 rows/s), so it buys nothing and costs a machine.
set -eu
[ $# -eq 5 ] || { sed -n '2,16p' "$0"; exit 2; }
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
DIST=${DIST:-<build>/dist-amd64}
KEYS=${KEYS:-<build>/mkeys}
KEY=${SSHKEY:-$HOME/.ssh/xogta_estate}
names="src cuP cuS krP krS"

i=1
for spec in "$@"; do
	eval "pub$i=${spec%%:*}"; eval "priv$i=${spec##*:}"
	i=$((i+1))
done
i=1
for n in $names; do
	eval "pub=\$pub$i"
	# shellcheck disable=SC2154 # measurement harness: pub and priv1..5 are assigned by eval from the arguments
	grep -q "^Host $n " "$HOME/.ssh/config" 2>/dev/null || printf '\nHost %s %s\n  HostName %s\n  User root\n  IdentityFile %s\n  IdentitiesOnly yes\n  StrictHostKeyChecking accept-new\n' "$n" "$pub" "$pub" "$KEY" >> "$HOME/.ssh/config"
	i=$((i+1))
done
echo "== ssh entries written: $names"

echo "== preparing hosts (docker, disks, ports) — in parallel"
for n in $names; do
	ssh "$n" 'set -e
		export DEBIAN_FRONTEND=noninteractive
		command -v curl >/dev/null 2>&1 && command -v mkfs.xfs >/dev/null 2>&1 || {
			apt-get update -qq >/dev/null 2>&1
			apt-get install -y -qq curl ca-certificates xfsprogs >/dev/null 2>&1
		}
		command -v docker >/dev/null 2>&1 || curl -fsSL https://get.docker.com | sh > /tmp/docker-install.log 2>&1

		# The biggest disk that is not the OS disk and is not mounted anywhere.
		# The mount check is the one that matters: this formats what it picks, and
		# a heuristic that is right four times out of five is not good enough when
		# the fifth destroys a disk.
		if ! mountpoint -q /srv; then
			# PKNAME is the parent disk of the root partition. Deriving it by
			# stripping a suffix with a regex gets nvme naming wrong, and getting it
			# wrong here means formatting the OS disk.
			rootpart=$(findmnt -no SOURCE /)
			root=$(lsblk -no PKNAME "$rootpart" 2>/dev/null | head -1)
			[ -n "$root" ] || root=$(basename "$rootpart")
			disk=""
			for d in $(lsblk -dno NAME,SIZE,TYPE | awk "\$3==\"disk\"" | sort -k2 -hr | awk "{print \$1}"); do
				[ "$d" = "$root" ] && continue
				[ -n "$(lsblk -no MOUNTPOINT /dev/$d | tr -d " \n")" ] && continue
				disk=$d; break
			done
			if [ -z "$disk" ]; then
				# These boxes ship as two NVMe mirrored into root, with no spare
				# drive. /srv then has to be a directory on the root filesystem.
				# That is a real measurement compromise, so it is opt-in: a run that
				# silently puts Postgres on the OS disk measures the wrong drive, and
				# that already cost us a night once.
				if [ "${ALLOW_ROOT_FS:-no}" = yes ]; then
					echo "$(hostname -s): no spare disk — /srv on the root filesystem ($(df -h / | awk "NR==2{print \$4}") free)"
				else
					echo "$(hostname -s): no unmounted non-OS disk; set ALLOW_ROOT_FS=yes to use the root filesystem"
					lsblk -o NAME,SIZE,TYPE,MOUNTPOINT
					exit 1
				fi
			else
				blkid /dev/$disk >/dev/null 2>&1 || mkfs.xfs -f -q /dev/$disk
				mkdir -p /srv
				grep -q "^/dev/$disk /srv " /etc/fstab || echo "/dev/$disk /srv xfs defaults,noatime 0 0" >> /etc/fstab
				mount /srv
			fi
		fi

		if grep -q resync /proc/mdstat 2>/dev/null; then
			echo "$(hostname -s): WARNING md resync in progress — $(sed -n "s/.*resync *= *\([0-9.]*%\).*/\1/p" /proc/mdstat | head -1) done; benchmarks before it finishes measure a degraded array"
		fi
		mkdir -p /srv/pg /srv/xogta /opt/xogta/keys /opt/xogta/dist /opt/xogta/solo
		# 21,536 connect failures in one run came from the stock ephemeral range.
		sysctl -w net.ipv4.ip_local_port_range="10240 65535" >/dev/null
		sysctl -w net.ipv4.tcp_tw_reuse=1 >/dev/null
		printf "%-6s %3s cores %6s RAM  /srv %s on %s\n" "$(hostname -s)" "$(nproc)" \
			"$(free -g | awk "/^Mem:/{print \$2\"G\"}")" \
			"$(df -h /srv | tail -1 | awk "{print \$2}")" "$(findmnt -no SOURCE /srv)"' &
done
wait

echo "== shipping binaries, keys and scripts"
for n in $names; do
	scp -q "$DIST"/* "$n:/opt/xogta/dist/"
	scp -q "$KEYS"/* "$n:/opt/xogta/keys/"
	scp -q "$HERE"/up-multi.sh "$HERE"/run-multi.sh "$HERE"/run-mint.sh "$HERE"/gen-mint.sh "$n:/opt/xogta/solo/"
	ssh "$n" 'chown 0:0 /opt/xogta/keys/hmac.key; chmod 0400 /opt/xogta/keys/hmac.key
		chown 10001:0 /opt/xogta/keys/dek.key /opt/xogta/keys/vault.cred /opt/xogta/keys/*.json 2>/dev/null || true
		chmod 0400 /opt/xogta/keys/dek.key /opt/xogta/keys/vault.cred /opt/xogta/keys/*.json
		chown 10002:0 /opt/xogta/keys/kek.key 2>/dev/null || true; chmod 0400 /opt/xogta/keys/kek.key
		chmod 0444 /opt/xogta/keys/source.cred /opt/xogta/keys/fpe.key
		cd /opt/xogta/dist && for r in custody keyring source; do docker build -q -f Dockerfile.$r -t "xogta-${r}:local" . >/dev/null; done' &
done
wait
echo "== images built on all five"

echo "== postgres primaries"
# shellcheck disable=SC2154 # measurement harness: pub and priv1..5 are assigned by eval from the arguments
ssh cuP "cd /opt/xogta/solo && sh up-multi.sh role-pg-primary custody-primary tokenization ${SHM:-64GB} $priv3" &
# shellcheck disable=SC2154 # measurement harness: pub and priv1..5 are assigned by eval from the arguments
ssh krP "cd /opt/xogta/solo && sh up-multi.sh role-pg-primary keyring-primary keyring ${SHM:-64GB} $priv5" &
wait
echo "== standbys (basebackup from the primaries)"
# shellcheck disable=SC2154 # measurement harness: pub and priv1..5 are assigned by eval from the arguments
ssh cuS "cd /opt/xogta/solo && SHM=${SHM:-64GB} sh up-multi.sh role-pg-standby custody-standby $priv2" &
# shellcheck disable=SC2154 # measurement harness: pub and priv1..5 are assigned by eval from the arguments
ssh krS "cd /opt/xogta/solo && SHM=${SHM:-64GB} sh up-multi.sh role-pg-standby keyring-standby $priv4" &
wait
echo "== enabling synchronous commit"
ssh cuP "cd /opt/xogta/solo && sh up-multi.sh role-enable-sync custody-primary"
ssh krP "cd /opt/xogta/solo && sh up-multi.sh role-enable-sync keyring-primary"

echo "== services"
ssh cuP "cd /opt/xogta/solo && PARTITIONS=${PARTITIONS:-64} sh up-multi.sh role-custody $priv2"
ssh krP "cd /opt/xogta/solo && sh up-multi.sh role-keyring $priv4"
echo "== verify"
ok=0; bad=0
for p in "$priv2:9464" "$priv2:9465" "$priv2:9466" "$priv4:18091"; do
	code=$(ssh src "curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://$p/ready" 2>/dev/null || echo 000)
	if [ "$code" = 200 ]; then echo "  $p ready 200"; ok=$((ok+1)); else echo "  $p ready $code"; bad=$((bad+1)); fi
done
for pair in "cuP:custody-primary" "krP:keyring-primary"; do
	h=${pair%%:*}; c=${pair##*:}
	st=$(ssh "$h" "docker exec $c psql -U postgres -qtAc \"SELECT state||' '||sync_state FROM pg_stat_replication\"" 2>/dev/null)
	case "$st" in *"streaming sync"*) echo "  $c: $st"; ok=$((ok+1)) ;; *) echo "  $c: ${st:-none}"; bad=$((bad+1)) ;; esac
done
echo ""
echo "  $ok healthy, $bad not"
# shellcheck disable=SC2154 # measurement harness: pub and priv1..5 are assigned by eval from the arguments
[ "$bad" -eq 0 ] && echo "estate up: custody=$priv2 keyring=$priv4 source=$priv1"
