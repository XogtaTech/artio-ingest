#!/bin/sh
# DISKS in the inventory: which names estate.sh takes, and that no disk goes to two hosts.
# disks-test.sh runs this, too.
#
#   release/estate/test/disks-inventory-test.sh
#
# Needs sh. ssh is a stand-in that says what each host's disks are.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d); trap 'rm -r "${T:?}"' EXIT
mkdir "$T/bin" "$T/dev" "$T/st"
cat >"$T/bin/ssh" <<'SSH'
#!/bin/sh
for a in "$@"; do last=$a; case $a in root@*) host=${a#root@} ;; esac; done
case $last in "for d in "* ) [ ! -e "$T/away-$host" ] || exit 255; cat "$T/ids-$host"; exit ;; esac
echo "$last" >>"$T/asked"; exit 1
SSH
printf '#!/bin/sh\nexit 0\n' >"$T/bin/ssh-keyscan"
chmod +x "$T/bin/"*; export T
fails=0
# try <what> <the refusal, or ""> <command> <line>...
try() {
	t_what=$1 t_want=$2 t_cmd=$3; shift 3
	{ printf 'ESTATE_NAME=t\nVERSION=1\nTRANSPORT=vlan\nSSH_USER=root\n%s\nHOSTS="\n' "${TOP:-}"; printf '%s\n' "$@"; echo '"'; } >"$T/inventory"
	out=$(PATH="$T/bin:$PATH" INVENTORY="$T/inventory" ESTATE_STATE="$T/st" sh "$HERE/../estate.sh" "$t_cmd" 2>&1) || true
	if [ -n "$t_want" ]; then case $out in *"$t_want"* ) echo "ok   $t_what"; return ;; esac
	else case $out in *DISKS* | *"one disk is on"* | *"warning: /dev"* ) ;; * ) echo "ok   $t_what"; return ;; esac; fi
	echo "FAIL $t_what: want '$t_want'"; printf '%s\n' "$out" | head -5 | sed 's/^/     /'; fails=1
}
I=/dev/disk/by-id
S="src source h1 10.0.0.1"
try "two disks of a source host" "" init "$S DISKS=$I/nvme-A_1.x,$I/wwn-0x5000:1"
try "a name that a restart can change" "takes whole disks" init "$S DISKS=/dev/nvme1n1"
try "a partition" "takes whole disks" init "$S DISKS=$I/a-part1"
try "a pattern" "takes whole disks" init "$S DISKS=$I/*"
try "a way out of the directory" "takes whole disks" init "$S DISKS=$I/../../sda"
try "a host with two data directories" "one data directory" init "a keyring,source h1 10.0.0.1 DISKS=$I/a"
try "a host with none" "one data directory" init "a orchestra h1 10.0.0.1 DISKS=$I/a"
TOP="DISKS=$I/a"; try "for every host at once" "stands by itself" init "$S"; TOP=""
K="kr keyring h1 10.0.0.1 DISKS=$I/a" B="kr-sb standby h2 10.0.0.2 STANDBY_OF=keyring"
try "one name on a vault and its standby" "of kr and of kr-sb" init "$K" "$B DISKS=$I/a"
V="$B DISKS=$I/b"
echo "kr|$I/a|0x5000C500A1|S1" >"$T/ids-h1"; echo "kr-sb|$I/b|naa.5000c500a1|" >"$T/ids-h2"
try "one disk under two names on two hosts" "one disk is on two hosts" install "$K" "$V"
[ ! -e "$T/asked" ] && echo "ok   and nothing was done on either" || { echo "FAIL something was run: $(cat "$T/asked")"; fails=1; }
echo "kr-sb|$I/b||S1" >"$T/ids-h2"; try "one that a host knows by its serial number alone" "one disk is on two hosts" install "$K" "$V"
echo "kr-sb|$I/b|naa.5000c500a2|S1" >"$T/ids-h2"; try "two disks with one serial number and a WWN each" "" install "$K" "$V"
echo "kr-sb|$I/b||" >"$T/ids-h2"; try "one without either number is said" "neither a WWN nor a serial number" install "$K" "$V"
echo "kr-sb|$I/b|missing|" >"$T/ids-h2"; try "and one that is not there" "$I/b is not on kr-sb" install "$K" "$V"
touch "$T/away-h2"; try "a host that does not answer" "Nothing has been installed" install "$K" "$V"
export ONLY=kr; try "it does not stop the install of another" "were not compared with those of kr" install "$K" "$V"
grep -q "" "$T/asked" && echo "ok   which goes on" || { echo "FAIL it did not go on"; fails=1; }
ONLY="kr kr-sb"; try "but of its own it does" "Nothing has been installed" install "$K" "$V"; unset ONLY
[ "$fails" = 0 ] || exit 1
