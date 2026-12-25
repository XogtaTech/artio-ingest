#!/bin/sh
# Which disks an install may format: storage_prepare in lib.sh. One with anything on it is
# never touched, and no disk is from inside a container.
#
#   release/estate/test/spare-disks-test.sh
#
# Needs sh. lsblk, wipefs, mkfs and the rest are stand-ins; no disk is looked at.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d); trap 'rm -r "${T:?}"' EXIT
mkdir "$T/bin" "$T/dev"
# shellcheck disable=SC2016 # expands where it runs
{
	printf '#!/bin/sh\nd=$(basename "$3")\n[ "$2" != NAME ] || { echo "$d"; cat "$T/on/$d.parts" 2>/dev/null; exit 0; }\ncat "$T/on/$d.fs" 2>/dev/null || true\n' >"$T/bin/lsblk"
	printf '#!/bin/sh\ncat "$T/on/$(basename "$2").signature" 2>/dev/null || true\n' >"$T/bin/wipefs"
	printf '#!/bin/sh\n[ -e "$T/on/container" ]\n' >"$T/bin/systemd-detect-virt"
	printf '#!/bin/sh\necho "$*" >>"$T/formatted"\n' >"$T/bin/mkfs.xfs"
	printf '#!/bin/sh\necho /dev/sda1\n' >"$T/bin/findmnt"
	printf '#!/bin/sh\nexit 1\n' >"$T/bin/mountpoint"
	for c in blkid mount df; do printf '#!/bin/sh\necho x\n' >"$T/bin/$c"; done
}
chmod +x "$T/bin/"*
export T
sed -n '/^disk_is_spare() {/,/^}/p; /^storage_prepare() {/,/^}/p' "$HERE/../lib.sh" | sed -e "s#/dev/nvme#$T/dev/nvme#g" -e 's/\[ -b /[ -e /' >"$T/part"
fails=0
none() { [ ! -d "$T/on" ] || mv "$T/on" "$(mktemp -d "$T/was.XXXX")"; mkdir "$T/on"; } # nothing on any disk
# try <what> <the disk that is formatted, or "">, with what is on them in $T/on
try() {
	: >"$T/formatted"
	(PATH="$T/bin:$PATH"; say() { :; }; warn() { :; }; pkg_install() { :; }; add_to_file() { cat >/dev/null; }; . "$T/part"; storage_prepare "$T/mnt") >/dev/null 2>&1 || true
	got=$(sed 's/.*nvme/nvme/' "$T/formatted")
	if [ "$got" = "$2" ]; then echo "ok   $1"; else echo "FAIL $1: formatted '$got', want '$2'"; fails=1; fi
	if grep -q -- '-f ' "$T/formatted"; then echo "FAIL $1: by force"; fails=1; fi
	none
}
none
touch "$T/dev/nvme0n1"
try "an empty disk is taken" nvme0n1
printf 'nvme0n1p1\nnvme0n1p2\n' >"$T/on/nvme0n1.parts"; try "not one with partitions, though nothing in them is known" ""
echo xfs >"$T/on/nvme0n1.fs"; try "nor one with a file system" ""
echo "0x1fe dos" >"$T/on/nvme0n1.signature"; try "nor one with a signature that lsblk does not show" ""
touch "$T/on/container"; try "nor any from inside a container" ""
touch "$T/dev/nvme1n1"; echo nvme0n1p1 >"$T/on/nvme0n1.parts"; try "the empty one of two" nvme1n1
[ "$fails" = 0 ] || exit 1
