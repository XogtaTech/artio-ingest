#!/bin/bash
# Which disks an install formats, on real block devices: only those that the inventory names
# for the host, and of those none with anything on it. "storage" in lib.sh.
#
#   sudo release/estate/test/disks-test.sh
#
# As root on Linux, outside a container; it installs lvm2, cryptsetup, mdadm and xfsprogs if
# they are missing. The disks are loop devices on files of its own, with names of their own
# in /dev/disk/by-id. It names no other to the installer, and removes what it made.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run it as root" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d /var/tmp/artio-disks.XXXXXX) M=$(mktemp -d /srv/artio-disks.XXXXXX) ID=/dev/disk/by-id/artio-test-$$
cp -p /etc/fstab "$T/fstab.was"; mkdir -p /etc/mdadm; touch /etc/mdadm/mdadm.conf; cp -p /etc/mdadm/mdadm.conf "$T/mdadm.was"
arrays=""
cleanup() {
	set +e
	grep " $M/" /proc/mounts | cut -d' ' -f2 | sort -r | while read -r m; do umount "$m"; done
	swapoff "$ID-swap" 2>/dev/null
	vgchange -qan artiotest >/dev/null 2>&1; dmsetup remove artiotest-held >/dev/null 2>&1
	for a in $arrays /sys/block/md*; do a=${a##*/}; find "/sys/block/$a/slaves" -mindepth 1 -printf '%f\n' 2>/dev/null | grep -qxf "$T/loops" && mdadm -q --stop "/dev/$a"; done
	cat "$T/fstab.was" >/etc/fstab; cat "$T/mdadm.was" >/etc/mdadm/mdadm.conf
	while read -r l; do losetup -d "/dev/$l"; done <"$T/loops" 2>/dev/null
	rm -f "${ID:?}"-*; rm -rf "${T:?}" "${M:?}"
}
trap cleanup EXIT
: >"$T/loops"
for p in lvm2:pvcreate cryptsetup-bin:cryptsetup mdadm:mdadm xfsprogs:mkfs.xfs; do
	command -v "${p#*:}" >/dev/null || { apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -yq "${p%:*}"; } >/dev/null 2>&1 || { echo "FAIL installing ${p%:*}"; exit 1; }
done
mkdir -p /dev/disk/by-id
disk() { # disk <name> [<MiB>]: an empty one
	truncate -s "${2:-1200}M" "$T/$1.img"
	l=$(losetup --show -Pf "$T/$1.img"); echo "${l#/dev/}" >>"$T/loops"; ln -s "$l" "$ID-$1"
}
dev() { readlink -f "$ID-$1"; }
sum() { sync; sha256sum "$T/$1.img" | cut -d' ' -f1; }
fails=0
good() { echo "ok   $1"; }
bad() { echo "FAIL $1"; sed 's/^/     /' "$T/out" | tail -n 12; fails=1; }
# prepare <directory> <mode> [<name=value>...]: storage_prepare as a role calls it.
prepare() {
	local to=$1 how=$2; shift 2
	env "$@" sh -euc '. "$1"; pkg_install() { :; }; storage_prepare "$2" "$3"' sh "${LIB:-$HERE/../lib.sh}" "$to" "$how" >"$T/out" 2>&1
}
names() { local o="" n; for n in "$@"; do o="$o,$ID-$n"; done; echo "DISKS=${o#,}"; }
n=0
refuses() { # refuses <what> <words> <disk> [in-use]: as it is, and nothing mounted; one in use may be written to
	n=$((n + 1)) was=$(sum "$3")
	if prepare "$M/r$n" single "$(names "$3")"; then bad "$1: it was taken"
	elif { [ -z "${4:-}" ] && [ "$(sum "$3")" != "$was" ]; } || mountpoint -q "$M/r$n"; then bad "$1: refused, and the disk is not as it was"
	elif ! grep -q "Nothing was formatted" "$T/out" || ! grep -q -- "$2" "$T/out"; then bad "$1: it does not say '$2'"
	else good "$1"; fi
}

disk empty; was=$(sum empty)
prepare "$M/none" stripe && [ "$(sum empty)" = "$was" ] && ! mountpoint -q "$M/none" && grep -q "stays on" "$T/out" && good "without DISKS nothing is formatted, and it says where the data goes" || bad "without DISKS"
raw() { head -c $((32 * 1024 * 1024)) /dev/urandom | dd of="$(dev "$1")" bs=1M seek="$2" conv=fsync status=none; }
disk raw; raw raw 0; refuses "raw data and no partition" "data on it, at byte 0" raw
disk tail; raw tail 1168; refuses "data at the very end alone" "data on it, at byte 122" tail
disk mid; head -c 1048576 /dev/urandom | dd of="$(dev mid)" bs=1M seek=600 conv=fsync status=none; refuses "1 MiB of raw data in the middle" "data on it, at byte 629" mid
disk parts; printf 'label: gpt\nstart=40960, size=1M\n' | sfdisk -q "$(dev parts)"; partprobe "$(dev parts)"; udevadm settle; refuses "a partition with raw bytes in it" "it has partitions" parts
disk luks; printf pass | cryptsetup -q luksFormat --key-file - "$(dev luks)"; refuses "a LUKS volume" "crypto_LUKS" luks
disk detached; truncate -s 16M "$T/header"; printf pass | cryptsetup -q luksFormat --key-file - --header "$T/header" "$(dev detached)"
printf pass | cryptsetup open --key-file - --header "$T/header" "$(dev detached)" artiotest-held; refuses "a LUKS volume that is open, with its header elsewhere" "in use by" detached
dd if=/dev/zero of=/dev/mapper/artiotest-held bs=1M count=32 conv=fsync status=none; cryptsetup close artiotest-held; refuses "and closed" "data on it, at byte" detached
disk pv; pvcreate -qq "$(dev pv)"; refuses "a member of LVM" "LVM2_member" pv
vgcreate -qq artiotest "$(dev pv)"; lvcreate -qq -Zn -Wn -l 10 -n held artiotest; refuses "and one with a volume" "in use by" pv
# / as findmnt can give it: on a volume, a part of a file system, and nothing that helps.
mkdir "$T/f"
while IFS='|' read -r what source words; do
	printf '#!/bin/sh\ncase "$*" in *"-M /" ) echo "%s" ;; *"-M /boot"* ) exit 1 ;; * ) exec /usr/bin/findmnt "$@" ;; esac\n' "$source" >"$T/f/findmnt"; chmod +x "$T/f/findmnt"
	env "PATH=$T/f:$PATH" sh -euc '. "$1"; disk_has "$2"' sh "$HERE/../lib.sh" "$ID-pv" >"$T/out" 2>&1 || true
	if grep -q "$words" "$T/out"; then good "$what"; else bad "$what: it does not say '$words'"; fi
done <<X
/ on a volume of that disk|/dev/mapper/artiotest-held|^/ of this host is on it
/ as btrfs and a bind mount show it|/dev/mapper/artiotest-held[/@/some/path]|^/ of this host is on it
/ on what is no device: refused|overlay|cannot be told which disks / of this host is on
X
disk md1; disk md2; mdadm -q --create /dev/md/artiotest --run --assume-clean --level=1 --metadata=1.0 --raid-devices=2 "$(dev md1)" "$(dev md2)" >/dev/null 2>&1; udevadm settle
refuses "a member of an array" "in use by" md1
mdadm -q --stop /dev/md/artiotest 2>/dev/null || mdadm -q --stop "$(readlink -f /dev/md/artiotest)"; refuses "a former one, with the array gone" "linux_raid_member" md2
disk xfs; mkfs.xfs -q "$(dev xfs)"; refuses "a file system" "xfs" xfs
mkdir "$M/m"; mount "$(dev xfs)" "$M/m"; refuses "a mounted one" "xfs at $M/m" xfs; umount "$M/m"
disk swap; mkswap -q "$(dev swap)" >/dev/null 2>&1; swapon "$ID-swap"; refuses "swap in use" "swap of this host is on it" swap in-use; grep -q "$(dev swap)" /proc/swaps && good "which is swap still" || bad "it is no swap any more"; swapoff "$ID-swap"
disk small 512; refuses "a disk of 512 MiB" "smaller than 1 GiB" small
root=$(lsblk -nsro NAME,TYPE "$(findmnt -nro SOURCE /)" | awk '$2 == "disk" { print $1; exit }')
ln -s "/dev/$root" "$ID-root"
# Asked, and never named to storage_prepare: if this were wrong, nothing would be lost.
sh -euc '. "$1"; disk_has "$2"' sh "$HERE/../lib.sh" "$ID-root" >"$T/out" 2>&1; grep -q "^/ of this host is on it" "$T/out" && good "the disk that / is on" || bad "the disk that / is on"
ln -s "$(dev parts)p1" "$ID-part"; was=$(sum parts); prepare "$M/p" single "DISKS=$ID-part" && bad "a partition was taken" || { [ "$(sum parts)" = "$was" ] && grep -q "no whole disk" "$T/out" && good "a partition by itself" || bad "a partition"; }
was=$(sum empty)
ln -s "$(dev empty)" "$ID-again"
for d in "$(dev empty)" "$ID-absent" "$ID-empty,$ID-empty" "$ID-empty,$ID-again" "$ID-empty,$ID-raw" "$ID-empt*" "/dev/disk/by-id/../../$(basename "$(dev empty)")" ","; do
	prepare "$M/w" stripe "DISKS=$d" && bad "taken: $d" || { [ "$(sum empty)" = "$was" ] && good "refused: DISKS=${d//$ID/ID}" || bad "refused, and the empty disk was written to: $d"; }
done
prepare "$M/w" single "$(names empty raw)" && bad "two disks for one" || good "two disks where one goes"
mkdir "$M/full"; echo x >"$M/full/file"; prepare "$M/full" single "$(names empty)" && bad "mounted over files" || { [ "$(sum empty)" = "$was" ] && grep -q "has files already" "$T/out" && good "nothing is mounted over files" || bad "files in the directory"; }
mkdir "$T/bin"; printf '#!/bin/sh\necho docker\n' >"$T/bin/systemd-detect-virt"; chmod +x "$T/bin/systemd-detect-virt"
prepare "$M/c" single "$(names empty)" "PATH=$T/bin:$PATH" && bad "from a container" || { [ "$(sum empty)" = "$was" ] && grep -q "this is a container" "$T/out" && good "nothing from inside a container" || bad "from a container"; }

# One disk by two paths: another device with the same number.
disk path2
stand_in() { # stand_in <command> <what it does first, or instead with exit>
	printf '#!/bin/sh\n%s\nexec %s "$@"\n' "$2" "$(command -v "$1")" >"$T/bin/$1"; chmod +x "$T/bin/$1"
}
rm "$T/bin/systemd-detect-virt"
stand_in lsblk "case \"\$*\" in *'-dnro WWN'* ) case \$3 in $(dev empty) | $(dev path2) ) echo 0x5000c500a1 ;; esac; exit ;; esac"
prepare "$M/w" single "$(names empty)" "PATH=$T/bin:$PATH" && bad "one of two paths to a disk" || { [ "$(sum empty)" = "$was" ] && grep -q "one disk with two paths" "$T/out" && good "one of two paths to a disk" || bad "two paths"; }
stand_in systemd-escape "exit 127"
prepare "$M/w" single "$(names empty)" "PATH=$T/bin:$PATH" && bad "without systemd-escape" || { [ "$(sum empty)" = "$was" ] && grep -q "it cannot be told whether" "$T/out" && good "a system without systemd-escape is told so" || bad "without systemd-escape"; }
rm "$T/bin/systemd-escape"
# A name that leads elsewhere once it was checked: moved when the disks are printed.
disk moved
stand_in lsblk "case \"\$*\" in *'-dno SIZE,MODEL'* ) ln -sfn $(dev raw) $ID-moved ;; esac"
was=$(sum moved) was2=$(sum raw)
prepare "$M/w" single "$(names moved)" "PATH=$T/bin:$PATH" && bad "a name that was moved" || { [ "$(sum moved)$(sum raw)" = "$was$was2" ] && grep -q "and is not now" "$T/out" && good "a name that leads to another disk after the check" || bad "a name that was moved"; }
rm "$T/bin/lsblk"; was=$(sum empty)

# What is free is used, and stays. The last line of fstab may lack its end.
printf 'tmpfs %s/other tmpfs noauto 0 0' "$M" >>/etc/fstab
prepare "$M/one" single "$(names empty)" && mountpoint -q "$M/one" && grep -q "^UUID=[^ ]* $M/one xfs " /etc/fstab && good "an empty disk that is named is used" || bad "an empty disk"
grep -qx "tmpfs $M/other tmpfs noauto 0 0" /etc/fstab && good "and the line that was last in fstab is whole" || bad "fstab: $(tail -n 2 /etc/fstab)"
grep -q "$ID-empty: 1.2G" "$T/out" && good "it says before which disk that is, and its size" || bad "it does not say which disk"
echo kept >"$M/one/file"; prepare "$M/one" single "$(names raw)" && grep -q "already a mount" "$T/out" && [ "$(cat "$M/one/file")" = kept ] && good "the next install leaves it, whatever DISKS says" || bad "the next install"
umount "$M/one"; prepare "$M/one" single && [ "$(cat "$M/one/file")" = kept ] && good "one that was not mounted is mounted again" || bad "mounting it again"
umount "$M/one"; sed -i "s# $M/one xfs# $M/one/ xfs#" /etc/fstab; systemctl daemon-reload
prepare "$M/one" single "$(names path2)" && [ "$(cat "$M/one/file")" = kept ] && good "also when fstab has it with a slash at its end" || bad "a slash at the end"
umount "$M/one"; sed -i "\\# $M/one/ xfs#d" /etc/fstab; systemctl daemon-reload; refuses "a new file system of an install that was cut short" "may be its new file system" empty
u=$(systemd-escape -p --suffix=mount "$M/one")
# It needs no disk here.
printf '[Unit]\nDefaultDependencies=no\n[Mount]\nWhat=tmpfs\nWhere=%s\nType=tmpfs\n' "$M/one" >"/run/systemd/system/$u"; systemctl daemon-reload; was=$(sum path2)
prepare "$M/one" single "$(names path2)" && mountpoint -q "$M/one" && [ "$(sum path2)" = "$was" ] && good "and with a mount unit in place of fstab" || bad "a mount unit"
umount "$M/one" || true; rm "/run/systemd/system/$u"; systemctl daemon-reload
printf 'UUID=%s %s xfs noatime 0 2\n' "$(blkid -s UUID -o value "$(dev empty)")" "$M/one" >>/etc/fstab; systemctl daemon-reload
losetup -d "$(dev empty)"; disk other; was=$(sum other)
prepare "$M/one" single "$(names other)" && bad "another disk was taken for the one that is missing" || { [ "$(sum other)" = "$was" ] && grep -q "no other disk was taken" "$T/out" && good "one that is missing: the install stops, and takes no other" || bad "a missing disk"; }
disk s1; disk s2
prepare "$M/two" stripe "$(names s1 s2)" && [ "$(lsblk -nro TYPE "$(findmnt -nro SOURCE "$M/two")" | head -n 1)" = raid0 ] && good "two are striped" || bad "a stripe"
arrays=$(findmnt -nro SOURCE "$M/two")
# Data further in, where neither end of the disks shows it, and the stripe would begin.
# On large disks: on small ones that is in the first 16 MiB. They are empty files of 300 GiB.
disk d1 307200; disk d2 307200; mdadm -q --create /dev/md/artiotest2 --level=0 --metadata=1.2 --raid-devices=2 "$(dev d1)" "$(dev d2)" </dev/null >/dev/null 2>&1; udevadm settle
off=$(mdadm --examine "$(dev d1)" | sed -n 's/.*Data Offset : \([0-9]*\) sectors/\1/p'); mdadm -q --stop /dev/md/artiotest2 2>/dev/null || mdadm -q --stop "$(readlink -f /dev/md/artiotest2)"; mdadm -q --zero-superblock "$(dev d1)" "$(dev d2)"
[ "$off" -gt 32768 ] || bad "the stripe begins at sector $off, in the first 16 MiB: this shows nothing"
# Between two of the places where the disk itself is looked at.
head -c 4096 /dev/urandom >"$T/piece"; dd if="$T/piece" of="$(dev d1)" bs=4096 seek=$((off / 8 + 48)) conv=fsync status=none
prepare "$M/deep" stripe "$(names d1 d2)" && bad "a stripe over data further in" || {
	dd if="$(dev d1)" bs=4096 skip=$((off / 8 + 48)) count=1 status=none | cmp -s - "$T/piece" && grep -q "where they would be the stripe" "$T/out" && ! grep -q "$(basename "$(dev d1)")" /proc/mdstat &&
		! mdadm --examine "$(dev d1)" >/dev/null 2>&1 && good "data further in, where the stripe would begin: refused, and the array taken apart" || bad "data further in"; }

# docs/ESTATE.md, "Disks": what to do before an install of 1.0.0.103, against its code.
steps=$(awk '$0 == "<!-- steps: before-1.0.0.103 -->" { on = 1; next } on && /^    / { print substr($0, 5); n = 1; next } on && n && !/^    / { exit }' "$HERE/../../../docs/ESTATE.md" | sed "s#/srv/#$M/srv/#g")
[ -n "$steps" ] || { bad "docs/ESTATE.md has no such steps"; exit 1; }
for t in mkfs.xfs mdadm; do printf '#!/bin/sh\necho "%s $*" >>"%s/formatted"\n' $t "$T" >"$T/bin/$t"; chmod +x "$T/bin/$t"; done
old() { rm -f "$T/formatted"; (PATH=$T/bin:$PATH; say() { :; }; warn() { :; }; pkg_install() { :; }; . "$HERE/storage-1.0.0.103.sh"; storage_prepare "$1" "$2") >"$T/out" 2>&1 || true; }
# It looks for NVMe devices by name: here for one of the loop devices.
sed -i.was "s#/dev/nvme?n1 /dev/nvme??n1#$(dev raw)#" "$HERE/storage-1.0.0.103.sh"
old "$M/srv/pg" single; [ -s "$T/formatted" ] && good "1.0.0.103 formats a disk with raw data" || bad "1.0.0.103 no longer shows the fault: this test shows nothing"
bash -euc "$steps"
for d in pg xogta target; do old "$M/srv/$d" stripe; [ ! -s "$T/formatted" ] && good "after the steps in docs/ESTATE.md it formats nothing for /srv/$d" || bad "1.0.0.103 formats in spite of the steps: $(cat "$T/formatted")"; done
mv "$HERE/storage-1.0.0.103.sh.was" "$HERE/storage-1.0.0.103.sh"
"$HERE/disks-inventory-test.sh" || fails=1
exit $fails
