#!/bin/sh
# storage_prepare as 1.0.0.103 has it, for disks-test.sh alone: it formats disks that are in use.
# shellcheck disable=all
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
		printf 'UUID=%s %s xfs noatime,nodiratime 0 2\n' "$uuid" "$mountpoint" >>/etc/fstab
	mount "$mountpoint"
	say "$mountpoint: $(df -h "$mountpoint" | awk 'NR==2 {print $2}') on $target"
}
