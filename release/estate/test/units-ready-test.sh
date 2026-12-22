#!/bin/sh
# units_ready (lib.sh), which rehearse-lxd.sh reboot asks a restarted host
# until it is back, against a stubbed systemctl: each scenario is a set of
# units with the properties systemd reports, and whether the host is ready.
#
#   release/estate/test/units-ready-test.sh
#
# The case that waited forever: on a target host xogta-seaweedfs-health.service
# is a static Type=oneshot its timer runs every minute, inactive between runs.
# It is not asked; its timer is.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ESTATE=$HERE/..
# shellcheck disable=SC1091 # lib.sh is found at run time from this script's directory ($ESTATE); CI lints without -x
. "$ESTATE/lib.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
# systemctl, answering from $UNITS/<unit>/<property> files. A property with no
# file has systemd's value for a started simple unit that is up.
cat >"$tmp/bin/systemctl" <<'STUB'
#!/bin/sh
prop() {
	if [ -e "$UNITS/$1/$2" ]; then cat "$UNITS/$1/$2"; else
		case $2 in
			UnitFileState ) echo enabled ;;
			ActiveState ) echo active ;;
			ConditionResult ) echo yes ;;
			ConditionTimestampMonotonic ) echo 1000 ;;
			Type ) echo simple ;;
			RemainAfterExit ) echo no ;;
			Result ) echo success ;;
			ExecMainExitTimestampMonotonic ) echo 0 ;;
			* ) echo "stub systemctl: no default for $2" >&2; exit 2 ;;
		esac
	fi
}
case $1 in
	list-unit-files )
		for d in "$UNITS"/*; do [ -d "$d" ] && printf '%s %s\n' "${d##*/}" "$(prop "${d##*/}" UnitFileState)"; done ;;
	is-enabled )
		s=$(prop "$2" UnitFileState); echo "$s"
		case $s in enabled | static ) exit 0 ;; * ) exit 1 ;; esac ;;
	is-active )
		[ "$2" = -q ] && { [ "$(prop "$3" ActiveState)" = active ]; exit; }
		s=$(prop "$2" ActiveState); echo "$s"; [ "$s" = active ] ;;
	show )
		[ "$2" = -p ] && [ "$4" = --value ] || { echo "stub systemctl: show $*" >&2; exit 2; }
		prop "$5" "$3" ;;
	* ) echo "stub systemctl: $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$tmp/bin/systemctl"
PATH=$tmp/bin:$PATH
export PATH

# unit <scenario> <unit> [Property=value ...]
unit() {
	d=$tmp/$1/$2
	shift 2
	mkdir -p "$d"
	for kv in "$@"; do printf '%s\n' "${kv#*=}" >"$d/${kv%%=*}"; done
}

fails=0
# expect <scenario> ready|not-ready <what> [unit named in the output]
expect() {
	if out=$(UNITS=$tmp/$1 units_ready); then got=ready; else got=not-ready; fi
	if [ "$got" != "$2" ]; then
		printf 'FAIL %-22s %s: got %s\n%s\n' "$1" "$3" "$got" "$out"
		fails=$((fails + 1))
	elif [ -n "${4:-}" ] && ! printf '%s\n' "$out" | grep -F "$4" >/dev/null; then
		printf 'FAIL %-22s %s: %s not named in:\n%s\n' "$1" "$3" "$4" "$out"
		fails=$((fails + 1))
	else
		printf 'ok   %-22s %s: %s\n' "$1" "$3" "$got"
	fi
}

unit long-running xogta-seaweedfs.service
expect long-running ready "an enabled long-running unit, active"

unit timer-oneshot xogta-seaweedfs.service
unit timer-oneshot xogta-seaweedfs-health.timer
unit timer-oneshot xogta-seaweedfs-health.service UnitFileState=static ActiveState=inactive \
	Type=oneshot Result=success
expect timer-oneshot ready "a static timer-driven oneshot, inactive between runs (Result=success)"

unit timer-failed-run xogta-seaweedfs-health.timer
unit timer-failed-run xogta-seaweedfs-health.service UnitFileState=static ActiveState=failed \
	Type=oneshot Result=exit-code
expect timer-failed-run ready "a static timer target is its timer's to run, failed or not"

unit timer-stopped xogta-seaweedfs-health.timer ActiveState=inactive
unit timer-stopped xogta-seaweedfs-health.service UnitFileState=static ActiveState=inactive \
	Type=oneshot Result=success
expect timer-stopped not-ready "an enabled timer that is not running" xogta-seaweedfs-health.timer

unit thp-skipped xogta-thp.service ActiveState=inactive Type=oneshot RemainAfterExit=yes \
	ConditionResult=no ConditionTimestampMonotonic=5000
expect thp-skipped ready "a oneshot skipped by its own condition (xogta-thp in a container)"

unit thp-unchecked xogta-thp.service ActiveState=inactive Type=oneshot RemainAfterExit=yes \
	ConditionResult=no ConditionTimestampMonotonic=0
expect thp-unchecked not-ready "a unit whose condition was never checked this boot" xogta-thp.service

unit failed xogta-seaweedfs.service
unit failed xogta-tok-gateway.service ActiveState=failed Result=exit-code
expect failed not-ready "a genuinely failed unit" xogta-tok-gateway.service

unit oneshot-failed xogta-bucket.service ActiveState=failed Type=oneshot Result=exit-code \
	ExecMainExitTimestampMonotonic=7000
expect oneshot-failed not-ready "an enabled oneshot whose run failed" xogta-bucket.service

unit oneshot-done xogta-bucket.service ActiveState=inactive Type=oneshot Result=success \
	ExecMainExitTimestampMonotonic=7000
expect oneshot-done ready "an enabled oneshot that ran this boot and succeeded"

unit oneshot-pending xogta-bucket.service ActiveState=inactive Type=oneshot Result=success
expect oneshot-pending not-ready "an enabled oneshot not yet run this boot" xogta-bucket.service

unit remain-inactive xogta-thp.service ActiveState=inactive Type=oneshot RemainAfterExit=yes \
	ExecMainExitTimestampMonotonic=7000
expect remain-inactive not-ready "a RemainAfterExit oneshot that is not active" xogta-thp.service

unit starting xogta-seaweedfs.service ActiveState=activating
expect starting not-ready "a unit still starting" xogta-seaweedfs.service

unit disabled xogta-old.service UnitFileState=disabled ActiveState=inactive
unit disabled xogta-seaweedfs.service
expect disabled ready "a disabled unit is not asked"

unit unseal xogta-vault-unseal.service ActiveState=inactive Type=oneshot
expect unseal ready "xogta-vault-unseal waits for an operator and is not asked"

# A target host as it is between health checks, xogta-thp skipped.
unit target xogta-thp.service ActiveState=inactive Type=oneshot RemainAfterExit=yes \
	ConditionResult=no ConditionTimestampMonotonic=5000
unit target xogta-seaweedfs.service
unit target xogta-seaweedfs-health.timer
unit target xogta-seaweedfs-health.service UnitFileState=static ActiveState=inactive \
	Type=oneshot Result=success ExecMainExitTimestampMonotonic=9000
expect target ready "a target host between health checks"

# rehearse-lxd.sh reboot asks units_ready, with lib.sh sent over.
# shellcheck disable=SC2016 # the lines rehearse-lxd.sh must carry, variables and all, matched as text
if grep -F 'units_ready || ok=no' "$ESTATE/rehearse-lxd.sh" >/dev/null &&
	grep -F '{ cat "$HERE/lib.sh"; cat <<' "$ESTATE/rehearse-lxd.sh" >/dev/null; then
	echo "ok   rehearse-lxd.sh reboot asks units_ready from lib.sh"
else
	echo "FAIL rehearse-lxd.sh reboot does not ask units_ready from lib.sh"
	fails=$((fails + 1))
fi

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo "units_ready: every scenario as expected"
