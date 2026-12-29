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
	export DEBIAN_FRONTEND=noninteractive
	if [ -z "${APT_UPDATED:-}" ]; then
		# apt checks signatures as its own user. An installer before v1.10.6
		# left the keys the roles add root-only on a WireGuard host, and then
		# every update fails, this one first.
		for k in pgdg hashicorp grafana; do
			[ ! -f "/usr/share/keyrings/$k.gpg" ] || chmod 0644 "/usr/share/keyrings/$k.gpg"
			# Without its key an archive stops every update; apt_source puts both back.
			[ -s "/usr/share/keyrings/$k.gpg" ] || rm -f "/etc/apt/sources.list.d/$k.list"
		done
		# What a power cut left half installed is finished first: apt does nothing else
		# until it is. A configuration file that is there stays as it is.
		# dpkg does not wait for its lock, as apt-get is told to above.
		pi_n=0 pi_log=$(mktemp)
		until LC_ALL=C dpkg --force-confold --configure -a </dev/null >"$pi_log" 2>&1; do
			pi_by=$(grep -m 1 "lock was locked by another process" "$pi_log") ||
				{ tail -5 "$pi_log" >&2; fail "a package that was being installed could not be finished: dpkg --configure -a"; }
			[ "$pi_n" -lt "${PKG_LOCK_TRIES:-120}" ] || fail "another process has held the lock of dpkg for $((pi_n * 5)) seconds, so no package was installed: $pi_by. See what it does (ps -p <pid>), and run this again when it is through"
			[ $((pi_n % 12)) != 0 ] || say "  waiting for whoever installs packages here now: $pi_by"
			pi_n=$((pi_n + 1)); sleep 5
		done
		rm -f "$pi_log"
		apt_quiet update; APT_UPDATED=1
	fi
	apt_quiet install -y --no-install-recommends "$@" >/dev/null || {
		# A host that reaches no package archive, and has all of them: it can go on with these.
		for pi_p in "$@"; do dpkg-query -W -f='${Status}\n' "$pi_p" 2>/dev/null | grep -qx "install ok installed" || return 1; done
		warn "these packages are here and could not be brought up to date (above), as when no package archive answers: $*. This goes on with the versions that are here"
	}
	# dpkg syncs the files of a package, and not what its scripts make.
	sync
}

# apt_source <name> <key's URL> <the line, with SIGNED for the key>: a package archive and
# the key it is signed with. Either can be there and empty after a power cut, and apt then
# does nothing at all.
apt_source() {
	as_key=/usr/share/keyrings/$1.gpg as_list=/etc/apt/sources.list.d/$1.list
	if [ ! -s "$as_key" ]; then
		as_tmp=$(mktemp)
		curl -fsSL "$2" >"$as_tmp" && [ -s "$as_tmp" ] || { rm -f "$as_tmp"; return 1; }
		put_output "$as_key" 0644 "" gpg --dearmor <"$as_tmp"
		rm -f "$as_tmp"
		APT_UPDATED=
	fi
	if [ ! -s "$as_list" ]; then
		printf '%s\n' "$3" | sed "s#SIGNED#signed-by=$as_key#" | put_file "$as_list" 0644
		APT_UPDATED=
	fi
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

# su, and run_as <user> <command>...: as that account, with the variables that the command needs, by name in
# RUN_AS_ENV. The vaults' programs lock their memory, as their units let them.
# Both begin in /, as that account may not see where root is: paths are whole ones.
su() ( cd / && exec env -i PATH="$PATH" LANG="${LANG:-C}" su "$@" )
# shellcheck disable=SC3045 # the shells of the hosts have it
run_as() (
	ra_u=$1; shift
	set -- setpriv --reuid="$ra_u" --regid="$(id -g "$ra_u")" --init-groups --no-new-privs -- "$@"
	for ra_n in ${RUN_AS_ENV:-}; do eval "set -- \"$ra_n=\${$ra_n-}\" \"\$@\""; done
	ulimit -l unlimited 2>/dev/null || true
	cd /
	exec env -i PATH="$PATH" LANG="${LANG:-C}" "$@"
)

# owner_on <path>: whose it is, by the number of the account; and when it is root's, or not there, the first
# account on the way to it that is not root, as that one can change what the path leads to. 0 when there is none.
owner_on() {
	oo_is=$(stat -c %u "$1" 2>/dev/null) || oo_is=0
	oo_at="" oo_rest=${1#/}
	while [ -n "$oo_rest" ] && [ "$oo_is" = 0 ]; do
		oo_at=$oo_at/${oo_rest%%/*}
		case $oo_rest in */* ) oo_rest=${oo_rest#*/} ;; * ) oo_rest="" ;; esac
		oo_is=$(stat -c %u "$oo_at" 2>/dev/null) || oo_is=0 # not there yet
	done
	echo "$oo_is"
}

# as_owner_of <directory> <command>...: root works in a service's directory as that service.
as_owner_of() {
	ao_u=0; [ "$(id -u)" != 0 ] || ao_u=$(owner_on "$1"); shift
	if [ "$ao_u" = 0 ]; then "$@"; else run_as "$ao_u" "$@"; fi
}

# roots_own <directory> <account>: a directory that a service reads and root alone writes. Its parent
# is root's, and each level is taken when the one above it is, so nothing in it changes meanwhile.
# The files right in it are the service's: its programs take no secret that a group may read.
roots_own() {
	ro_n=1 ro_not=""
	[ ! -L "$1" ] || fail "$1 is a link, and Artio makes none there. Nothing was changed"
	install -d -o root -g "$2" -m 0750 "$1"
	while :; do
		set -- "$1" "$2" -mindepth "$ro_n" -maxdepth "$ro_n"; ro_d=$1 ro_u=$2; shift 2
		ro_not=$ro_not$(LC_ALL=C find "$ro_d" "$@" \( -name '*[![:print:]]*' -o ! -user root ! -user "$ro_u" -o -type f -links +1 -user root -o \
			! -type d ! -type f ! \( -type l \( -path "$ro_d/kms/active" -o -path "$ro_d/kms/.active" \) -lname 'set-*' ! -lname '*/*' \) \) \
			-printf '  %p (%y, %u, names %n) %l\n' | LC_ALL=C tr -c '[:print:]\n' '?')
		find "$ro_d" "$@" -type d -exec chown "root:$ro_u" {} + -exec chmod 0750 {} +
		ro_n=$((ro_n + 1)); ro_more=$(find "$ro_d" "$@" -type d | head -n 1)
		set -- "$ro_d" "$ro_u"
		[ -n "$ro_more" ] || break
		[ "$ro_n" -le 10 ] || { ro_not="$ro_not
  $ro_more (a directory below ten others)"; break; }
	done
	[ -z "$ro_not" ] || fail "$1 has things in it that Artio did not put there: a link, a file with a second name or of another account, or no file at all.
$ro_not
Nothing of them was used, and what runs here goes on. Look where each leads, remove it, and run this again. If nobody here made them, somebody works as $2: take this host for lost (docs/ESTATE.md, \"Files that a service's account cannot change\")"
	# One of the service's own with a second name, or open to others: a new one takes its place.
	find "$1" -type f -user "$2" -links +1 -exec sh -c 'for f; do echo "   warning: $f had a second name; it has a new file now"; cp "$f" "$f.new" && chown --reference="$f" "$f.new" && mv -fT "$f.new" "$f" || exit 1; done' sh {} +
	find "$1" -maxdepth 1 -type f -exec chown "$2:$2" {} + -exec chmod go-rwx {} +
}

# put_file <path> <mode> [<user:group>] writes a file from stdin so that a power cut
# leaves the old one or the new one, whole. A file written in place and not synced can
# come back empty: a certificate did, and Postgres would not start with it. Every file a
# host cannot start without, or cannot get back, is written with this
# (test/safe-writes-test.sh). In a directory that a service owns it is written as that service, and is
# the service's, whatever <user:group> says.
put_file() { put_output "$1" "$2" "${3:-}" cat; }

# put_output <path> <mode> <user:group or ""> <command>...: the same with what a command
# prints. When it fails the file stays as it was, which a pipe into put_file cannot do.
put_output() {
	po_to=$1 po_mode=$2 po_as=$3; shift 3
	po_dir=$(dirname "$po_to")
	if [ "$(id -u)" = 0 ] && [ "$(owner_on "$po_dir")" != 0 ]; then
		po_new=$(mktemp -p /run) || return 1 # memory
		"$@" >"$po_new" || { rm -f "$po_new"; fail "$po_to was not written: $1 failed"; }
		po_rc=0; as_owner_of "$po_dir" sh -c 'umask 077; n=$(mktemp "$1/.$2.XXXXXX") && cat >"$n" && chmod "$3" "$n" && sync "$n" && mv -fT "$n" "$1/$2" && sync "$1" || { rm -f "$n"; exit 1; }' \
			sh "$po_dir" "$(basename "$po_to")" "$po_mode" <"$po_new" || po_rc=1
		rm -f "$po_new"
		return $po_rc
	fi
	po_new=$(mktemp "$(dirname "$po_to")/.$(basename "$po_to").XXXXXX") || return 1
	"$@" >"$po_new" || { rm -f "$po_new"; fail "$po_to was not written: $1 failed"; }
	[ -z "$po_as" ] || chown -h "$po_as" "$po_new"
	chmod "$po_mode" "$po_new"
	sync "$po_new"
	mv -fT "$po_new" "$po_to"
	sync "$(dirname "$po_to")"
}

# add_to_file <path> adds stdin to a file in the same way.
add_to_file() {
	af_as="644 root:root"
	[ ! -e "$1" ] || af_as=$(stat -c '%a %U:%G' "$1")
	put_output "$1" "${af_as% *}" "${af_as#* }" af_both "$1"
}
af_both() { { [ ! -e "$1" ] || as_owner_of "$(dirname "$1")" cat "$1"; } && cat; }

# edit_file <path> <sed expression>: a file changed in the same way.
edit_file() { put_output "$1" "$(stat -c %a "$1")" "$(stat -c %U:%G "$1")" as_owner_of "$(dirname "$1")" sed "$2" "$1"; }

# copy_file <from> <to> <mode> <user:group>, unless the copy is the same already.
copy_file() {
	# As the owner, and not for ever: a pipe in its place says nothing.
	if [ -L "$2" ] || [ ! -f "$2" ] || ! as_owner_of "$(dirname "$2")" timeout 60 cmp -s - "$2" <"$1" || [ "$(stat -c '%04a %U:%G' "$2" 2>/dev/null)" != "$3 $4" ]; then
		put_file "$2" "$3" "$4" <"$1"
	fi
}

# write_secret_env writes a root-only environment file for a systemd unit.
# Secrets reach a service through EnvironmentFile and never through a command
# line, because /proc/<pid>/cmdline is world-readable and `ps` is how a key
# ends up in a screenshot.
write_secret_env() {
	path=$1; shift
	(umask 077; mkdir -p "$(dirname "$path")")
	put_output "$path" 0600 root:root env_lines "$@"
}
# env_lines <NAME=value>...: the lines of such a file.
env_lines() {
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
}

# ------------------------------------------------- keys kept in a KMS --
#
# A vault whose keys a KMS keeps has a key set: ciphertext, and the login that opens it,
# made and changed by the vault's own program (artio-keyring, module kms/set). What says
# that a vault is on one is its KMS_STATE file, which its unit reads. Nothing here knows
# which KMS it is. The functions are for a role's key-custody.sh, which says:
#
#   VAULT             keyring or custody
#   KEYS              the directory of its key sets; $KEYS/active is the one in use
#   KMS_STATE         the file that puts its services on that one
#   KINDS             the kinds of key it has
#   CHECK_APART=yes   when no process may hold both kinds for a check
#   key_set <command> <flag>...   the vault's program
#   plain_has <kind> <version>    whether the copy outside the KMS has that key
#   services_up       restarts its services, and waits until they are ready
#   ACCOUNT           what its services run as
#
# Here a KMS has the name the operator gives it, that of its directory in KMS_DIR. It is
# in the file "name" beside the login, so it goes where the set goes.

# lent: what estate.sh lends for one command, in memory. The directory of a vault is there
# while a command of it runs, so that there is never a second one, and estate.sh makes and
# removes it. What is in it goes as soon as the command here ends.
lent() { echo "/run/xogta/key-custody-$VAULT"; }
# has_lock: that estate.sh keeps every other command of this vault away, for this one. Without
# that nothing here changes anything.
has_lock() {
	hl=$(cut -d' ' -f1 "$(lent)/owner" 2>/dev/null) || hl=""
	[ -n "$hl" ] && [ "$hl" = "${KEY_CUSTODY_LOCK:-}" ] || fail "the lock that estate.sh key-custody takes is not this command's, or was cleared. Nothing was changed"
}
unlend() { rm -rf "/run/xogta/key-custody-${VAULT:?}/to" "/run/xogta/key-custody-${VAULT:?}/previous"; }

kms_name_of() { cat "$KEYS/active/$1/identity/name" 2>/dev/null || true; } # kms_name_of <current|previous>
kms_conf() { sed -n "s/^$1=//p" "$(lent)/to/kms.conf" | tail -n 1; }

# with_target <command>...: runs it with the flags that name the KMS that was lent. Its
# keys are KEY_<KIND> in kms.conf.
with_target() {
	for wt_k in $KINDS; do
		wt_key=$(kms_conf "KEY_$(printf %s "$wt_k" | tr a-z A-Z)")
		[ -n "$wt_key" ] || fail "kms.conf of $(kms_conf NAME) does not name its key for $wt_k (KEY_$(printf %s "$wt_k" | tr a-z A-Z))"
		set -- "$@" -kms-key "$wt_k=$wt_key"
	done
	kms_conf NAME | put_file "$(lent)/to/identity/name" 0400
	"$@" -kms "$(kms_conf KMS)" -identity "$(lent)/to/identity" -approver "$(cat "$(lent)/to/approver.pub")"
}

# set_rights: what root goes by in the key sets is root's, for the service to read: all but what logs in to
# a KMS, which stays the service's own, as its program takes no login that a group may read. The program
# leaves neither so. A file that was the service's gets a new one in its place; and one that says where
# and by which CA the KMS is reached, only when it is as estate.sh gave it (KMS_KNOWN, from push).
KMS_KNOWN=/etc/xogta/kms-known
# kms_plain <directory of a login>: its files that are no login. These are the names by which the providers of
# artio-keyring (kms/) take a CA or a Kerberos configuration, and kms_digests in estate.sh has the same ones.
kms_plain() {
	echo kms.env; echo name
	as_owner_of "$1" timeout 60 sed -nE 's/^(VAULT_CACERT|RANGER_KMS_CACERT|AWS_CA_BUNDLE|AZURE_KMS_CACERT|GOOGLE_KMS_CACERT|KRB5_CONFIG)=@([^/]+)$/\2/p' "$1/kms.env"
	# Google's is a login when it is a service account's, with its key in it. One for a federation names another file, where
	# the token is, and no secret: root goes by it.
	kp_g=$(as_owner_of "$1" timeout 60 sed -n 's/^GOOGLE_APPLICATION_CREDENTIALS=@\([^/]*\)$/\1/p' "$1/kms.env")
	[ -z "$kp_g" ] || ! as_owner_of "$1" timeout 60 head -c 1000000 "$1/$kp_g" 2>/dev/null | tr -d '\n' | grep -qE '"type"[[:space:]]*:[[:space:]]*"external_account"' || printf '%s\n' "$kp_g"
}
# kms_strange: those of them that the service could change, and that are not as estate.sh gave them.
kms_strange() {
	find "$KEYS" -name kms.env -path '*/identity/*' 2>/dev/null | while IFS= read -r ks_e; do
		ks_d=$(dirname "$ks_e")
		kms_plain "$ks_d" | while IFS= read -r ks_f; do
			[ "$ks_f" != name ] && [ -e "$ks_d/$ks_f" ] && [ "$(stat -c %u "$ks_d/$ks_f")" != 0 ] || continue
			grep -qxsF "$(as_owner_of "$ks_d" timeout 60 cat "$ks_d/$ks_f" 2>/dev/null | sha256sum | cut -d' ' -f1)" $KMS_KNOWN || printf '%s\n' "$ks_d/$ks_f"
		done
	done
}
kms_known() {
	kms_unused
	kk_not=$(kms_strange)
	[ -z "$kk_not" ] || kms_unknown "$kk_not"
}
# kms_unused: ends this for a file like that in a set which is neither the one in use nor the previous one: no login can be given for it.
kms_unused() {
	ku_d=$(kms_strange | while IFS= read -r ku_f; do [ -n "$(kms_side "$ku_f")" ] || printf '%s\n' "$ku_f"; done | sed "s#^\($KEYS/[^/]*\)/.*#\1#" | sort -u)
	[ -z "$ku_d" ] || fail "a command that was cut short left a key set that is not in use, and where it logs in is not as in the directory of your KMSs:
$ku_d
The vault does not need it. Remove that directory, and run this again. Nothing was changed"
}
kms_unknown() { # kms_unknown <files>
	fail "where $VAULT logs in to its KMS was the service's to change until now, and this is not as it is in the directory of your KMSs (KMS_DIR, estate-kms):
$1
Nothing was changed, and what runs here goes on. Is that KMS missing there, put it back and run estate.sh push. Else give the login once more, estate.sh key-custody $VAULT identity <KMS>: that of the KMS whose file it is, which is the second one for a file below \"previous\". Then run this again. If nobody here changed it, somebody works as $ACCOUNT: docs/ESTATE.md, \"Files that a service's account cannot change\""
}
# kms_take <current|previous>: for a login that is given once more, before the program reads the one there is. An install that stops
# at such a login has not come to the rights yet, so they are set here. The previous KMS's comes first, so that the one in use changes
# at the end, in one go with its login.
kms_take() {
	kms_unused
	kt_not=$(kms_strange | while IFS= read -r kt_f; do kt_of=$(kms_side "$kt_f"); [ "$kt_of" = "$1" ] || printf '%s\n' "$kt_f"; done)
	[ -z "$kt_not" ] || [ "$1" = previous ] || fail "this is of the other KMS, and not as in the directory of your KMSs either:
$kt_not
Give the login of that one first, estate.sh key-custody $VAULT identity <KMS>. Nothing was changed"
	kms_strange | while IFS= read -r kt_f; do
		kt_from=$(lent)/to/identity kt_n=${kt_f##*/identity/}
		[ "$(kms_side "$kt_f")" = "$1" ] && [ -f "$kt_from/$kt_n" ] || continue
		put_file "$kt_f" 0440 "root:$ACCOUNT" <"$kt_from/$kt_n"
	done
	[ -z "$kt_not" ] || fail "what says where that KMS is has been put back. Now give the login of the one in use, whose file is not as in the directory of your KMSs either, and then this one again: estate.sh key-custody $VAULT identity <KMS>
$kt_not"
	set_rights # the program refuses root in key sets that the service can change
}
kms_side() { case $(readlink -f "$1") in "$(readlink -f "$KEYS/active/current")"/* ) echo current ;; "$(readlink -f "$KEYS/active/previous")"/* ) echo previous ;; esac; }
# kms_own <file>: a file of a key set becomes root's, for the service to read. What is compared is the copy, which takes its place. It is
# made in a new directory of root's, where nobody else can have prepared anything, on the same disk.
KMS_COPIES=/etc/xogta/.key-set-copy # and the vault, as the two can be at work at once
kms_own() {
	[ "$(stat -c %U "$1")" != "$ACCOUNT" ] || {
		ko_d=$(mktemp -d "$KMS_COPIES-$VAULT.XXXXXX") && cp "$1" "$ko_d/copy" && chown "root:$ACCOUNT" "$ko_d/copy" || return 1
		case $1 in
		*/identity/name ) ;;
		*/identity/* ) grep -qxsF "$(sha256sum <"$ko_d/copy" | cut -d' ' -f1)" $KMS_KNOWN || { rm -rf "$ko_d"; kms_unknown "$1"; } ;;
		esac
		sync "$ko_d/copy" && mv -fT "$ko_d/copy" "$1" && rmdir "$ko_d" || return 1
	}
	chown "root:$ACCOUNT" "$1" && chmod 0440 "$1"
}
set_rights() {
	[ -d "$KEYS" ] && [ "$(owner_on "$KEYS")" = 0 ] || return 0
	kms_known
	rm -rf "$KMS_COPIES-$VAULT".* # of one that was cut
	find "$KEYS" -type d -exec chown "root:$ACCOUNT" {} + -exec chmod 0750 {} + || return 1
	# Each kms.env first, as it says which of the other files are no login.
	find "$KEYS" -type f -name kms.env -path '*/identity/*' | while IFS= read -r sr_e; do kms_own "$sr_e" || exit 1; done || return 1
	sr_plain=$(find "$KEYS" -type f -name kms.env -path '*/identity/*' | while IFS= read -r sr_e; do
		sr_d=$(dirname "$sr_e"); kms_plain "$sr_d" | while IFS= read -r sr_f; do printf '%s\n' "$sr_d/$sr_f"; done
	done; find "$KEYS" -type f -path '*/identity/name')
	find "$KEYS" -type f | while IFS= read -r sr_f; do
		case $sr_f in */identity/* ) printf '%s\n' "$sr_plain" | grep -qxF "$sr_f" || { chown "$ACCOUNT:$ACCOUNT" "$sr_f" && chmod 0400 "$sr_f" || exit 1; continue; } ;; esac
		kms_own "$sr_f" || exit 1
	done || return 1
	sync
}
# tar_of <name below />...: the copy that key-custody.sh gives, of those that are there. The keys in it are looked at where
# they were copied to: each is a wrapped one, or nothing is copied.
tar_of() (
	umask 077; mkdir -p /run/xogta; to=$(mktemp -d /run/xogta/copy.XXXXXX); trap 'rm -rf "$to"' EXIT; trap 'exit 130' INT TERM HUP
	cd /
	for f in "$@"; do shift; [ ! -e "$f" ] || set -- "$@" "$f"; done
	cp -a --parents "$@" "$to" || fail "what is to be copied could not be read"
	for f in "$@"; do case $f in "${KEYS#/}"/*/current/*.[0-9]* | "${KEYS#/}"/*/previous/*.[0-9]* )
		! grep -Evq '^artio-wrapped-key-v[0-9]*\.|^$' "$to/$f" || fail "/$f is not a wrapped key; nothing was copied" ;;
	esac; done
	tar -C "$to" -cf - "$@"
)

# set_versions <kind>: the versions in the set in use, oldest first.
set_versions() { (cd "$KEYS/active/current" 2>/dev/null && ls "$1".[0-9]* 2>/dev/null) | sed 's/.*\.//' | sort -n; }

# why <file>: what a program's log says went wrong, without the line for each use of a KMS.
why() {
	grep -v '"msg":"key custody"' "$1" | sed 's/[.] If it is lost for good, the operator can state that to this command with -kms-lost//' | sed -n -e 's/,"service":"[a-z-]*"}$/}/' -e 's/.*"level":"ERROR","msg":"[^"]*","error":"\(.*\)"}$/  \1/p' -e t -e 's/.*"level":"ERROR","msg":"\(.*\)"}$/  \1/p' -e t -e '/^{/d' -e 's/^/  /p' >&2
}

# change_set <command> <flag>...: prepares a set and puts it in use, for the next start. One
# that cannot be prepared or put in use leaves the one there was. tidy_sets comes after the
# services run on it.
change_set() {
	cs_log=$(mktemp)
	cs_new=$(key_set "$@" 2>"$cs_log") && key_set activate -prepared "$cs_new" >/dev/null 2>>"$cs_log" && set_rights || { why "$cs_log"; rm -f "$cs_log"; return 1; }
	rm -f "$cs_log"
	# What a check said is of the set there was. When each KMS last opened the keys stays.
	[ ! -e "/etc/xogta/key-custody-$VAULT.proved" ] || edit_file "/etc/xogta/key-custody-$VAULT.proved" '/^asked=/d; /^rc=/d; /^said=/d'
}
# Nothing is removed before the set in use opens now, whatever the program itself looks at; what stays is said, with the reason.
# shellcheck disable=SC2120 # key-custody.sh gives it one
tidy_sets() { # tidy_sets [<set>]: that a person says that the KMS of that one is lost for good
	[ "$(find "$KEYS" -maxdepth 1 -type d -name 'set-*' | wc -l)" -gt 1 ] || return 0
	ts_log=$(mktemp) ts_rc=0
	if ! check_set >"$ts_log" 2>&1; then ts_rc=1; warn "nothing of the key sets from before was removed, as the one in use does not open now:"; sed 's/^ */  /' "$ts_log" >&2
	else key_set tidy ${1:+-kms-lost "$1"} >/dev/null 2>"$ts_log" || { ts_rc=1; warn "what a change left in $KEYS was not all removed:"; }
		[ ! -s "$ts_log" ] || { why "$ts_log"; sed -n 's/^{.*"level":"WARN","msg":"\([^"]*\)",*\(.*\)}$/  \1 \2/p' "$ts_log" | tr -d '"' | sed 's/,\([a-z_]*\):/, \1: /g' >&2; }
	fi
	rm -f "$ts_log"
	say_old_sets mine
	return "$ts_rc"
}
# say_old_sets [mine]: key sets that were in use once and are still here. Not while a command of this vault is at work, but for that one itself.
say_old_sets() {
	[ "${1:-}" = mine ] || [ ! -d "$(lent)" ] || return 0
	so_now=$(readlink "$KEYS/active" 2>/dev/null) || return 0
	for so_d in "$KEYS"/set-*; do
		[ -e "$so_d/used" ] && [ "${so_d##*/}" != "$so_now" ] || continue
		so_k=$(cat "$so_d"/current/identity/name "$so_d"/previous/identity/name 2>/dev/null | sort -u | paste -sd' ' - | sed 's/ / and /g')
		warn "an earlier key set of $VAULT stays in $so_d, with a login to the KMS ${so_k:-that it names}, as it was not shown that the set in use has the same keys. To try again, and to see why: estate.sh key-custody $VAULT tidy. If that KMS is lost for good: estate.sh key-custody $VAULT tidy --kms-lost=${so_d##*/}"
	done
}

# set_switch: the KMS that was lent becomes the one in use, on its approval, and the one in
# use the previous. Services that do not come up on it go back.
set_switch() {
	sw_from=$(kms_name_of current)
	step "wrap every key in $(kms_conf NAME), and open them again"
	with_target change_set switch -approval "$(lent)/to/approval" -custodian "$(lent)/to/custodian" ||
		fail "nothing was moved (above); the vault was not touched and stays on $sw_from"
	step "restart on it"
	services_up || { step "it did not come up: go back to $sw_from"; set_back; exit 1; }
	tidy_sets || true
	check_set || fail "the vault runs on $(kms_name_of current), and a check of its keys failed (above)"
	say "the keys are opened by $(kms_name_of current). $(kms_name_of previous) opens them as well, until its approver retires it"
}

# set_back: to the previous KMS, which is asked for the keys and has to open them all.
set_back() {
	change_set back || fail "the vault did not go back (above)"
	services_up || fail "the vault did not come up on $(kms_name_of current) either"
	tidy_sets || true
	say "the vault is back on $(kms_name_of current)"
}

# the_request <switch|retire>: the request for the approver, on stdout; its words on stderr.
the_request() {
	tr_log=$(mktemp)
	if [ "$1" = switch ]; then set -- with_target key_set request-switch; else set -- key_set request-retire; fi
	"$@" 2>"$tr_log" || { why "$tr_log"; rm -f "$tr_log"; fail "no request was made (above)"; }
	grep -v '^{' "$tr_log" >&2 || true
	rm -f "$tr_log"
}

# clear_sets: the key sets off this host. Only while the vault that runs on the copy outside the KMS has opened rows with it, and that copy has every key
# that is in any of them: else one could be its only form.
clear_sets() {
	[ -d "$KEYS" ] || return 0
	cl_all=$(cd "$KEYS" && find . -type f -path '*/current/*.[0-9]*' ! -path '*/identity/*') || fail "what is in $KEYS could not be read, so nothing there was removed"
	for cl_f in $(printf '%s\n' "$cl_all" | sed 's#.*/##' | sort -u); do
		plain_has "${cl_f%.*}" "${cl_f##*.}" ||
			fail "$cl_f is in $KEYS and nowhere else on this host: that may be its only form. Nothing has been changed"
	done
	# The same name is not the same key.
	[ -z "$cl_all" ] || started >/dev/null || fail "the vault that runs has not shown that its keys open the rows, so the key set in $KEYS stays: it may have others under the same names. Nothing has been changed"
	rm -rf "${KEYS:?}"
	rm -f "/etc/xogta/key-custody-$VAULT.proved"
}

# all_in_set <kind>.<version>...: whether the set in use has at least one key of each kind and
# all of these, which the running services said they hold. The vault's program opens the
# keys there are, and does not miss one.
all_in_set() {
	[ -e "$KMS_STATE" ] || return 0
	for ai_k in $KINDS; do [ -n "$(set_versions "$ai_k")" ] || { warn "the key set has no $ai_k key"; return 1; }; done
	for ai_k in "$@"; do [ -s "$KEYS/active/current/$ai_k" ] || { warn "$ai_k is not in the key set, and the running vault holds it"; return 1; }; done
}

# check_set [recently]: opens every key now, through the KMS in use and the previous one,
# and writes down when. recently is for whoever asks often: each question logs in to the KMS
# and is a line in its audit, and a login that is refused can lock an account. So one that
# was asked in the last hour, however it ended, is answered with what came out then.
check_set() {
	ck_file=/etc/xogta/key-custody-$VAULT.proved ck_now=$(date +%s)
	ck_was=$(sed -n 's/^asked=//p' "$ck_file" 2>/dev/null) || ck_was="" # nobody asked yet
	ck_age=$((ck_now - ${ck_was:-0})) # a clock that was set back makes it less than nothing
	if [ "${1:-}" = recently ] && [ "$ck_age" -ge 0 ] && [ "$ck_age" -lt 3600 ]; then
		sed -n 's/^said=//p' "$ck_file"
		say "  (asked $(((ck_now - ck_was) / 60)) minutes ago; estate.sh key-custody $VAULT check asks again)"
		ck_rc=$(sed -n 's/^rc=//p' "$ck_file")
		return "${ck_rc:-1}"
	fi
	ck_rc=0 ck_prev=yes ck_said="" ck_log=$(mktemp)
	ck_kinds=all; [ "${CHECK_APART:-}" != yes ] || ck_kinds=$KINDS
	for ck_kind in $ck_kinds; do
		if [ "$ck_kind" = all ]; then set --; else set -- -kind "$ck_kind"; fi
		if ! ck_out=$(key_set check "$@" 2>"$ck_log"); then ck_rc=1 ck_out="the KMS in use, $(kms_name_of current), does not open $ck_kind:$(why "$ck_log" 2>&1)"; fi
		case $ck_out in *"current: "* | *"does not open"* ) ;; * ) ck_rc=1 ck_out="the check of $ck_kind gave no answer. $ck_out" ;; esac
		case $ck_out in *"previous: opens the same keys"* ) ;; * ) ck_prev=no ;; esac
		ck_said="$ck_said$ck_out
"
	done
	rm -f "$ck_log"
	ck_said=$(printf '%s' "$ck_said" | sed -e "s/^current: /$(kms_name_of current): /" -e "s/^previous: \(opens\|WARNING\)/$(kms_name_of previous), the previous one: \1/" -e 's/^ */  /' | awk '!seen[$0]++')
	printf '%s\n' "$ck_said"
	ck_day=$(date -u +%Y-%m-%dT%H:%MZ)
	{
		printf 'asked=%s\nrc=%s\n' "$ck_now" "$ck_rc"
		if [ "$ck_rc" = 0 ]; then echo "current=$ck_day"; else grep '^current=' "$ck_file" 2>/dev/null || true; fi
		if [ "$ck_prev" = yes ]; then echo "previous=$ck_day"; else grep '^previous=' "$ck_file" 2>/dev/null || true; fi
		printf '%s\n' "$ck_said" | sed 's/^/said=/'
	} | put_file "$ck_file" 0600
	return "$ck_rc"
}

# set_state [<name in the inventory>]: what "estate.sh status" says of the keys, without asking a KMS.
set_state() {
	proved() { sed -n "s/^$1=//p" "/etc/xogta/key-custody-$VAULT.proved" 2>/dev/null; }
	st_as=$(kms_name_of current)
	say "keys: in the KMS $st_as, last proved $(proved current | grep . || echo never)"
	[ -z "$(kms_name_of previous)" ] || say "keys: in the previous KMS $(kms_name_of previous) as well, last proved $(proved previous | grep . || echo never)"
	[ -z "${1:-}" ] || [ "$1" = "$st_as" ] || say "keys: <- the inventory has KMS=$1. The vault is not there: estate.sh key-custody $VAULT request $1, or correct the inventory"
	say_old_sets
	if st_all=$(key_set status 2>/dev/null) && [ -n "$st_all" ]; then printf '%s\n' "$st_all" | grep WARNING | sed 's/^/keys: /' || true
	else say "keys: WARNING, the key set in $KEYS cannot be read"; fi
}

# set_files: the files a copy of the key sets must have, below /, and without what logs in
# to the KMS: whoever had both could open the keys.
set_files() (
	cd /
	sf_set=$(readlink "/${KEYS#/}/active") && [ -n "$sf_set" ] || fail "$KEYS has no key set in use"
	sf_all=$(find "${KEYS#/}/$sf_set" -type f \( ! -path '*/identity/*' -o -path '*/identity/name' \)) || fail "the key set in use could not be read"
	{
		for sf in "${KEYS#/}/forgotten" "${KMS_STATE#/}"; do [ ! -e "$sf" ] || echo "$sf"; done
		printf '%s\n' "${KEYS#/}/active" "$sf_all"
	} | LC_ALL=C sort
)
# set_digest: of those files, or nothing when they cannot be read.
set_digest() { sg=$(set_files) && files_digest / "$sg"; }

# files_digest <root> <names>: one digest of files, which two copies share only if they
# hold the same ones with the same contents. A link counts by where it leads.
files_digest() (
	cd "$1" || exit 1
	for f in $2; do
		if [ -L "$f" ]; then printf '%s -> %s\n' "$f" "$(readlink "$f")"
		else printf '%s %s\n' "$f" "$(openssl dgst -sha256 -r <"$f" | cut -d' ' -f1)"; fi
	done | openssl dgst -sha256 -r | cut -d' ' -f1
)

# took <command>...: runs it and remembers how long it took, for whoever has to say before a
# restart how long new people or cards will wait.
took() {
	tk_t=$(date +%s)
	"$@" || return 1
	echo $(($(date +%s) - tk_t)) | put_file "/etc/xogta/key-custody-$VAULT.took" 0644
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

# In a vault's database the superuser runs nothing that the vault's own login can have put
# there: a function, a view or a trigger of somebody who has that login would run as the
# superuser. SET ROLE is no help, as such a function takes it back. So there are two ways in:
#
# vault_sql   reads and writes the tables, as the login itself.
# local_db    is the superuser, for roles, rights and the catalogs. Every name comes from
#             pg_catalog, or has its schema: the owner of a database can set another search_path
#             for all who connect to it, and one that the client asks for goes before that.
local_db() { # local_db <port> <database> <query>, as postgres on this host
	printf '%s' "$3" | su postgres -c "PGOPTIONS='-c search_path=pg_catalog -c lock_timeout=30s' psql -X -p $1 -d $2 -qtA -v ON_ERROR_STOP=1"
}
vault_sql() { # vault_sql <port> <database> <query>
	pg_socket_login "$1" || return 1
	printf '%s' "$3" | su postgres -c "psql -X -p $1 -U $(login_of "$2") -d $2 -qtA -v ON_ERROR_STOP=1"
}
login_of() { case $1 in keyring ) echo keyvault_app ;; tokenization ) echo tok_app ;; cards ) echo src_app ;; esac; }

# pg_socket_login <port>: the system account postgres may log in over the socket as the login
# of a vault, without its password, which a standby's host does not have. No other account may:
# not one of a service either. pg_tls writes the rule for a new cluster and one copied anew.
# Whoever needs it puts it there too, so a host of an earlier release has it in time.
pg_socket_login() {
	so_c=$(pg_lsclusters -h | awk -v v="$PG_VERSION" -v p="$1" '$1 == v && $3 == p { print $2 }')
	# Another's cluster on this host is left as it is.
	case $so_c in keyring | custody | keyring_standby | custody_standby | source ) ;; * ) return 1 ;; esac
	pg_socket_rule "$so_c" || return 1
	# Written is not in force: a run can end between the two.
	so_n=0
	while case $(su postgres -c "PGCONNECT_TIMEOUT=5 psql -X -p $1 -U keyvault_app -d postgres -Atqc 'SELECT 1'" 2>&1) in *"authentication failed"* | *"no pg_hba.conf entry"* ) ;; * ) false ;; esac; do
		so_n=$((so_n + 1)); [ "$so_n" -le 10 ] || return 1
		pg_ctlcluster "$PG_VERSION" "$so_c" reload >/dev/null 2>&1 || true
		sleep 1
	done
}
pg_socket_rule() {
	so_d=/etc/postgresql/$PG_VERSION/$1 so_rule="local all keyvault_app,tok_app,src_app peer map=xogta-vault"
	so_map() { as_owner_of "$so_d" sed '/^xogta-vault /d' "$so_d/pg_ident.conf" && printf 'xogta-vault postgres %s\n' keyvault_app tok_app src_app; }
	# First: the rule that Debian comes with would refuse it, and the first that fits counts.
	so_hba() { printf '%s\n' "$so_rule"; [ ! -s "$so_d/pg_hba.conf" ] || as_owner_of "$so_d" grep -vxF "$so_rule" "$so_d/pg_hba.conf"; }
	[ "$(grep -c '^xogta-vault postgres ' "$so_d/pg_ident.conf" 2>/dev/null)" = 3 ] ||
		put_output "$so_d/pg_ident.conf" 0640 postgres:postgres so_map
	[ "$(head -n 1 "$so_d/pg_hba.conf")" = "$so_rule" ] ||
		put_output "$so_d/pg_hba.conf" 0640 postgres:postgres so_hba
}

# db_elsewhere <dsn file>: host:port of the vault's database when it is on another
# host, which a failover leaves it on. Nothing when it is here or not yet anywhere.
db_elsewhere() {
	[ -s "$1" ] || return 0
	# dsn_readable looked at it before. One that changed since is no answer, and not "here".
	de_at=$(dsn_clean "$1") || { echo a-DSN-that-was-changed; return 1; }
	de_at=${de_at#*@}; de_at=${de_at%%/*}
	case $de_at in localhost:* | 127.0.0.1:* | "" ) ;; * ) echo "$de_at" ;; esac
}

# pg_follow <cluster> <port> <host:port> <password>: this host's side of a pair
# whose primary is elsewhere. A cluster that is here is left as it is: rejoin is
# what rebuilds a stale one.
pg_follow() {
	# shellcheck disable=SC2034 # what pg_conninfo and the gate need, also when nothing is copied here
	primary_host=${3%:*} primary_port=${3##*:} replpass=$4
	if pg_lsclusters -h | awk '{print $1, $2}' | grep -q "^$PG_VERSION $1$" && [ ! -d "$(pg_place "$1").cloning" ]; then
		say "the vault's database is on $3; $1 here stays as it is (estate.sh rejoin rebuilds it)"
		return 0
	fi
	say "the vault's database is on $3; $1 here becomes its standby"
	pg_create_standby "$1" "$2" "${3%:*}" "${3##*:}" "$4"
	pg_tls "$1"
	pg_ctlcluster "$PG_VERSION" "$1" restart >/dev/null 2>&1 || pg_comes_up "$1"
	pg_in_force "$1"
}

# unit_log <unit>: its journal since it last started.
unit_log() {
	journalctl -u "$1" --since "$(systemctl show "$1" -p ExecMainStartTimestamp --value)" -o cat --no-pager
}

# vault_db <dsn file> <query>: asks the database a vault's DSN names, wherever
# its primary is now. The password goes in the environment, not on a command
# line.
vault_db() (
	dsn=$(dsn_clean "$1") || exit 1
	rest=${dsn#*://}
	PGUSER=${rest%%:*} rest=${rest#*:}
	PGPASSWORD=${rest%%@*} rest=${rest#*@}
	at=${rest%%/*} rest=${rest#*/}
	PGHOST=${at%:*} PGPORT=${at##*:} PGDATABASE=${rest%%\?*}
	PGSSLMODE=verify-full PGSSLROOTCERT=/etc/xogta/tls/ca.pem
	export PGUSER PGPASSWORD PGHOST PGPORT PGDATABASE PGSSLMODE PGSSLROOTCERT
	psql -XqtAc "$2"
)

# dsn_clean <file>: that DSN, made anew of its login, password, host, port, database and pool. The service can
# write the file, so root takes nothing else from it, and nothing at all from one with other characters or a second line.
dsn_clean() {
	dc=$(sed -nE '1{$s#^postgres(ql)?://([a-z_]+):([A-Za-z0-9_.~-]+)@([A-Za-z0-9][A-Za-z0-9.-]*):([0-9]+)/([a-z_]+)([?].*)?$#\2:\3@\4:\5/\6 \7#p;}' "$1" 2>/dev/null)
	[ -n "$dc" ] || { warn "$1 is not a DSN that Artio wrote"; return 1; }
	dc_pool=$(printf '%s\n' "${dc#* }" | sed -nE 's/.*[?&]pool_max_conns=([0-9]{1,5})(&.*)?$/\1/p')
	echo "postgres://${dc%% *}?sslmode=verify-full&sslrootcert=/etc/xogta/tls/ca.pem${dc_pool:+&pool_max_conns=$dc_pool}"
}
# is_word <text>: whether it is one line of what an id, a token or a key of Vault is made of.
is_word() { case $1 in "" | *[!A-Za-z0-9._+/=-]* ) return 1 ;; esac; }
# dsn_for_root <file>: a copy of it like that, for a program that root runs, in memory. Prints where it is.
dsn_for_root() {
	df_to=/run/xogta/dsn-$(basename "$(dirname "$1")")-$(basename "$1")
	(umask 077; mkdir -p /run/xogta) && put_output "$df_to" 0600 root:root dsn_clean "$1" && echo "$df_to"
}
# dsn_readable <file> <vault>: ends this when there is one, and it is not the installer's.
dsn_readable() {
	[ ! -s "$1" ] || dsn_clean "$1" >/dev/null || fail "$1, which the service can write, was changed, so where the database of $2 is cannot be told. Nothing was changed. estate.sh rejoin $2 writes it anew; then run this again"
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

# unit_new <name>, and units_in <name>...: a vault's units, written beside the ones that are there
# and put in their place together, with the release that "current" names. A power cut while they
# are written leaves the old services with each other. Custody's of two releases do not talk.
unit_new() { put_file "/etc/systemd/system/$1.new" 0644; }
units_in() {
	for ui_u in "$@"; do mv -fT "/etc/systemd/system/$ui_u.new" "/etc/systemd/system/$ui_u"; done
	if [ -n "${XOGTA_INSTALL_DIR:-}" ]; then
		# shellcheck disable=SC2154 # the role's own directory, in the version that it is of
		ln -sfn "$(readlink -f "$here/..")" "$XOGTA_INSTALL_DIR/current.new"
		mv -fT "$XOGTA_INSTALL_DIR/current.new" "$XOGTA_INSTALL_DIR/current"
		sync "$XOGTA_INSTALL_DIR"
	fi
	sync /etc/systemd/system
	systemctl daemon-reload
	for ui_u in "$@"; do
		systemctl reset-failed "$ui_u" >/dev/null 2>&1 || true # as in install_unit
		systemctl enable "$ui_u" >/dev/null 2>&1 || true
	done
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
	ni_f=/etc/systemd/system/$unit.service.d/10-numa.conf
	cat >"/run/xogta-numa.$$" <<EOF
[Service]
ExecStart=
ExecStart=/usr/bin/numactl --interleave=all /usr/bin/pg_ctlcluster --skip-systemctl-redirect $PG_VERSION-$cluster start
EOF
	# Left as it is when it is the same: pg_wants_restart goes by its time.
	cmp -s "/run/xogta-numa.$$" "$ni_f" || put_file "$ni_f" 0644 <"/run/xogta-numa.$$"
	rm -f "/run/xogta-numa.$$"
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
	[ -z "$sp_md" ] || mdadm --detail --brief "$target" | add_to_file /etc/mdadm/mdadm.conf
	mkdir -p "$mountpoint"
	# awk, as the last line may lack its end, and the new one would be a part of it.
	{ awk 1 /etc/fstab; printf 'UUID=%s %s xfs noatime,nodiratime 0 2\n' "$uuid" "$mountpoint"; } | put_file /etc/fstab 0644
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
		as_owner_of "$(dirname "$new")" mv "$new" "$stale"
		warn "moved a data directory left by an earlier run to $stale ($(du -sh "$stale" 2>/dev/null | cut -f1))"
	fi
	# Another disk, usually, so this is a copy. It is whole there before the first goes.
	as_owner_of "$(dirname "$new")" rm -rf "$new.moving"
	as_owner_of "$(dirname "$new")" cp -a "$old" "$new.moving"
	sync
	as_owner_of "$(dirname "$new")" mv -T "$new.moving" "$new"
	sync "$(dirname "$new")"
	as_owner_of "$(dirname "$old")" mv -T "$old" "$old.moved"
	as_owner_of "$(dirname "$old")" ln -sfn "$new" "$old"
	sync "$(dirname "$old")"
	as_owner_of "$(dirname "$old")" rm -rf "$old.moved"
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
		put_file "${SYSCTL_DIR:-/etc/sysctl.d}/62-xogta-address.conf" 0644 ||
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
	key=$(cat "$keyfile") && [ -n "$key" ] || fail "$keyfile has no key"
	# put_file's umask is in a subshell: it must not outlive the key. It did, and
	# everything the role made afterwards was root-only.
	{
		printf '[Interface]\n'
		printf 'Address = %s\n' "$cidr"
		printf 'ListenPort = %s\n' "$port"
		printf 'PrivateKey = %s\n' "$key"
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
	apt_source pgdg https://www.postgresql.org/media/keys/ACCC4CF8.asc \
		"deb [SIGNED] https://apt.postgresql.org/pub/repos/apt $OS_CODENAME-pgdg main" || fail "could not fetch PostgreSQL's signing key"
	# perl, the whole of it, is for pg_scram. Ubuntu's own images have perl-base alone.
	pkg_install "postgresql-$PG_VERSION" "postgresql-client-$PG_VERSION" "postgresql-contrib-$PG_VERSION" perl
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
	pg_conf_d "$(dirname "$conf")"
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
		# The statement and its time, and never its parameters: those of a slow batch are people's
		# identifiers with their wrapped keys, or sealed card numbers. Nor the row that an error is
		# about, which is in the DETAIL that terse leaves out.
		# What it says is read here, a refused password for one.
		printf "lc_messages = 'C'\n"
		printf 'log_parameter_max_length = 0\n'
		printf 'log_parameter_max_length_on_error = 0\n'
		printf 'log_error_verbosity = terse\n'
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

# pg_rm <directory>...: as the one it belongs to.
pg_rm() { for pr_d in "$@"; do as_owner_of "$(dirname "${pr_d:?}")" rm -rf "$pr_d"; done; }

# pg_conf_d <directory>: a cluster's conf.d, which is postgres's like all of its settings.
pg_conf_d() {
	pcd_u=$(dirname "$1")
	as_owner_of "$pcd_u" mkdir -p "$1"
	# An earlier install made it when pg_createcluster had not, as root. By what is really in that place.
	[ "$(stat -c %u "$1" 2>/dev/null)" != 0 ] || (cd -P "$1" && [ "$(pwd -P)" = "$1" ] && chown --reference=.. .)
	as_owner_of "$pcd_u" chmod 0755 "$1"
}

# pg_create_primary <cluster> <port> <replication password> [standby cidr]
#
# A standby on another host is the deployment worth testing: it is what a real
# failover plan looks like, and it is the hop every synchronous commit waits
# for. The cidr says where that standby may connect from; without one the pair
# is local and only loopback is allowed.
pg_create_primary() {
	cluster=$1 port=$2 replpass=$3 standby_cidr=${4:-}
	pg_begin_again "$cluster" "$port"
	if ! pg_lsclusters -h | awk '{print $1, $2}' | grep -q "^$PG_VERSION $cluster$"; then
		pg_createcluster "$PG_VERSION" "$cluster" -p "$port" >/dev/null
	fi
	pg_tune "$cluster" primary
	pg_heal "$cluster"
	# Before its first start: pg_createcluster points a cluster at the distribution's own
	# certificate (ssl-cert-snakeoil), which a cut in the package step can leave empty, and
	# nothing makes that again. No cluster here starts on it.
	pg_tls "$cluster"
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
	pg_in_force "$cluster"
	# Created if absent, and its password set every time. A cluster that
	# survives a re-run keeps the role from the previous one, whose password no
	# longer matches what the standby was given — which looks exactly like a
	# pg_hba problem and is not one. The password goes in on stdin, never as an
	# argument, because a psql command line is visible in ps.
	pg_own "$port" "-qtAc \"SELECT 1 FROM pg_roles WHERE rolname='replicator'\"" | grep -q 1 ||
		printf "CREATE ROLE replicator WITH REPLICATION LOGIN;\n" | pg_own "$port" "-q -v ON_ERROR_STOP=1" >/dev/null
	scram=$(pg_scram "$replpass") || exit 1
	printf "ALTER ROLE replicator WITH REPLICATION LOGIN PASSWORD '%s';\n" "$scram" |
		pg_own "$port" "-q -v ON_ERROR_STOP=1" >/dev/null
	pg_own "$port" "-qtAc \"SELECT 1 FROM pg_replication_slots WHERE slot_name='standby1'\"" | grep -q 1 ||
		pg_own "$port" "-qtAc \"SELECT pg_create_physical_replication_slot('standby1', true)\"" >/dev/null
}

# pg_own <port> <psql arguments>: a statement of the installer's own. It does not wait for
# the standby, which may not be there. The setting that makes a vault's commits wait stays
# as it is: taken away, it would let a commit that waits at this moment report success.
# pg_scram <password>: what Postgres itself keeps of it, which logs nobody in. The text of a statement
# can get into the server's log and into pg_stat_statements, so no password is ever in one. These
# passwords are the installer's own, in hex, so there is nothing to normalise in them. To be made
# before the statement: inside of it, a failure would only end the subshell, and send none.
pg_scram() {
	ps_v=$(printf '%s' "$1" | perl -MDigest::SHA=hmac_sha256,sha256 -MMIME::Base64 -e 'local $/; my $p = <STDIN>;
		open(my $r, "<:raw", "/dev/urandom") or die "$!\n"; read($r, my $s, 16) == 16 or die "no random bytes\n";
		my $u = hmac_sha256($s . pack("N", 1), $p); my $k = $u; for (2 .. 4096) { $u = hmac_sha256($u, $p); $k ^= $u }
		my $b = sub { encode_base64($_[0], "") };
		print "SCRAM-SHA-256\$4096:", $b->($s), "\$", $b->(sha256(hmac_sha256("Client Key", $k))), ":", $b->(hmac_sha256("Server Key", $k))') &&
		[ -n "$1" ] && [ -n "$ps_v" ] || fail "the verifier of a database password could not be made (above). Nothing was changed. It needs Digest::SHA and MIME::Base64, which are in the package perl: apt-get install perl"
	printf '%s\n' "$ps_v"
}
pg_own() { su postgres -c "PGOPTIONS='-c synchronous_commit=local -c search_path=pg_catalog' psql -X -p $1 $2"; }

# A vault opens once: its service starts for the first time, and takes people or cards.
# Everything that service needs is there before, and is on the disk: a power cut before
# that moment loses nothing, as nobody has been answered, and the next install begins the
# database again. /etc/xogta/opening-<vault> is there until then.

# vault_opening <vault> <file>: at the start of a role. The mark is made on a host that never
# had this vault: no database of it, nor that file, which holds its keys.
vault_opening() {
	[ ! -e "/etc/xogta/restoring-$1" ] || fail "a restore of $1 to this host was cut short; run estate.sh restore $1 again, and then this"
	[ ! -e "/etc/xogta/opening-$1" ] || return 0
	vo_l=""; [ -z "$(command -v pg_lsclusters)" ] || vo_l=$(pg_lsclusters -h) || fail "$(list_fails). So whether this host has the database of $1 is not known; nothing was changed"
	if ! printf '%s\n' "$vo_l" | awk '{ print $2 }' | grep -qx "$1"; then
		[ -e "$2" ] || put_file "/etc/xogta/opening-$1" 0600 </dev/null
	fi
}
# vault_opens <vault>: the last thing before its service starts.
vault_opens() {
	vo_t=$(date +%s)
	sync
	rm -f "/etc/xogta/opening-$1"
	sync /etc/xogta
	say "everything on this host is on its disk ($(($(date +%s) - vo_t)) s)"
}
# pg_stop_now <cluster>: stops it at once, without a shutdown checkpoint. Not through
# pg_ctlcluster as root alone: under systemd that hands over to "systemctl stop" and drops
# the mode, and the unit then stops the cluster cleanly. systemd is told afterwards, so that
# it can be started again.
pg_stop_now() {
	pg_ctlcluster --skip-systemctl-redirect "$PG_VERSION" "$1" stop -m immediate >/dev/null 2>&1 || true
	if [ -d /run/systemd/system ]; then
		timeout -k 5 90 systemctl stop "postgresql@$PG_VERSION-$1" >/dev/null 2>&1 || true # its unit has an hour for that
		systemctl reset-failed "postgresql@$PG_VERSION-$1" >/dev/null 2>&1 || true
	fi
}

# pg_begin_again <vault> <port>: takes away what an install that never came to opening
# this vault left of its database.
pg_begin_again() {
	[ -e "/etc/xogta/opening-$1" ] || return 0
	[ -e "/etc/postgresql/$PG_VERSION/$1" ] || [ -e "/var/lib/postgresql/$PG_VERSION/$1" ] || [ -e "$(pg_place "$1")" ] || [ -e "$(pg_place "$1").moving" ] || return 0
	ba_facts=$(pg_facts "$1") ba_said="it was not asked"
	! printf '%s\n' "$ba_facts" | grep -qx kind=unread ||
		fail "an earlier install stopped before $1 was opened, and what its database holds could not be read: $(printf '%s\n' "$ba_facts" | sed -n 's/^why=//p'). It was not touched. Run this again"
	if printf '%s\n' "$ba_facts" | grep -qx kind=primary; then
		case $1 in keyring ) set -- "$1" "$2" keyring subject retained_copy ;; * ) set -- "$1" "$2" tokenization vault pan_index ;; esac
		ba_said=$(holds_rows "$@" 2>&1) && fail "$1 on this host has rows, and /etc/xogta/opening-$1 says that it was never opened. It was not touched. If it is a vault in use, remove that file, and run this again"
	fi
	say "an earlier install stopped before $1 was opened; its database is begun again"
	pg_stop_now "$1"
	# Removed only when it said that it has no rows. Any other does not start, and nobody was
	# ever answered from it; its files stay beside the new one all the same.
	[ -z "$ba_said" ] || pg_set_aside "$1"
	pg_dropcluster "$PG_VERSION" "$1" >/dev/null 2>&1 || true
	pg_rm "/var/lib/postgresql/${PG_VERSION:?}/$1" "/etc/postgresql/${PG_VERSION:?}/$1" "$(pg_place "$1")" "$(pg_place "$1").moving"
}

# given_up <how long>: sleeps, and ends this role when estate.sh says that the role it
# waits for, the other half of OF_VAULT, has failed.
given_up() {
	sleep "$1"
	[ -z "${OF_VAULT:-}" ] || [ ! -e "/run/xogta/failed-$OF_VAULT" ] || fail "$(cat "/run/xogta/failed-$OF_VAULT")"
}

# ------------------------------------------------------------ a vault's two sides --
#
# What estate.sh decides whose vault it is by (pair_state there, test/pair-states.txt):
# what the files of each side say, up or down, and never a note of an earlier run.

# pg_data_of <cluster>: its data directory, by the name the disk has it under.
pg_data_of() { readlink -f "$(pg_lsclusters -h | awk -v v="$PG_VERSION" -v c="$1" '$1 == v && $2 == c { print $6 }')"; }
pg_port_of() { pg_lsclusters -h | awk -v v="$PG_VERSION" -v c="$1" '$1 == v && $2 == c { print $3 }'; }
# pg_place <cluster>: where its files are. A copy of the other side is made beside it, as
# <place>.cloning, and gets its name when it is whole: a copy cut short is known by that.
# list_fails: why there is no list of clusters.
list_fails() { echo "pg_lsclusters fails: $(pg_lsclusters -h 2>&1 >/dev/null | tail -n 1 | cut -c1-200)"; }
pg_place() { echo "${PG_DATA_ROOT:-/srv/pg}/postgresql/$PG_VERSION/$1"; }

# lsn <position>: a WAL position, 0/3000148, as text that sorts as it counts.
lsn() { printf '%08X%08X' "0x${1%/*}" "0x${1#*/}"; }
# later <position> <position>: the further one.
later() { if [ "$(printf '%s\n%s\n' "$(lsn "$1")" "$(lsn "$2")" | sort | tail -n 1)" = "$(lsn "$1")" ]; then echo "$1"; else echo "$2"; fi; }

# With what it says beside it: that the file is damaged is a warning, on stderr from 17 on.
pg_control() { su postgres -c "/usr/lib/postgresql/$PG_VERSION/bin/pg_controldata '$1'" 2>&1; }
pg_seg_size() { pg_control "$1" | awk '/^Bytes per WAL segment:/ { print $NF; ok = 1 } END { exit !ok }'; }
# pg_history <data directory> [<timeline>]: "<timeline> <position>" for each timeline it left, and where, on its way to
# that one, or to the last that there is.
pg_history() {
	if [ -n "${2:-}" ]; then hi_f=$1/pg_wal/$(printf '%08X.history' "$2"); [ -e "$hi_f" ] || hi_f=""
	else hi_f=$(find "$1/pg_wal" -maxdepth 1 -name '*.history' 2>/dev/null | sort | tail -n 1); fi
	[ -z "$hi_f" ] || awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9A-F]+\/[0-9A-F]+$/ { print $1, $2 }' "$hi_f"
}

# pg_facts <cluster>: what this host has of a vault, one NAME=value to a line.
#   kind      none, primary, standby, away (listed, and its files are not there), damaged,
#             unclear, or unread: something here failed that was to tell, which says nothing
#   why       of a kind that is none of the first three
#   opened    no: an install that never came to opening this vault
#   up        yes or no
#   sys tl end did   its database, timeline, the end of its WAL, and how far its rows are
#   hist      the timelines it left, as 1@0/5000000,2@...
#   was sums  of one that lacks rows it had: database@timeline@position, and the last of its log then (pg_judge)
#   judged    yes, when it was to be promoted, and that did not come to its end (pg_judge)
#   log       ok, lost (it answers with rows whose log is gone or was written over), or unknown
#   gone      the first file that is missing in that log, or is short
#   startable no, and startwhy
#   read      whether that is from all of its log since its checkpoint, or from the end of it
#   last      the time of its last transaction, or of its last checkpoint
#   follows   streaming, paused or no, of a standby that is up
#   slot      how far a standby had confirmed, of a primary that is up
# A cluster that runs is asked again before anything but "it is as it should be" is said of
# it: Postgres removes, renames and makes log files at any moment, and it may be starting.
pg_facts() {
	pf_1=$(pg_facts_now "$1")
	case "$(printf '%s\n' "$pf_1" | xargs) " in
		*" log=lost "* | *" log=unknown "* | *" follows=unknown "* | *"kind=damaged "* | *"kind=unread "* ) case $pf_1 in *up=yes* ) sleep 1; pf_1=$(pg_facts_now "$1") ;; esac ;;
	esac
	printf '%s\n' "$pf_1"
}
pg_facts_now() {
	[ ! -e "/etc/xogta/opening-${1%_standby}" ] || echo opened=no
	if ! command -v pg_lsclusters >/dev/null 2>&1; then echo kind=none; return; fi
	ft_l=$(pg_lsclusters -h) || { printf 'kind=unread\nwhy=%s\n' "$(list_fails)"; return; }
	ft_l=$(printf '%s\n' "$ft_l" | awk -v c="$1" '$2 == c { print $1, $3, $4, $6 }')
	if [ -d "$(pg_place "$1").cloning" ]; then printf 'kind=none\nwhy=a copy that was cut short\n'; return; fi
	if [ -z "$ft_l" ]; then echo kind=none; return; fi
	if [ "$(printf '%s\n' "$ft_l" | wc -l)" -ne 1 ] || [ "${ft_l%% *}" != "$PG_VERSION" ]; then
		printf 'kind=unclear\nwhy=it has a cluster of that name of another Postgres version than %s, or two\n' "$PG_VERSION"; return
	fi
	case $ft_l in *" online"* ) ft_up=yes ;; * ) ft_up=no ;; esac
	echo "up=$ft_up"
	ft_d=$(readlink -f "${ft_l##* }") || ft_d=""
	ft_p=${ft_l#* }; [ "$ft_up" = yes ] || ft_p=""
	pg_dir_facts "$ft_d" "${ft_p%% *}" "$1"
	if [ ! -d "$ft_d" ] && ft_s=$(pg_copies | grep "/$1\.stale-" | tail -n 1) && [ -n "$ft_s" ]; then
		printf 'why=its data directory is not there. %s is beside it: a copy that was cut short had set it aside. If no disk is missing, run pg_dropcluster %s %s on this host\n' "$ft_s" "$PG_VERSION" "$1"
	fi
}
# pg_dir_facts <data directory> [<port, if it is up>] [<cluster>]
pg_dir_facts() {
	if [ ! -d "$1" ] || [ -z "$(ls -A "$1")" ]; then
		printf 'kind=away\nwhy=its data directory is empty or not there, as when its disk is not mounted\n'; return
	fi
	df_unread() { printf 'kind=unread\nwhy=%s\n' "$1"; }
	df_ok=yes df_bad="" df_maps=""
	df_ctl=$(pg_control "$1") || df_ok=no
	[ ! -d "$1/base" ] || df_maps=$(cd "$1" && find base -mindepth 2 -maxdepth 2 \( -name PG_VERSION -o -name pg_filenode.map \)) || { df_unread "its files could not be listed"; return; }
	for df_f in PG_VERSION global/pg_control global/pg_filenode.map $df_maps; do
		[ -s "$1/$df_f" ] || df_bad="$df_f is empty or gone"
	done
	case $df_ctl in *"checksum does not match"* ) df_bad=${df_bad:-"global/pg_control cannot be read"} ;; esac
	# A file that is short is damaged. When it is whole and pg_controldata fails, that says nothing.
	if [ -z "$df_bad" ] && [ "$df_ok" = no ]; then
		[ "$(stat -c %s "$1/global/pg_control")" != 8192 ] || { df_unread "pg_controldata fails: $(printf '%s\n' "$df_ctl" | tail -n 1)"; return; }
		df_bad="global/pg_control cannot be read"
	fi
	df_rc=0
	# One that was judged, and has not replayed as far since, as after a restart: by all of its log.
	df_was=""; [ -z "${3:-}" ] || df_was=$(pg_judged "$3" did)
	[ -z "$df_was" ] || pg_reached "${2:-0}" "$df_was" || LOST_PRIMARY="" LOG_END=""
	[ -n "$df_bad" ] || pg_log "$1" "${2:-}" || df_rc=$?
	case $df_rc in 0 ) ;; 2 ) df_unread "its log could not be read: $lg_why"; return ;; * ) df_bad="how far it goes could not be read" ;; esac
	if [ -n "$df_bad" ]; then printf 'kind=damaged\nwhy=its data directory is damaged: %s\n' "$df_bad"; return; fi
	if [ -n "${3:-}" ]; then
		df_lacks=$(pg_lacks "$3" "$1" "${2:-}") || { df_unread "it does not say on which timeline it is"; return; }
		if [ -n "$df_lacks" ]; then printf 'kind=damaged\nwhy=it %s\nwas=%s@%s@%s\nsums=%s\n' "$df_lacks" "$(pg_judged "$3" sys)" "$(pg_judged "$3" tl)" "$df_was" "$(pg_judged "$3" sum | paste -sd, -)"; return; fi
		[ -z "$df_was" ] || echo judged=yes
	fi
	printf '%s\n' "$df_ctl" | sed -n -e 's/^Database system identifier: */sys=/p' -e 's/^Bytes per WAL segment: */seg=/p' -e 's/^Database cluster state: */state=/p'
	echo "read=$lg_read"; echo "tl=$lg_tl"; echo "end=$(later "$lg_end" "$lg_did")"; echo "did=$lg_did"
	echo "hist=$(pg_history "$1" "$lg_tl" | tr ' ' @ | paste -sd, -)"
	df_last=$lg_last
	[ -n "$df_last" ] || df_last=$(TZ=UTC date -d "$(printf '%s\n' "$df_ctl" | sed -n 's/^Time of latest checkpoint: *//p')" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)
	echo "last=${df_last:-unknown} UTC"
	df_ask() { su postgres -c "psql -d postgres -p $2 -Atqc \"$1\"" 2>/dev/null || true; }
	if [ -e "$1/standby.signal" ]; then
		echo kind=standby
		df_rc=0; pg_promotable "$1" "${2:-}" || df_rc=$?
		case $df_rc in 0 ) echo log=ok ;; 1 )
				echo log=lost
				[ "$lg_was" != "$lg_tl" ] || df_f=$(pg_has_segments "$1" "$lg_tl" $((0x$(lsn "$lg_redo") / sf_size)) $(((0x$(lsn "$lg_did") - 1) / sf_size))) || echo "gone=$df_f" ;; * ) echo log=unknown ;; esac
		if pg_startable "$1" "${3:-}"; then echo startable=yes; else printf 'startable=no\nstartwhy=%s\n' "$fo_why"; fi
		if [ -n "${2:-}" ]; then
			# One that cannot be asked has not said "no".
			df_f=$(su postgres -c "psql -d postgres -p $2 -Atqc \"SELECT CASE WHEN pg_is_wal_replay_paused() THEN 'paused' WHEN (SELECT status FROM pg_stat_wal_receiver) = 'streaming' THEN 'streaming' ELSE 'no' END\"" 2>&1) && df_f=$(printf '%s\n' "$df_f" | tail -n 1) || df_f="failed: $(printf '%s\n' "$df_f" | grep -v '^$' | tail -n 1 | cut -c1-200)"
			case $df_f in paused | streaming | no ) echo "follows=$df_f" ;; * ) printf 'follows=unknown\nfollowswhy=%s\n' "$df_f" ;; esac
			echo "address=$(df_ask "SELECT CASE current_setting('primary_conninfo') WHEN '' THEN 'none' ELSE 'set' END" "$2")"
		fi
	else
		echo kind=primary
		[ -z "${2:-}" ] || echo "attached=$(df_ask "SELECT sync_state FROM pg_stat_replication WHERE application_name = 'standby1' AND state = 'streaming'" "$2" | head -n 1)"
		[ -z "${2:-}" ] || echo "slot=$(df_ask "SELECT restart_lsn FROM pg_replication_slots WHERE slot_name = 'standby1'" "$2")"
	fi
}

# pg_timeline <data directory> <its control file>: "<timeline> <position>": the one that its log is
# on, and where to read it from: from its last checkpoint, or, when it went on to a newer
# timeline since, from where that one begins. 1 when the control file does not say, and 2, with
# why, when its log could not be read.
# The files of a later timeline can be left from a promotion that a crash took back. So a primary that runs, by its port, is
# asked. One that is stopped goes where PostgreSQL would: no further than its control file says, and only a standby goes on
# to the last that there is.
pg_timeline() {
	pt_tl=$(printf '%s\n' "$2" | sed -n "s/^Latest checkpoint's TimeLineID: *//p") pt_at=$(printf '%s\n' "$2" | sed -n "s/^Latest checkpoint's REDO location: *//p")
	[ -n "$pt_tl" ] && [ -n "$pt_at" ] || return 1
	pt_is=""; [ -z "${3:-}" ] || pt_is=$(su postgres -c "psql -d postgres -p $3 -Atqc \"SELECT ('x' || substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8))::bit(32)::int WHERE NOT pg_is_in_recovery()\"" 2>/dev/null) || pt_is=""
	if [ -n "$pt_is" ]; then
		[ "$pt_is" = "$pt_tl" ] || { pt_at=$(pg_history "$1" "$pt_is" | sed -n '$s/^[0-9]* //p'); [ -n "$pt_at" ] || return 1; }
		echo "$pt_is $pt_at"; return 0
	fi
	pt_last=$(printf '%s\n' "$2" | sed -n "s/^Min recovery ending loc's timeline: *//p"); pt_last=${pt_last:-0}
	if [ -e "$1/standby.signal" ]; then pt_last=4294967295; ! as_owner_of "$1" grep -qs "^$PG_THIS_TIMELINE\$" "$1/postgresql.auto.conf" || pt_last=0; fi
	for pt_h in $(find "$1/pg_wal" -maxdepth 1 -name '*.history' 2>/dev/null | sort -r); do
		pt_t=$(printf '%d' "0x$(basename "$pt_h" .history)")
		[ "$pt_t" -gt "$pt_tl" ] || break
		[ "$pt_t" -le "$pt_last" ] || continue
		pt_from=$(awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9A-F]+\/[0-9A-F]+$/ { at = $2 } END { print at }' "$pt_h")
		pt_rc=0; pg_wal_dump "$1" "$pt_t" "$pt_from" -n 1 >/dev/null || pt_rc=$?
		case $pt_rc in 0 ) echo "$pt_t $pt_from"; return 0 ;; 1 ) printf '%s\n' "$wd_why" | tail -n 1; return 2 ;; esac
	done
	echo "$pt_tl $pt_at"
}

# pg_log <data directory> [<port, if it is up>]: reads its log once, from its last checkpoint
# on, for all that pg_dir_facts and pg_promotable ask about it. There can be tens of GB, and when
# a primary's host is lost the vault is down meanwhile.
#   lg_tl lg_from       the timeline, and where the reading began
#   lg_end lg_did       the end of the last WAL it holds, and how far its data is. They are two
#                       questions, as a primary brought back from an older image writes its own
#                       WAL over what its standby has replayed: the first can then be behind the
#                       second, or be of the other history
#   lg_was lg_redo lg_cp   its last checkpoint; lg_iscp: whether the log has that one there
#   lg_leads            whether the records lead to lg_did
#   lg_last             the time of the last commit in it
#   lg_time lg_late     the time of the last transaction that a standby which is up replayed, and
#                       "after" when that is later than its checkpoint for certain; lg_asked is no
#                       when it did not say. lg_has: whether the log has it
#   lg_read             end, when only the end of it was read, and else all
# With LOST_PRIMARY=yes, of a standby that runs and whose primary is lost, only the end is read, if
# that proves enough. A promotion needs no more: it has replayed the rest (see pg_judge). Each
# segment since its checkpoint has to be there, whole by its size. The records have to
# lead from the segment before to where it is, and to all that it received, with its last
# transaction among them. Else, and for whatever is restarted, it is all of it.
# What this does not see is a segment that is there and damaged inside. As long as that server goes on nobody needs it.
# With LOG_END=yes, for verify, the same of a standby that runs, by the same proof; and of a primary that runs from the
# segment before where it is, as it says itself how far that is.
# 1 when its control file does not say, and 2, with lg_why, when its log could not be read.
pg_log() {
	lg_ctl=$(pg_control "$1") || return 1
	lg_of() { printf '%s\n' "$lg_ctl" | sed -n "s/^$1: *//p"; }
	lg_was=$(lg_of "Latest checkpoint's TimeLineID") lg_cp=$(lg_of 'Latest checkpoint location') lg_redo=$(lg_of "Latest checkpoint's REDO location")
	lg_did=0/0 lg_now="" lg_time="" lg_late="" lg_asked=yes lg_read=all
	[ -n "$lg_was" ] && [ -n "$lg_cp" ] && [ -n "$lg_redo" ] || return 1
	if [ "$(lg_of "Min recovery ending loc's timeline")" = "$lg_was" ]; then lg_did=$(lg_of 'Minimum recovery ending location'); fi
	# Before the log is read, so that it has all that is said here.
	if [ -n "${2:-}" ]; then
		lg_up=$(su postgres -c "psql -d postgres -p $2 -Atqc 'SELECT pg_last_wal_replay_lsn()'" 2>/dev/null) || lg_up=""
		[ -z "$lg_up" ] || lg_did=$(later "$lg_did" "$lg_up")
		# A primary that is up says how far it is. What is read from its files can be short: right
		# after a copy was made of it, its last segment has ended and the next is not there yet.
		lg_now=$(su postgres -c "psql -d postgres -p $2 -Atqc 'SELECT CASE WHEN NOT pg_is_in_recovery() THEN pg_current_wal_flush_lsn() END'" 2>/dev/null) || lg_now=""
		lg_time=$(su postgres -c "psql -d postgres -p $2 -Atq" 2>/dev/null <<-'SQL'
			SELECT to_char(pg_last_xact_replay_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') || '|' ||
			       CASE WHEN pg_last_xact_replay_timestamp() < checkpoint_time + interval '2 seconds' THEN 'near' ELSE 'after' END
			  FROM pg_control_checkpoint() WHERE pg_last_xact_replay_timestamp() IS NOT NULL
		SQL
		) || lg_time="" lg_asked=no
		lg_late=${lg_time#*|} lg_time=${lg_time%|*}
	fi
	lg_rc=0; lg_tl=$(pg_timeline "$1" "$lg_ctl" "${2:-}") || lg_rc=$?
	[ "$lg_rc" = 0 ] || { lg_why=$lg_tl; return "$lg_rc"; }
	lg_from=${lg_tl#* } lg_tl=${lg_tl%% *}
	if [ -n "${LOST_PRIMARY:-}${LOG_END:-}" ] && [ -n "${2:-}" ] && [ "$lg_was" = "$lg_tl" ] && sf_size=$(pg_seg_size "$1"); then
		lg_n=$((0x$(lsn "${lg_now:-$lg_did}") / sf_size - 1)); [ "$lg_n" -ge 1 ] || lg_n=1
		if pg_has_segments "$1" "$lg_tl" $((0x$(lsn "$lg_redo") / sf_size)) "$lg_n" >/dev/null; then
			lg_n=$((lg_n * sf_size)); lg_near=$(later "$lg_from" "$(printf '%X/%X' $((lg_n / 4294967296)) $((lg_n % 4294967296)))")
			if [ -n "$lg_now" ]; then
				if pg_wal_read "$1" "$lg_tl" "$lg_near"; then lg_read=end; lg_end=$(later "$(later "$lg_cp" "$lg_end")" "$lg_now"); return 0; fi
			elif [ -n "$lg_time" ] && lg_got=$(su postgres -c "psql -d postgres -p $2 -Atqc 'SELECT pg_last_wal_receive_lsn() WHERE pg_is_in_recovery()'" 2>/dev/null) && [ -n "$lg_got" ] &&
				pg_wal_read "$1" "$lg_tl" "$lg_near" && [ "$lg_leads/$lg_has" = yes/yes ] &&
				[ "$(lsn "$(later "$lg_end" "$lg_got")")" = "$(lsn "$lg_end")" ] && pg_reached "$2" "$lg_did"; then lg_read=end; return 0; fi
		fi
	fi
	pg_wal_read "$1" "$lg_tl" "$lg_from" || return 2
	lg_end=$(later "$(later "$lg_cp" "$lg_end")" "${lg_now:-0/0}")
}
# pg_position <data directory>: "<timeline> <received> <replayed>", of pg_log.
pg_position() {
	pg_log "$1" "${2:-}" || { lg_rc=$?; echo "${lg_why:-}"; return "$lg_rc"; }
	echo "$lg_tl $lg_end $lg_did"
}

# pg_wal_dump <data directory> <timeline> <position> [<option>...]: its records from there.
# 0 when pg_waldump read all that was asked for. 2 when the log ends before that, as it does
# for one that is not told where to stop. 1 when it failed, which says nothing about the log.
# wd_why is what it said.
pg_wal_dump() {
	wd_d=$1/pg_wal wd_t=$2 wd_s=$3 wd_links=""; shift 3
	wd_rc=0; pg_wal_dump_in "$@" || wd_rc=$?
	# It learns the segment size from any file there, the first that the disk lists. That can be
	# one which Postgres made for later, and filled with zeros. Then only from the others.
	case $wd_rc/$wd_why in 0/* ) return 0 ;; *"invalid WAL segment size"* | *"could not read file"*": read "* )
		wd_links=$(mktemp -d) && perl -e 'my ($d, $to) = @ARGV; opendir(D, $d) or die "$d: $!\n";
			for my $n (grep { /^[0-9A-F]{24}$/ } readdir(D)) {
				open(my $f, "<:raw", "$d/$n") or next; my $got = read($f, my $b, 8192);
				symlink("$d/$n", "$to/$n") or die "$to: $!\n" if defined $got && $got == 8192 && substr($b, 0, 2) ne "\0\0" }' "$wd_d" "$wd_links" ||
			{ wd_why="a directory of links in ${TMPDIR:-/tmp} could not be made"; rm -rf "$wd_links"; return 1; }
		chmod 0755 "$wd_links"; wd_d=$wd_links wd_rc=0; pg_wal_dump_in "$@" || wd_rc=$?
		rm -rf "$wd_links" ;;
	esac
	[ "$wd_rc" != 0 ] || return 0
	case $wd_why in *"error in WAL record at"* | *"could not find file"* | *"could not find a valid record after"* ) return 2 ;; esac
	return 1
}
pg_wal_dump_in() {
	{ wd_why=$(su postgres -c "LC_ALL=C TZ=UTC /usr/lib/postgresql/$PG_VERSION/bin/pg_waldump -p '$wd_d' -t $wd_t -s $wd_s $*" 2>&1 >&3 3>&-); } 3>&1
}
# In a pipe that status is lost. This line then stands for a 1.
WAL_UNREAD="pg_waldump failed"
# pg_wal_read <data directory> <timeline> <position>: the log from there on, for pg_log: lg_end,
# lg_iscp, lg_leads, lg_has and lg_last. Each record names the one before it, so that the reading
# ends where the log of another history was written over this one. The end is counted from the last
# record's own length: pg_waldump does not say it when it falls on the end of a page.
pg_wal_read() {
	lg_why="pg_controldata does not say the size of a segment"; wr_size=$(pg_seg_size "$1") || return 1
	wr_out=$({
		pg_wal_dump "$1" "$2" "$3" || [ $? = 2 ] || echo "$WAL_UNREAD (exit $wd_rc) $(printf '%s\n' "$wd_why" | tail -n 1)"
	} | awk -v no="$WAL_UNREAD" -v size="$wr_size" -v did="$lg_did" -v ckpt="$lg_cp" -v redo="$lg_redo" -v time="${lg_time:-none} UTC" '
		function hex(h, i, n) { n = 0; for (i = 1; i <= length(h); i++) n = n * 16 + index("0123456789ABCDEF", substr(h, i, 1)) - 1; return n }
		function full(p, i) { i = index(p, "/"); return substr(p, 1, i) substr("0000000", length(p) - i) substr(p, i + 1) }
		BEGIN {
			ckpt = full(ckpt); redo = full(redo); did = full(did); want[did]
			# At the start of a page a record begins after the header of the page.
			if (hex(substr(did, length(did) - 3)) % 8192 == 0) { want[substr(did, 1, length(did) - 2) "18"]; want[substr(did, 1, length(did) - 2) "28"] }
			is = leads = has = "no"
		}
		index($0, no) == 1 { print; bad = 1; exit }
		{
			i = index($0, ", lsn: "); if (!i) next
			at = substr($0, i + 7, 20); at = substr(at, 1, index(at, ",") - 1); if (length(at) - index(at, "/") < 8) at = full(at)
			last = $0
			if (at in want) leads = "yes"
			if (at == ckpt && match($0, /desc: CHECKPOINT_[A-Z]* redo [0-9A-F]+\/[0-9A-F]+;/)) {
				i = substr($0, RSTART, RLENGTH - 1); sub(/.* /, "", i); if (full(i) == redo) is = "yes"
			}
			if (substr($0, 1, 17) == "rmgr: Transaction") {
				if (index($0, " " time)) has = "yes"
				if (match($0, /desc: COMMIT [-0-9]+ [0-9:]+/)) commit = substr($0, RSTART + 13, RLENGTH - 13)
			}
		}
		END {
			if (bad) exit
			pos = 0
			if (last != "") {
				len = last; sub(/^.*len \(rec\/tot\): *[0-9]+\/ */, "", len); len += 0; turn = last ~ /^rmgr: XLOG .*desc: SWITCH/
				split(at, p, "/"); pos = hex(p[1]) * 4294967296 + hex(p[2])
				while (len > 0) {
					if (pos % 8192 == 0) pos += (pos % size == 0) ? 40 : 24
					room = 8192 - pos % 8192; if (room > len) room = len
					pos += room; len -= room
				}
				if (pos % 8) pos += 8 - pos % 8
				if (turn && pos % size) pos += size - pos % size
			}
			end = sprintf("%X/%X", int(pos / 4294967296), pos % 4294967296); if (full(end) in want) leads = "yes"
			print end, is, leads, has, commit
		}')
	case $wr_out in "$WAL_UNREAD"* | "" ) lg_why=${wr_out#"$WAL_UNREAD"}; return 1 ;; esac
	read -r lg_end lg_iscp lg_leads lg_has lg_last <<-EOF
		$wr_out
	EOF
}

# pg_seg_file <data directory> <timeline> <number>: a segment of its WAL, if it has it.
# FORK_KEPT is what pg_keep_fork kept.
pg_seg_file() {
	sf_n=$(printf '%08X%08X%08X' "$2" $(($3 / (4294967296 / sf_size))) $(($3 % (4294967296 / sf_size))))
	for sf_f in "$1/pg_wal/$sf_n" "$1/pg_wal/$sf_n.partial" "$1/$FORK_KEPT/$sf_n"; do
		if [ -f "$sf_f" ]; then echo "$sf_f"; return 0; fi
	done
	return 1
}
FORK_KEPT=xogta-fork
# pg_has_segments <data directory> <timeline> <first> <last>: whether each of them is in its log, by name and size. It says which is not.
pg_has_segments() {
	perl -e 'my ($d, $tl, $n, $to, $size) = @ARGV; my $per = 4294967296 / $size;
		for (; $n <= $to; $n++) { my $f = sprintf("%s/pg_wal/%08X%08X%08X", $d, $tl, int($n / $per), $n % $per); -f $f && -s _ == $size or print(substr($f, -24)), exit 1 }' "$1" "$2" "$3" "$4" "$sf_size"
}

# pg_keep_fork <data directory>: keeps the end of the timeline that a promotion left. The
# old primary may come back when Postgres has long removed it, and by it the two are seen
# to be one history.
pg_keep_fork() {
	kf_h=$(pg_history "$1" | tail -n 1); [ -n "$kf_h" ] || return 0
	sf_size=$(pg_seg_size "$1"); kf_n=$(((0x$(lsn "${kf_h#* }") - 1) / sf_size))
	as_owner_of "$1" rm -rf "${1:?}/$FORK_KEPT"; as_owner_of "$1" install -d -m 0700 "$1/$FORK_KEPT"
	for kf_s in $((kf_n - 1)) "$kf_n"; do
		if kf_f=$(pg_seg_file "$1" "${kf_h% *}" "$kf_s"); then as_owner_of "$1" install -m 0600 "$kf_f" "$1/$FORK_KEPT/$(basename "$kf_f" .partial)"; fi
	done
	sync
}

# pg_wal_sums <data directory> <timeline> <position> <count>: the last segments of its WAL
# before that position, as "<number> <sha256>", the last of them up to it; and "mark" when a
# commit or a checkpoint is in them, or, when it is asked for one, a commit. A segment that
# has just begun can be the same in two histories.
pg_wal_sums() {
	sf_size=$(pg_seg_size "$1") || return 1
	ws_at=$((0x$(lsn "$3"))); ws_n=$(((ws_at - 1) / sf_size))
	ws_i=$((ws_n - $4 + 1)) ws_from=""
	ws_dir=$(mktemp -d) && mkdir "$ws_dir/pg_wal" || return 1
	[ "$ws_i" -ge 1 ] || ws_i=1
	while [ "$ws_i" -le "$ws_n" ]; do
		ws_len=$sf_size; [ "$ws_i" -ne "$ws_n" ] || ws_len=$((ws_at - ws_n * sf_size))
		if pg_seg_file "$1" "$2" "$ws_i" >/dev/null; then
			# Right after a promotion Postgres renames and removes some of them at this moment.
			ws_sum=$(pg_wal_pieces "$1" "$2" "$ws_i" 0 "$ws_len" "$ws_len") || { sleep 1; ws_sum=$(pg_wal_pieces "$1" "$2" "$ws_i" 0 "$ws_len" "$ws_len"); } ||
				{ rm -rf "$ws_dir"; return 1; }
			ws_f=$(pg_seg_file "$1" "$2" "$ws_i") || ws_f=$1
			echo "$ws_i $ws_sum"
			ln -s "$ws_f" "$ws_dir/pg_wal/$(printf '%08X%08X%08X' "$2" $((ws_i / (4294967296 / sf_size))) $((ws_i % (4294967296 / sf_size))))" || return 1
			[ -n "$ws_from" ] || ws_from=$(printf '%X/%X' $((ws_i * sf_size / 4294967296)) $((ws_i * sf_size % 4294967296)))
		else ws_from=""; fi
		ws_i=$((ws_i + 1))
	done
	chmod -R a+rX "$ws_dir"
	ws_mark=""
	[ -z "$ws_from" ] || ws_mark=$({ pg_wal_dump "$ws_dir" "$2" "$ws_from" -e "$3" || [ $? = 2 ] || echo "$WAL_UNREAD"; } |
		grep -E -m 1 "desc: (COMMIT$([ "$4" = 1 ] || echo '|CHECKPOINT_|END_OF_RECOVERY'))|^$WAL_UNREAD\$") || ws_mark=""
	rm -rf "$ws_dir"
	case $ws_mark in "" ) ;; "$WAL_UNREAD" ) echo "$WAL_UNREAD" >&2; return 1 ;; * ) echo mark ;; esac
}
# pg_wal_list <data directory> <timeline> <segment number>: where each of its records begins.
pg_wal_list() {
	sf_size=$(pg_seg_size "$1") || return 1
	wl_at=$(($3 * sf_size))
	{ pg_wal_dump "$1" "$2" "$(printf '%X/%X' $((wl_at / 4294967296)) $((wl_at % 4294967296)))" \
		-e "$(printf '%X/%X' $(((wl_at + sf_size) / 4294967296)) $(((wl_at + sf_size) % 4294967296)))" || [ $? = 2 ] || echo "$WAL_UNREAD"; } |
		awk -v no="$WAL_UNREAD" '$0 == no { bad = 1 } match($0, /, lsn: [0-9A-F]+\/[0-9A-F]+, prev /) { print substr($0, RSTART + 7, RLENGTH - 14) } END { exit bad }' ||
		{ echo "$WAL_UNREAD" >&2; return 1; }
}
# pg_wal_pieces <data directory> <timeline> <segment number> <offset> <length> <size>: a
# checksum of each piece of that size. The log itself does not leave the host.
pg_wal_pieces() {
	sf_size=$(pg_seg_size "$1") || return 1
	perl -MDigest::SHA=sha256_hex -e 'my ($f, $at, $len, $size) = @ARGV; open(F, "<:raw", $f) && seek(F, $at, 0) or die "$f: $!\n";
		while ($len > 0) { my $n = $size < $len ? $size : $len; my $got = read(F, my $b, $n) // die "$f: $!\n"; $got == $n or die "$f: it ends before $at + $len\n"; print substr(sha256_hex($b), 0, 20), "\n"; $len -= $n }' \
		"$(pg_seg_file "$1" "$2" "$3")" "$4" "$5" "$6"
}

# pg_tail <data directory> <timeline> <position> <end> [<port, if it is up>]: what it
# committed after that position and up to that end, on that timeline and the ones it went
# on to: "commits=<number>", or unknown when its WAL no longer reaches back, or, with why=,
# could not be read to that end; the times of the first and the last; and in wrote= how many rows of
# which table, as <database>/<file>:<rows>.
pg_tail() {
	ta_t=$2 ta_at=$3 ta_end=$4
	sf_size=$(pg_seg_size "$1") && ta_own=$(pg_control "$1") && ta_own=$(pg_timeline "$1" "$ta_own" "${5:-}") || { echo commits=unknown; return; }
	ta_own=${ta_own%% *}
	{ ta_before "$1"; ta_records "$1" && echo whole; } | awk '
		function statistics(l, r, any, size) {
			# A vacuum gives empty pages at the end of a table back; a number for a value in TOAST is taken.
			if (l ~ /^rmgr: (Standby .*|Transaction .*desc: INVALIDATION|Storage .*desc: TRUNCATE|XLOG .*desc: NEXTOID)/) return 1
			if (l !~ /^rmgr: (Heap|Heap2|Btree) /) return 0
			size = l ~ /desc: INPLACE / # how large a table is, in pg_class, and how old its rows are, in pg_database
			while (match(l, /rel [0-9]+\/[0-9]+\/[0-9]+/)) {
				split(substr(l, RSTART + 4, RLENGTH - 4), r, "/"); l = substr(l, RSTART + RLENGTH); any = 1
				if (r[3] !~ /^(2619|2696|2840|2841|3429|3430|3431|3433)$/ && !(size && r[3] ~ /^(1259|1262)$/)) return 0
			}
			return any
		}
		$0 == "whole" { whole = 1; next }
		/^why=/ { why = $0; next }
		# What Postgres commits by itself: an autovacuum analyzes a table, and writes pg_statistic, or pg_statistic_ext_data, with their TOAST tables and
		# indexes. Nobody has a row in those. A commit is only that when each record of its transaction is one of them, and none can be from before the first
		# one here: when its number is not below the one that the log said was next, after a clean stop or among those that run.
		{ tx = ""; if (match($0, /tx: +[0-9]+/)) { tx = substr($0, RSTART + 3, RLENGTH - 3) + 0 } }
		next_tx == "" && /desc: RUNNING_XACTS nextXid [0-9]/ { next_tx = $0; sub(/.*nextXid /, "", next_tx); next_tx += 0 }
		next_tx == "" && /desc: CHECKPOINT_SHUTDOWN .* xid [0-9]+:[0-9]/ { next_tx = $0; sub(/.* xid [0-9]+:/, "", next_tx); next_tx += 0 }
		/^before: / { next }
		tx && !/desc: (COMMIT|ABORT)/ { seen[tx] = 1; if (!statistics($0)) ours[tx] = 1 }
		/desc: COMMIT/ && !/desc: COMMIT_PREPARED/ && !/subxacts/ && tx && next_tx != "" && tx >= next_tx && tx - next_tx < 2147483648 && (tx in seen) && !(tx in ours) { next }
		/desc: COMMIT/ && (next_tx == "" || tx < next_tx) { early = 1 }
		/desc: COMMIT/ { n++; at = $0; sub(/.*desc: COMMIT(_PREPARED [0-9]+:)? [^0-9]*/, "", at); at = substr(at, 1, 19); if (n == 1) first = at; last = at }
		/^rmgr: Heap/ && /desc: (HOT_)?(INSERT|UPDATE|DELETE|MULTI_INSERT|HOT_UPDATE)/ && match($0, /rel [0-9]+\/[0-9]+\/[0-9]+/) {
			split(substr($0, RSTART + 4, RLENGTH - 4), r, "/"); if (r[2] < 16384 || r[3] < 16384) next
			many = 1; if (match($0, /ntuples: [0-9]+/)) many = substr($0, RSTART + 9, RLENGTH - 9)
			rows[r[2] "/" r[3]] += many
		}
		END {
			if (!whole) { print "commits=unknown"; if (why) print why; exit }
			print "commits=" n + 0; if (n) { print "first=" first; print "last=" last; if (early) print "early=yes" }
			for (k in rows) out = out (out ? "," : "") k ":" rows[k]
			if (out) print "wrote=" out
		}'
}
# ta_before <data directory>: the record before the first of them, when it is the one of a clean stop.
ta_before() {
	tb_p=$(pg_wal_dump "$1" "$ta_t" "$ta_at" -n 1 2>/dev/null | sed -n 's/.* prev \([0-9A-F]*\/[0-9A-F]*\), desc:.*/\1/p') || tb_p=""
	[ -z "$tb_p" ] || pg_wal_dump "$1" "$ta_t" "$tb_p" -n 1 2>/dev/null | sed -n '/desc: CHECKPOINT_SHUTDOWN /s/^/before: /p' || true
}
# ta_records <data directory>: the records that pg_tail counts. Nothing is written to a
# file on the way: on a full disk pg_waldump loses what it prints, and does not say so.
ta_records() {
	while :; do
		ta_to=""; [ "$ta_t" = "$ta_own" ] || ta_to=$(pg_history "$1" "$ta_own" | awk -v t="$ta_t" '$1 == t { print $2 }')
		[ -n "$ta_to" ] || [ "$ta_t" = "$ta_own" ] || return 1
		if [ "$(later "$ta_at" "${ta_to:-$ta_end}")" != "$ta_at" ]; then
			ta_f=$(pg_seg_file "$1" "$ta_t" $((0x$(lsn "$ta_at") / sf_size))) || ta_f=""
			case $ta_f in "$1/pg_wal/"* ) ;; * ) return 1 ;; esac
			if ! pg_wal_dump "$1" "$ta_t" "$ta_at" -e "${ta_to:-$ta_end}"; then
				ta_why="$(printf '%s\n' "$wd_why" | tail -n 1) (pg_waldump, exit $wd_rc)"
				# A primary that is writing a long record can end in the middle of the first one.
				case $ta_why in *"could not find a valid record after"* ) ! pg_wal_dump "$1" "$ta_t" "$ta_at" -n 1 >/dev/null || ta_why="" ;; esac
				[ -z "$ta_why" ] || { echo "why=$ta_why"; return 1; }
			fi
		fi
		[ "$ta_t" != "$ta_own" ] || return 0
		ta_t=$(pg_history "$1" "$ta_own" | awk -v t="$ta_t" 'seen { print $1; exit } $1 == t { seen = 1 }'); ta_t=${ta_t:-$ta_own} ta_at=$ta_to
	done
}

# pg_promotable <data directory> [<port, if it is up>]: after pg_log, whether the standby here still has
# the WAL that it replayed. To promote it, and to start it again, Postgres reads the last of
# that once more. A primary brought back from an older image sends its own WAL, and the
# standby writes it over what it had: it goes on answering with all its rows, and neither a
# promotion nor a restart brings them back. 0 yes, 1 no, 2 it could not be told.
pg_promotable() {
	[ "$lg_read" != end ] || return 0 # and pg_log has proved the end of it
	sf_size=$(pg_seg_size "$1") || return 2
	pr_past() { [ "$(later "$lg_did" "$1")" != "$1" ]; } # it has replayed more than up to there
	if [ "$lg_was" = "$lg_tl" ]; then
		# From its own last checkpoint. What the log has there has to be that one.
		for pr_at in "$lg_redo" "$lg_cp"; do pg_seg_file "$1" "$lg_tl" $((0x$(lsn "$pr_at") / sf_size)) >/dev/null || return 2; done # it is gone
		[ "$lg_iscp" = yes ] || return 1
		! pr_past "$lg_cp" || [ "$lg_leads" = yes ] || return 1
	elif pr_past "$lg_from"; then [ "$lg_leads" = yes ] || return 1 # it went on to another timeline since
	elif pr_past "$lg_cp"; then
		( pg_wal_read "$1" "$lg_was" "$lg_cp" || exit 2; [ "$lg_leads" = yes ] ) || return $?
	fi
	# When the other history left this one after that checkpoint, its log leads on from there
	# too, and a record of it can end at that place by chance. Its transactions do not have the
	# times of the ones replayed. So the last of these has to be there.
	[ -n "${2:-}" ] || return 0
	if [ "$lg_asked" = no ]; then
		# One that is starting or ending has only what its files say. Any other may hold more.
		case $(su postgres -c "psql -d postgres -p $2 -Atqc 'SELECT 1'" 2>&1) in
			*"starting up"* | *"not yet accepting connections"* | *"not accepting connections"* | *"shutting down"* | *"connection to server"*"No such file or directory"* ) return 0 ;;
		esac
		return 2
	fi
	[ -n "$lg_time" ] && [ "$lg_has" != yes ] || return 0 # or it replayed no transaction
	# One that crossed since can have it on the old timeline, between that checkpoint and the new one.
	if [ "$lg_was" != "$lg_tl" ]; then pg_wal_has "$1" "$lg_was" "$lg_cp" "$lg_from" && return 0 || [ $? = 1 ] || return 2; fi
	# Or it is before that checkpoint, which was found here, and then nothing is missing. Its time
	# alone is not believed: a checkpoint has whole seconds, and clocks are set. The log before that
	# place is looked at, near it first and then all that there is, on the checkpoint's timeline.
	pr_n=$((0x$(lsn "$lg_cp") / sf_size)) pr_k=0
	for pr_far in 1 16 256; do
		pr_had=$pr_k
		while [ "$pr_k" -lt "$pr_far" ] && [ "$pr_n" -gt 1 ] && pg_seg_file "$1" "$lg_was" $((pr_n - 1)) >/dev/null; do pr_n=$((pr_n - 1)) pr_k=$((pr_k + 1)); done
		[ "$pr_far" = 1 ] || [ "$pr_k" -gt "$pr_had" ] || break
		pr_to=$((pr_n * sf_size))
		pg_wal_has "$1" "$lg_was" "$(printf '%X/%X' $((pr_to / 4294967296)) $((pr_to % 4294967296)))" "$lg_cp" && return 0 || [ $? = 1 ] || return 2
	done
	# Nowhere. It is lost if it is later than the checkpoint for certain, and else not told.
	[ "$lg_late" = after ] && [ "$lg_was" = "$lg_tl" ] || return 2
	return 1
}
# pg_wal_has <data directory> <timeline> <position> [<end>]: whether a transaction of lg_time is
# in the log from there on: 0 yes, 1 no, 2 it could not be read.
pg_wal_has() {
	pr_seen=$({ pg_wal_dump "$1" "$2" "$3" -r Transaction ${4:+-e "$4"} || [ $? = 2 ] || echo "$WAL_UNREAD"; } |
		grep -F -m 1 -e " $lg_time UTC" -e "$WAL_UNREAD") || return 1
	[ "$pr_seen" != "$WAL_UNREAD" ] || return 2
}

# pg_startable <data directory> <cluster>: a standby that comes up as one. fo_why says why not.
pg_startable() {
	fo_why="it has no standby.signal, so it would start as a primary"
	[ -e "$1/standby.signal" ] || return 1
	fo_why="its settings have a recovery target, at which it would stop or become a primary"
	! cat "$1"/postgresql.auto.conf "/etc/postgresql/$PG_VERSION/$2/postgresql.conf" "/etc/postgresql/$PG_VERSION/$2/conf.d"/*.conf 2>/dev/null |
		grep -Eq "^[[:space:]]*recovery_target(_action|_lsn|_name|_time|_xid)?[[:space:]=]"
}

# pg_private: a directory in memory, into pp_dir, for what must not be read later: the replication password, and pieces of the primary's log, which can
# have what is erased since. It is the calling script's, which removes it when it ends (pg_private_ends, by a trap). What one left that was killed goes
# here, and what an installer of 1.0.0.106 and before left in /tmp: that is removed as postgres, and so nobody else's.
pg_private() {
	for pp_d in "${PG_PRIVATE_IN:-/run}"/xogta-standby.*; do
		[ ! -d "$pp_d" ] || kill -0 "${pp_d##*.}" 2>/dev/null || rm -rf "$pp_d"
	done
	su postgres -c 'for f in /tmp/tmp.*; do
		[ -O "$f" ] && [ ! -L "$f" ] || continue
		if [ -f "$f" ]; then grep -q ":replication:replicator:" "$f" || continue
		elif [ -d "$f" ]; then n=$(ls -A "$f") && [ -n "$n" ] && ! printf "%s\n" "$n" | grep -qvE "^[0-9A-F]{24}([.]partial)?$" || continue
		else continue; fi
		rm -rf "$f"; done' || true
	pp_dir=${PG_PRIVATE_IN:-/run}/xogta-standby.$$
	install -d -m 0711 "$pp_dir"
}
pg_private_ends() { rm -rf "${PG_PRIVATE_IN:-/run}/xogta-standby.$$"; }

# pg_same_wal <data directory> <timeline> <position> <host> <port> <passfile>: whether
# the segment of WAL here that ends at, or holds, that position is the one the primary
# there has. Two histories of one database, as after an image was brought back, differ in
# it, however far each went. sw_why says why not.
pg_same_wal() {
	sw_size=$(su postgres -c "/usr/lib/postgresql/$PG_VERSION/bin/pg_controldata '$1'" | sed -n 's/^Bytes per WAL segment: *//p')
	sw_last=$((0x$(lsn "$3") - 1)) sw_bytes=0 # the last byte of it, and how much was fetched
	sw_name() { printf '%08X%08X%08X' "$1" "$(($2 / (4294967296 / sw_size)))" "$(($2 % (4294967296 / sw_size)))"; }
	sw_file=$(sw_name "$2" $((sw_last / sw_size)))
	pg_private && sw_dir=$(mktemp -d "$pp_dir/wal.XXXXXX") || { sw_why="its WAL could not be compared: no directory could be made in ${PG_PRIVATE_IN:-/run}"; return 1; }
	# The last two: the last can have begun a moment ago, and be the same in two histories.
	sw_n=$((sw_last / sw_size)) sw_back=2; [ "$sw_n" -ge 3 ] || sw_back=1 # it takes no segment 0 for one
	# pg_receivewal goes on after the last segment it finds, and ends when it has more
	# than it was asked for. Told to end, it asks the server for that first and waits for the
	# answer, which does not come when the network is gone: so it is killed then.
	truncate -s "$sw_size" "$sw_dir/$(sw_name "$2" $((sw_n - sw_back)))"
	sw_err=$(mktemp "$pp_dir/said.XXXXXX") || { sw_why="its WAL could not be compared: no file could be made in ${PG_PRIVATE_IN:-/run}"; rm -rf "$sw_dir"; return 1; }
	[ -n "${SW_RUN:-}" ] || chown -R postgres "$sw_dir"
	sw_tries=${PG_BASEBACKUP_TRIES:-60} sw_all=yes
	until
		${SW_RUN:-su postgres -c} "PGPASSFILE=$6 PGCONNECT_TIMEOUT=5 timeout -k 5 60 /usr/lib/postgresql/$PG_VERSION/bin/pg_receivewal -D $sw_dir -n --no-sync \
			-E $(printf '%X/%X' $((sw_last / 4294967296)) $((sw_last % 4294967296))) \
			-d 'host=$4 port=$5 user=replicator sslmode=verify-full sslrootcert=/etc/xogta/tls/ca.pem'" >"$sw_err" 2>&1
	do
		case $? in 124 | 137 ) sw_tries=$((sw_tries - 6)) ;; esac # that was a minute
		# An install restarts the primary at this moment. WAL that is gone stays gone.
		if [ "$sw_back" = 2 ] && grep -q 'already been removed' "$sw_err"; then
			sw_back=1; ${SW_RUN:-su postgres -c} "rm -f $sw_dir/0*; truncate -s $sw_size $sw_dir/$(sw_name "$2" $((sw_n - 1)))"; continue
		fi
		sw_tries=$((sw_tries - 1))
		if [ "$sw_tries" -le 0 ] || grep -q 'already been removed' "$sw_err"; then sw_all=no; break; fi
		say "  waiting for $4:$5 to send WAL to compare ($(tail -n 1 "$sw_err" | cut -c1-90))"
		given_up 5
	done
	sw_bytes=$((sw_last + 1 - (sw_n - sw_back + 1) * sw_size))
	sw_got=$sw_dir/$sw_file
	[ -e "$sw_got" ] || sw_got=$sw_got.partial
	sw_ok=0 sw_rc=0
	if grep -q 'already been removed' "$sw_err"; then
		sw_ok=1 sw_why="that primary no longer has the WAL that would show that this one follows it"
	elif [ "$sw_all" = no ] || [ ! -e "$sw_got" ]; then
		# On a full disk there is no room for what it said either.
		sw_ok=1 sw_why=$(tail -n 1 "$sw_err" | cut -c1-200)
		[ "$(df -Pk "$sw_dir" | awk 'NR == 2 { print $4 }')" -ge $((sw_size / 1024)) ] || sw_why="No space left in ${PG_PRIVATE_IN:-/run}"
		sw_why="its WAL could not be fetched to compare: ${sw_why:-it said nothing}"
	else
		sw_said=$(cmp -n $((sw_last % sw_size + 1)) "$sw_got" "$1/pg_wal/$sw_file" 2>&1) || sw_rc=$?
		# The one before it, where both have it on this timeline.
		sw_file=$(sw_name "$2" $((sw_n - 1)))
		if [ "$sw_rc" = 0 ] && [ "$sw_back" = 2 ] && [ -e "$1/pg_wal/$sw_file" ]; then sw_said=$(cmp "$sw_dir/$sw_file" "$1/pg_wal/$sw_file" 2>&1) || sw_rc=$?; fi
		case $sw_rc in 0 ) ;; 1 ) sw_ok=1 sw_why="the two have gone separate ways" ;; * ) sw_ok=1 sw_why="the two logs could not be compared: $sw_said" ;; esac
	fi
	rm -rf "$sw_dir" "$sw_err"
	return "$sw_ok"
}

# pg_look <cluster> <host> <port> <password>: reads what this cluster is and how far it
# goes, and the same of the primary there, into lk_*. lk_pass is a password file that the
# caller removes. It ends the install when either does not say.
pg_look() {
	lk_data=$(pg_data_of "$1") lk_host=$2 lk_port=$3 lk_pass=""
	lk_own=$(su postgres -c "/usr/lib/postgresql/$PG_VERSION/bin/pg_controldata '$lk_data'" | sed -n 's/^Database system identifier: *//p')
	# Its position first and the primary's after it, or a primary that goes on writing
	# would look as if it were behind.
	lk_at=$(pg_position "$lk_data" "$(pg_port_of "$1")") || lk_at=""
	[ -n "$lk_own" ] && [ -n "$lk_at" ] || fail "could not read which database $1 on this host is and how far it goes; it was not touched"
	lk_tl=${lk_at%% *} lk_did=${lk_at##* } lk_end=${lk_at#* }
	lk_end=$(later "${lk_end% *}" "$lk_did")
	pg_private; lk_pass=$(mktemp "$pp_dir/pass.XXXXXX")
	printf '%s:%s:replication:replicator:%s\n' "$2" "$3" "$4" >"$lk_pass"
	chmod 0600 "$lk_pass"; chown postgres "$lk_pass"
	lk_tries=${PG_BASEBACKUP_TRIES:-60}
	lk_ask() { # retried while it does not answer, as an install restarts it
		while :; do
			lk_rc=0
			su postgres -c "PGPASSFILE=$lk_pass PGCONNECT_TIMEOUT=5 timeout -k 5 60 psql -Atqc '$1' \"host=$lk_host port=$lk_port user=replicator dbname=replication replication=true sslmode=verify-full sslrootcert=/etc/xogta/tls/ca.pem\"" 2>"$lk_pass.err" || lk_rc=$?
			lk_tries=$((lk_tries - 1)); case $lk_rc in 124 | 137 ) lk_tries=$((lk_tries - 5)) ;; esac # that was a minute
			case $lk_rc in 2 ) ;; 124 | 137 ) echo "it did not answer within a minute" >"$lk_pass.err" ;; * ) return "$lk_rc" ;; esac
			[ "$lk_tries" -gt 0 ] || return "$lk_rc"
			say "  waiting for $lk_host:$lk_port to answer ($(tail -n 1 "$lk_pass.err" | cut -c1-90))" >&2
			given_up 10
		done
	}
	lk_is=$(lk_ask IDENTIFY_SYSTEM) || {
		why=$(tail -n 1 "$lk_pass.err"); rm -f "$lk_pass" "$lk_pass.err"
		fail "$1 holds the vault's data and the primary at $2:$3 does not answer ($why); it was not touched. Bring that primary up, and run this again"
	}
	lk_recovering=$(lk_ask 'SHOW in_hot_standby') || lk_recovering=""
	lk_there=$(printf '%s' "$lk_is" | cut -d'|' -f1) lk_ptl=$(printf '%s' "$lk_is" | cut -d'|' -f2) lk_lsn=$(printf '%s' "$lk_is" | cut -d'|' -f3)
	# Where the primary's history left the timeline this cluster is on.
	lk_fork=""
	case $lk_ptl in "" | *[!0-9]* ) rm -f "$lk_pass" "$lk_pass.err"; fail "the primary at $2:$3 did not say which timeline it is on; $1 was not touched. Run this again" ;; esac
	if [ "$lk_ptl" != "$lk_tl" ]; then
		lk_fork=$(lk_ask "TIMELINE_HISTORY $lk_ptl") || { rm -f "$lk_pass" "$lk_pass.err"; fail "the primary at $2:$3 did not say what its history is; $1 was not touched. Run this again"; }
		lk_fork=$(printf '%s\n' "$lk_fork" | sed 's/^[^|]*|//' | awk -v t="$lk_tl" '$1 == t { print $2 }')
	fi
	rm -f "$lk_pass.err"
}

# pg_may_replace <cluster> <primary host> <primary port> <password>: the last look before
# a cluster here goes for a copy of that primary. estate.sh has decided so by the files of
# both sides; this asks the primary itself, which can have changed since, and serves a role
# that is run by hand. It ends the install unless that primary answers, is out of recovery,
# is the database this cluster is of, and has all that this one has. A cluster here that is
# not a standby is replaced only for estate.sh (PG_REPLACE_PRIMARY=yes), which has fenced
# it. mr_keep=yes: it is a standby that follows, and stays.
pg_may_replace() {
	mr_keep=no mr_facts=$(pg_facts "$1")
	mr_is() { printf '%s\n' "$mr_facts" | grep -qx "$1"; }
	mr_stop() { [ -z "${lk_pass:-}" ] || rm -f "$lk_pass"; fail "$1 It was not touched. \"estate.sh verify\" says whose vault it is and what to run"; }
	if mr_is kind=none; then return 0; fi
	if mr_is kind=away || mr_is kind=unclear || mr_is kind=unread; then mr_stop "$1 on this host: $(printf '%s\n' "$mr_facts" | sed -n 's/^why=//p')."; fi
	if mr_is kind=primary && [ "${PG_REPLACE_PRIMARY:-no}" != yes ]; then
		mr_stop "$1 on this host is a primary, not a standby: the vault failed over to it."
	fi
	if mr_is kind=damaged; then # it is kept beside the copy
		[ "${PG_REPLACE_PRIMARY:-no}" = yes ] || [ -e "$(pg_data_of "$1")/standby.signal" ] ||
			mr_stop "$1 on this host is a primary, not a standby, and is damaged: $(printf '%s\n' "$mr_facts" | sed -n 's/^why=//p')."
		return 0
	fi
	! mr_is log=unknown || mr_stop "Whether $1 on this host still has the log of all its rows could not be read."
	pg_look "$1" "$2" "$3" "$4"
	[ "$lk_there" = "$lk_own" ] || mr_stop "$1 on this host is a copy of database $lk_own, and the primary at $2:$3 is another, $lk_there."
	[ -n "$lk_recovering" ] || mr_stop "The database at $2:$3 did not say whether it is a primary."
	[ "$lk_recovering" = off ] || mr_stop "The database at $2:$3 is not a primary (in recovery: $lk_recovering)."
	# Up to where the shorter of the two ends their log is the same, and after that this one
	# has committed nothing. On an older timeline, that is where the primary's left it.
	mr_ends=$lk_fork
	[ "$lk_ptl" != "$lk_tl" ] || mr_ends=$lk_lsn
	[ -n "$mr_ends" ] || mr_stop "$1 on this host and the primary at $2:$3 were both promoted from one past: timeline $lk_tl here, $lk_ptl there."
	mr_at=$lk_end; [ "$(later "$lk_end" "$mr_ends")" != "$lk_end" ] || mr_at=$mr_ends
	if [ "$lk_ptl" = "$lk_tl" ] && ! pg_same_wal "$lk_data" "$lk_tl" "$mr_at" "$2" "$3" "$lk_pass"; then
		mr_stop "$1 on this host is not of the history of the primary at $2:$3: $sw_why."
	fi
	mr_n=commits=0; [ "$mr_at" = "$lk_end" ] || mr_n=$(pg_tail "$lk_data" "$lk_tl" "$mr_at" "$lk_end" "$(pg_port_of "$1")")
	case $mr_n in
		commits=0* ) ;;
		commits=unknown* ) mr_stop "Whether $1 on this host has commits that the primary at $2:$3 lacks could not be read." ;;
		* ) mr_stop "$1 on this host is ahead of the primary at $2:$3: timeline and position $lk_tl $lk_end here, $lk_ptl $lk_lsn there." ;;
	esac
	rm -f "$lk_pass"
	# One with more log than the primary, if no commit is in it, could confirm rows that it
	# cannot take. It is copied again.
	if [ "$lk_ptl" = "$lk_tl" ] && [ "$mr_at" = "$lk_end" ] && mr_is kind=standby && mr_is log=ok && mr_is startable=yes && ! mr_is follows=paused; then pg_keeps "$1" && mr_keep=yes; fi
	return 0
}

# pg_keeps <cluster>: whether this standby, which has the primary's history and nothing of
# its own, follows it, with the settings it is to have. It is given time: an install
# restarts the primary at this moment, and a copy of the whole database would cost more.
pg_keeps() {
	pg_tune "$1" standby
	pg_heal "$1"
	pg_conninfo "$1" "$(pg_data_of "$1")"
	pg_ctlcluster "$PG_VERSION" "$1" reload >/dev/null 2>&1 || pg_ctlcluster "$PG_VERSION" "$1" start >/dev/null 2>&1 || true
	ke_port=$(pg_port_of "$1") ke_n=0
	until [ "$(su postgres -c "psql -d postgres -p $ke_port -Atqc 'SELECT status FROM pg_stat_wal_receiver'" 2>/dev/null)" = streaming ]; do
		ke_n=$((ke_n + 1)); [ "$ke_n" -lt "${PG_KEEP_TRIES:-45}" ] || return 1
		sleep 2
	done
}

# pg_at_work <data directory>: a process of Postgres's that works there. A postmaster that was killed leaves its others, and each has the directory as its own.
pg_at_work() {
	aw_rc=0; aw_all=$(pgrep -u postgres 2>/dev/null) || aw_rc=$?
	[ "$aw_rc" -le 1 ] || { echo unknown; return 0; }
	for aw_p in $aw_all; do [ "$(readlink -f "/proc/$aw_p/cwd" 2>/dev/null)" != "$1" ] || { echo "$aw_p"; return 0; }; done
	return 1
}

# pg_set_aside <cluster>: stops it and takes it out of the list. Its files stay beside where
# they were, as <place>.stale-<time>. One that still ran would go on from there: a standby could confirm what then is in no other place but the
# primary. So a standby that does not stop is ended at once, and anything else is left as it is.
pg_set_aside() {
	sa_data=$(pg_lsclusters -h) || fail "$(list_fails). So where the files of $1 are is not known; nothing was removed"
	sa_data=$(printf '%s\n' "$sa_data" | awk -v v="$PG_VERSION" -v c="$1" '$1 == v && $2 == c { print $6 }')
	# One that is not listed, having lost its settings, can still have its files.
	sa_data=$(readlink -m "${sa_data:-/var/lib/postgresql/$PG_VERSION/$1}")
	sa_t=300; [ ! -e "$sa_data/standby.signal" ] || sa_t=60 # it is thrown away, and the vault may be waiting
	timeout -k 5 $sa_t pg_ctlcluster "$PG_VERSION" "$1" stop >/dev/null 2>&1 || true
	if sa_p=$(pg_at_work "$sa_data"); then
		[ -e "$sa_data/standby.signal" ] || fail "$1 does not stop, and is no standby: process $sa_p still works in $sa_data ($(ps -o args= -p "$sa_p" 2>/dev/null | cut -c1-120)). Nothing was changed. See its log in /var/log/postgresql, stop it by hand (pg_ctlcluster $PG_VERSION $1 stop), and run this again"
		say "$1 does not stop; it is ended at once, as it is replaced"
		pg_stop_now "$1"; sa_n=0
		while sa_p=$(pg_at_work "$sa_data"); do
			sa_n=$((sa_n + 1)); [ "$sa_n" -lt 15 ] || fail "$1 does not stop, at once neither: process $sa_p still works in $sa_data ($(ps -o args= -p "$sa_p" 2>/dev/null | cut -c1-120)). Nothing was changed. If that is a shell or a program of somebody's, end it; if it is PostgreSQL's own, restart this host. Then run this again"
			sleep 1
		done
	fi
	sa_has=""; [ ! -d "$sa_data" ] || sa_has=$(ls -A "$sa_data") || fail "$sa_data could not be read; nothing was removed"
	if [ -n "$sa_has" ]; then
		as_owner_of "$(dirname "$sa_data")" mv -T "$sa_data" "$sa_data.stale-$(date -u +%Y%m%dT%H%M%SZ)"
		sync "$(dirname "$sa_data")"
	fi
	pg_dropcluster "$PG_VERSION" "$1" >/dev/null 2>&1 || true
	pg_rm "/var/lib/postgresql/${PG_VERSION:?}/${1:?}" "/etc/postgresql/${PG_VERSION:?}/${1:?}"
	rm -f "/etc/xogta/judged-$1"
}

# pg_copies: the data directories that were set aside on this host, one to a line. A name
# with .removing- is one whose removal was cut short.
pg_copies() {
	cp_all=$(for cp_d in "$(dirname "$(pg_place x)")" "/var/lib/postgresql/$PG_VERSION"; do
		[ ! -d "$cp_d" ] || find "$cp_d" -maxdepth 1 -type d \( -name '*.stale-*' -o -name '*.kept-*' -o -name '*.removing-*' \) || exit 1
	done) || return 1
	[ -z "$cp_all" ] || printf '%s\n' "$cp_all" | sort -u
}
# pg_remove_copy <directory>: for good. Only one that was set aside, that no cluster and
# no process uses, and that has all its files in it.
pg_remove_copy() {
	rc_n=$(basename "$1")
	case $rc_n in keyring.* | keyring_standby.* | custody.* | custody_standby.* ) ;; * ) fail "$1 is not a vault's" ;; esac
	printf '%s\n' "$(pg_copies)" | grep -qxF "$1" && [ ! -L "$1" ] && [ "$(readlink -f "$1")" = "$1" ] || fail "$1 is not a directory that was set aside here"
	rc_t=""; [ ! -d "$1/pg_tblspc" ] || rc_t=$(ls -A "$1/pg_tblspc") || fail "$1 could not be read"
	if [ -L "$1/pg_wal" ] || [ -n "$rc_t" ]; then fail "$1 has files elsewhere"; fi
	rc_all=$(pg_lsclusters -h) || fail "$(list_fails). So whether $1 is a cluster's is not known"
	for rc_c in $(printf '%s\n' "$rc_all" | awk '{ print $6 }'); do [ "$(readlink -f "$rc_c")" != "$1" ] || fail "$1 is a cluster's"; done
	for rc_p in /proc/[0-9]*; do
		[ "$(readlink -f "$rc_p/cwd" 2>/dev/null)" != "$1" ] || fail "a process runs in $1"
	done
	# The keyring's clean-up asks for this server until it is told that the directory is gone.
	case $rc_n in keyring* )
		if rc_s=$(pg_server_name "$1"); then
			mkdir -p "$KDS"; { grep -v "^$rc_s " "$KDS/deleted" 2>/dev/null || true; echo "$rc_s $1 ${2:-by hand} on $(uname -n)"; } | put_file "$KDS/deleted" 0600
		fi ;;
	esac
	rc_to=$1
	case $rc_n in *.removing-* ) ;; * )
		rc_to="${1%.*}.removing-${1##*-}"
		as_owner_of "$(dirname "$1")" mv -T "$1" "$rc_to"; sync "$(dirname "$1")" ;;
	esac
	pg_rm "$rc_to"
	sync "$(dirname "$1")"
}

# holds_rows <cluster> <port> <database> <table>...: whether a table has a row, for
# an install about to make a key: it makes none for data that has one. No cluster,
# database or table is no data. A cluster that cannot be asked ends the install.
holds_rows() {
	hr_db=$3 hr_port=$2
	command -v pg_lsclusters >/dev/null 2>&1 || return 1
	hr_l=$(pg_lsclusters -h) || fail "$(list_fails). So whether this host has rows of $hr_db is not known, and no key was made. Run this again"
	printf '%s\n' "$hr_l" | awk '{print $2}' | grep -qx "$1" || return 1
	printf '%s\n' "$hr_l" | awk '{print $1, $2}' | grep -q "^$PG_VERSION $1$" ||
		fail "$1 on this host is a cluster of another Postgres version than $PG_VERSION, so no key was made. Upgrade it, or set PG_VERSION"
	pg_ctlcluster "$PG_VERSION" "$1" start >/dev/null 2>&1 || true # it may be up
	hr_ask() { # hr_ask <local_db|vault_sql> <database> <query>
		"$1" "$hr_port" "$2" "$3" 2>/dev/null ||
			fail "the database $hr_db on port $hr_port could not be asked whether it holds data, so no key was made. Bring it up, and run this again"
	}
	hr_there=$(hr_ask local_db postgres "SELECT count(*) FROM pg_database WHERE datname = '$hr_db'") || exit 1
	[ "$hr_there" != 0 ] || return 1
	shift 3
	for t in "$@"; do
		hr_there=$(hr_ask vault_sql "$hr_db" "SELECT to_regclass('public.$t') IS NOT NULL") || exit 1
		[ "$hr_there" != f ] || continue
		hr_there=$(hr_ask vault_sql "$hr_db" "SELECT EXISTS (SELECT 1 FROM $t)") || exit 1
		[ "$hr_there" = f ] || return 0
	done
	return 1
}

# pg_create_standby <cluster> <port> <primary host> <primary port> <password>, in a script that
# ends with pg_private_ends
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
	place=$(pg_place "$cluster") clone=$(pg_place "$cluster").cloning
	cs_l=$(pg_lsclusters -h) || fail "$(list_fails). So whether this host has $cluster is not known; it was not touched"
	if [ -d "$clone" ]; then
		say "an earlier copy into $cluster was cut short; it is made again"
		pg_dropcluster --stop "$PG_VERSION" "$cluster" >/dev/null 2>&1 || true
		pg_rm "$data" "/etc/postgresql/${PG_VERSION:?}/$cluster"
	elif printf '%s\n' "$cs_l" | awk '{print $1, $2}' | grep -q "^$PG_VERSION $cluster$"; then
		pg_may_replace "$cluster" "$primary_host" "$primary_port" "$replpass"
		if [ "$mr_keep" = yes ]; then
			say "$cluster follows $primary_host:$primary_port and stays"
			return 0
		fi
		pg_set_aside "$cluster"
	fi
	# It is made on the fast disk, under a name of its own until it is whole.
	install -d -o postgres -g postgres -m 0750 "$(dirname "$place")"
	pg_rm "$clone"; as_owner_of "$(dirname "$clone")" mkdir -m 0700 "$clone"
	sync "$(dirname "$clone")"
	[ -e "$data" ] || pg_rm "$data" # a link to one that a person moved away
	pg_createcluster "$PG_VERSION" "$cluster" -p "$port" >/dev/null
	rm -f "/etc/xogta/judged-$cluster" # that was of another one
	pg_rm "$data"
	[ ! -e "$place" ] || as_owner_of "$(dirname "$place")" mv -T "$place" "$place.stale-$(date -u +%Y%m%dT%H%M%SZ)"
	as_owner_of "$(dirname "$data")" ln -sfn "$place" "$data"

	# The replication password goes to pg_basebackup in a passfile, written
	# by the shell's own printf: in PGPASSWORD on the su command line it was
	# readable by anyone listing processes for as long as the backup ran.
	pg_private; passfile=$(mktemp "$pp_dir/pass.XXXXXX") cs_err=$(mktemp "$pp_dir/said.XXXXXX")
	printf '%s:%s:replication:replicator:%s\n' "$primary_host" "$primary_port" "$replpass" >"$passfile"
	chmod 0600 "$passfile"
	chown postgres "$passfile"
	say "copying the database from $primary_host:$primary_port into $cluster; this takes as long as the database is large"
	tries=${PG_BASEBACKUP_TRIES:-60}
	while :; do
		if su postgres -c "PGPASSFILE=$passfile PGSSLMODE=verify-full PGSSLROOTCERT=/etc/xogta/tls/ca.pem \
			pg_basebackup -h '$primary_host' -p '$primary_port' -U replicator -D '$clone' -R -S standby1 -X stream -c fast" \
			>"$cs_err" 2>&1; then
			break
		fi
		tries=$((tries - 1))
		if [ "$tries" -le 0 ]; then
			rm -f "$passfile"
			tail -3 "$cs_err" >&2
			fail "the base backup from $primary_host:$primary_port did not succeed"
		fi
		# Say what it is waiting on the first time and then every tenth try, so
		# a genuine failure is visible without a wall of identical lines.
		case $tries in
			59 | 50 | 40 | 30 | 20 | 10 )
				say "  waiting for $primary_host:$primary_port ($(tail -1 "$cs_err" | cut -c1-90))" ;;
		esac
		as_owner_of "$clone" find "$clone" -mindepth 1 -delete
		given_up 10
	done
	rm -f "$cs_err" "$passfile"
	pg_rm "${clone:?}/$FORK_KEPT"

	pg_tune "$cluster" standby
	pg_conninfo "$cluster" "$clone"
	# All of it is on the disk before it gets its name.
	sync
	as_owner_of "$(dirname "$place")" mv -T "$clone" "$place"
	sync "$(dirname "$place")"
	pg_heal "$cluster"
	pg_tls "$cluster" # as in pg_create_primary
	pg_comes_up "$cluster"
}

# A standby whose primary is lost is promoted by the end of its log alone (pg_log), because it has replayed the rest. That
# is true for as long as the same server runs, and until its first checkpoint after the promotion. One that restarts before
# that replays its log again from its own checkpoint. If a part is gone or damaged, PostgreSQL ends there, opens the
# database without an error, and rows are missing. So what was judged is on this host's disk from then on until that
# checkpoint is made: which database, on which timeline, how far it was, and the sums of the last of its log, by which
# another side is known to have all that too. One that has replayed as far as that has all of
# it, also after a restart. When its server began to run says nothing: after a crash of one of its processes PostgreSQL
# replays the log again, and pg_postmaster_start_time stays as it was.
pg_judged() { [ ! -e "/etc/xogta/judged-$1" ] || sed -n "s/^$2=//p" "/etc/xogta/judged-$1"; } # pg_judged <cluster> <sys, tl, did or sum>
# pg_judge <cluster> <timeline> <position>
pg_judge() {
	jd_sys=$(pg_control "$(pg_data_of "$1")" | sed -n 's/^Database system identifier: *//p')
	[ -n "$jd_sys" ] && [ -n "$2" ] && [ -n "$3" ] || fail "which database $1 is, and how far it goes, could not be written down. Nothing was changed"
	[ "$(pg_judged "$1" sys) $(pg_judged "$1" tl) $(pg_judged "$1" did)" != "$jd_sys $2 $3" ] || return 0
	jd_sums=""
	for jd_n in 2 32; do # until there is a commit or a checkpoint in them
		jd_sums=$(pg_wal_sums "$(pg_data_of "$1")" "$2" "$3" "$jd_n") || jd_sums=""
		case $jd_sums in *mark ) break ;; esac
	done
	printf 'sys=%s\ntl=%s\ndid=%s\n%s\n' "$jd_sys" "$2" "$3" "$(printf '%s\n' "$jd_sums" | sed 's/^/sum=/')" | put_file "/etc/xogta/judged-$1" 0600 root:root
}
# pg_reached <port> <position>: whether the standby there has replayed as far as that, now.
pg_reached() { [ "$(su postgres -c "psql -d postgres -p $1 -Atqc \"SELECT pg_is_in_recovery() AND pg_last_wal_replay_lsn() >= '$2'\"" 2>/dev/null)" = t ]; }
# pg_lacks <cluster> <data directory> [<port, if it is up>]: why it has not all that it had when it was judged, or nothing.
# After pg_log, for one that is down or a standby.
pg_lacks() {
	[ "${TAKEN:-}" != yes ] || return 0 # a person goes on with it as it is
	la_tl=$(pg_judged "$1" tl) la_did=$(pg_judged "$1" did)
	[ -n "$la_tl" ] && [ -n "$la_did" ] && [ "$(pg_control "$2" | sed -n 's/^Database system identifier: *//p')" = "$(pg_judged "$1" sys)" ] || return 0
	la_leads() { (lg_did=$la_did; pg_wal_read "$2" "$1" "$3" && [ "$lg_leads" = yes ]); } # its log leads there, from that position on
	if [ -e "$2/standby.signal" ]; then
		[ "$lg_read" != end ] && [ "$(later "$lg_end" "$la_did")" != "$lg_end" ] && ! la_leads "$lg_tl" "$2" "$lg_from" || return 0
		echo "lacks rows that it had: it was at $la_did, and restarted. A part of its log is gone or damaged, and it goes to $lg_end"; return
	fi
	# Promoted: it left that timeline there, or later.
	if [ -n "${3:-}" ]; then
		la_on=$(su postgres -c "psql -d postgres -p $3 -Atqc \"SELECT ('x' || substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8))::bit(32)::int\"" 2>/dev/null) || la_on=""
		[ -n "$la_on" ] || return 2
	else
		la_on=$lg_was
		[ "$la_on" != "$la_tl" ] || ! la_leads "$la_tl" "$2" "$lg_cp" || return 0 # it is recovered from its log
	fi
	la_left=$(pg_history "$2" "$la_on" | awk -v t="$la_tl" '$1 == t { print $2 }')
	[ "$la_on" -le "$la_tl" ] || [ -z "$la_left" ] || [ "$(later "$la_left" "$la_did")" != "$la_left" ] || return 0
	echo "lacks rows that it had: it was at $la_did when it was to be promoted, and restarted before its first checkpoint after that. A part of its log is gone or damaged"
}
# pg_promoted <cluster>: it has made a checkpoint on its timeline, or makes one now, and has all that it had when it was
# judged. PostgreSQL makes that checkpoint by itself too, and takes minutes. Before it nothing may restart that server.
pg_promoted() {
	pm_port=$(pg_port_of "$1")
	# After a crash it starts up again by itself, and says nothing meanwhile.
	pm_ask() { pm_n=0; until pm_said=$(pm_once) && [ -n "$pm_said" ]; do pm_n=$((pm_n + 1)); [ "$pm_n" -lt "${PROMOTE_TRIES:-60}" ] || return 1; sleep 1; done; echo "$pm_said"; }
	pm_once() { su postgres -c "psql -d postgres -p $pm_port -Atqc \"SELECT timeline_id || ' ' || ('x' || substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8))::bit(32)::int FROM pg_control_checkpoint()\"" 2>/dev/null; }
	pm_not="$1 does not say whether it has made a checkpoint since its promotion. Do not restart it before it has: it could come up without rows that it has now. Run this again"
	pm_is=$(pm_ask) || fail "$pm_not"
	if [ "${pm_is% *}" != "${pm_is#* }" ]; then
		su postgres -c "psql -d postgres -p $pm_port -Atqc CHECKPOINT" >/dev/null 2>&1 || true
		pm_is=$(pm_ask) || fail "$pm_not"
		[ "${pm_is% *}" = "${pm_is#* }" ] ||
			fail "$1 was promoted, and has made no checkpoint since. DO NOT RESTART THIS DATABASE, nor its host: it could come up without rows that it has now. See why in /var/log/postgresql/postgresql-$PG_VERSION-$1.log (a full disk?), then run CHECKPOINT in it, and estate.sh verify, which says how to go on"
	fi
	pm_lacks=$(pg_lacks "$1" "$(pg_data_of "$1")" "$pm_port") || fail "$pm_not"
	[ -z "$pm_lacks" ] || fail "$1 $pm_lacks. DO NOT USE THIS DATABASE. estate.sh verify says how to go on"
	pm_auto=$(pg_data_of "$1")/postgresql.auto.conf
	if as_owner_of "$(dirname "$pm_auto")" grep -q "^$PG_THIS_TIMELINE\$" "$pm_auto"; then # of pg_from_here, and a copy of this one would take it along
		pm_plain() { as_owner_of "$(dirname "$pm_auto")" grep -v "^$PG_THIS_TIMELINE\$" "$pm_auto"; }
		put_output "$pm_auto" 0600 postgres:postgres pm_plain; pg_ctlcluster "$PG_VERSION" "$1" reload >/dev/null
	fi
	rm -f "/etc/xogta/judged-$1"; sync /etc/xogta
}
PG_THIS_TIMELINE="recovery_target_timeline = 'current'"
# pg_from_here <cluster>: makes a standby of a primary that lacks rows it had, so that a promotion gives it a timeline of its
# own from where it is. After such a crash PostgreSQL goes on on the timeline of the lost primary, and the two would write
# different things under the same names. A run that was cut is begun again.
pg_from_here() {
	fh_d=$(pg_data_of "$1") fh_p=$(pg_port_of "$1")
	[ ! -e "$fh_d/standby.signal" ] || return 0
	pg_comes_up "$1" # after a crash it ends its recovery first
	fh_auto() { as_owner_of "$fh_d" grep -v "^primary_conninfo = \|^$PG_THIS_TIMELINE\$" "$fh_d/postgresql.auto.conf" || true; printf "primary_conninfo = ''\n%s\n" "$PG_THIS_TIMELINE"; }
	put_output "$fh_d/postgresql.auto.conf" 0600 postgres:postgres fh_auto
	pg_ctlcluster "$PG_VERSION" "$1" stop >/dev/null 2>&1 || true
	pg_control "$fh_d" | grep -q "^Database cluster state: *shut down$" || fail "$1 was not shut down cleanly. Run this again"
	as_owner_of "$fh_d" touch "$fh_d/standby.signal"; sync "$fh_d"
	pg_comes_up "$1"
	[ "$(su postgres -c "psql -d postgres -p $fh_p -Atqc 'SELECT pg_is_in_recovery()'" 2>/dev/null)" = t ] || fail "$1 did not start as a standby. Run this again"
}

# pg_in_force <cluster>: Postgres itself says that it runs with our settings: that some come
# from conf.d, and TLS where a file there sets it. One that was started without them is
# restarted once; if they are not in force then, this ends.
pg_in_force() {
	if_conf=/etc/postgresql/$PG_VERSION/$1/conf.d if_again=no if_s=0
	# What it may write of a statement's parameters. A host of an earlier release does not say.
	if_log=$(sed -n 's/^log_parameter_max_length = //p' "$if_conf/10-xogta.conf" 2>/dev/null) || true; if_log=${if_log:-*}
	while :; do
		if_n=0; until if_is=$(su postgres -c "psql -d postgres -p $(pg_port_of "$1") -Atqc \"SELECT (SELECT count(*) FROM pg_settings WHERE sourcefile LIKE '$if_conf/%') || ' ' || current_setting('log_parameter_max_length') || ' ' || current_setting('ssl')\"" 2>&1) && [ -n "$if_is" ]; do
			# After a crash it replays its log first, however long that takes.
			case $if_is in *"starting up"* | *"not yet accepting connections"* | *"not accepting connections"* )
				if_s=$((if_s + 1)); [ $((if_s % 30)) -ne 0 ] || say "  $1 is starting up: it replays its log"
				# One that waits for log that nobody sends it says so for ever.
				[ "$if_s" -lt "${STANDBY_UP_TRIES:-1800}" ] || [ ! -e "$(pg_data_of "$1")/standby.signal" ] ||
					fail "$1, a standby, still takes no connection after $((if_s / 60)) minutes. It was left running, and its primary does not need it to serve. See what it waits for in /var/log/postgresql/postgresql-$PG_VERSION-$1.log, and run this again"
				sleep 1; continue ;;
			esac
			if_n=$((if_n + 1)); [ "$if_n" -lt 60 ] || fail "$1 does not say with which settings it runs"; sleep 1
		done
		case $if_is in
			0\ * ) ;;
			*\ $if_log\ on ) return 0 ;;
			*\ $if_log\ off ) [ -e "$if_conf/20-xogta-tls.conf" ] || return 0 ;;
		esac
		[ "$if_again" = no ] || fail "$1 runs without the settings in $if_conf (how many from there, log_parameter_max_length, TLS: $if_is), so without its address, its TLS or its standby's setting, or with people's keys in its log. Something set after them can be why (postgresql.auto.conf). See include_dir in /etc/postgresql/$PG_VERSION/$1/postgresql.conf"
		say "$1 runs without its settings in $if_conf; it is restarted"
		if_again=yes; pg_ctlcluster "$PG_VERSION" "$1" restart >/dev/null 2>&1 || true
	done
}

# pg_wants_restart <cluster>: whether it has to be started again for what this install set: a setting that is taken at a start alone, a program or a library
# (OpenSSL) that was replaced under it, or a unit that changed since. When it does not say, it has to. A configuration that it refuses
# ends this: it runs on with the one before, and would not start again. A standby that is started again cuts the vault off for some seconds.
pg_wants_restart() {
	wr_no=$(su postgres -c "PGOPTIONS='-c lc_messages=C' psql -d postgres -p $(pg_port_of "$1") -Atqc \"SELECT concat_ws(' ', sourcefile, 'line', sourceline || ':', name, error) FROM pg_file_settings f WHERE error IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pg_settings s WHERE s.name = f.name AND pending_restart) AND error NOT LIKE '%cannot be changed without restarting the server'\"" 2>/dev/null) || return 0 # the last is of a setting that was taken out: it has no name, and the text is in the language of who asks
	# With a line in pg_hba.conf that it does not understand it goes on with the rules before, and does not start at all.
	[ -n "$wr_no" ] || wr_no=$(su postgres -c "PGOPTIONS='-c lc_messages=C' psql -d postgres -p $(pg_port_of "$1") -Atqc \"SELECT concat(current_setting('hba_file'), ' line ', line_number, ': ', error) FROM pg_hba_file_rules WHERE error IS NOT NULL\"" 2>/dev/null) || return 0
	[ -z "$wr_no" ] || fail "$1 refuses its settings, and runs on with the ones before. It was not started again, as it would not come up: $(printf '%s\n' "$wr_no" | paste -sd';' -). Put that right, and run this again"
	wr_n=$(su postgres -c "psql -d postgres -p $(pg_port_of "$1") -Atqc 'SELECT count(*) FROM pg_settings WHERE pending_restart'" 2>/dev/null) || wr_n=""
	[ "$wr_n" = 0 ] || return 0
	wr_p=$(as_owner_of "$(pg_data_of "$1")" sed -n '1p;3p' "$(pg_data_of "$1")/postmaster.pid" 2>/dev/null | paste -sd' ' -) && [ -n "$wr_p" ] || return 0
	wr_rc=0; grep -qE ' /(usr/)?lib/.* \(deleted\)$' "/proc/${wr_p% *}/maps" || wr_rc=$?
	[ "$wr_rc" = 1 ] || return 0
	wr_u=$(stat -c %Y "/etc/systemd/system/postgresql@$PG_VERSION-$1.service.d/10-numa.conf" 2>/dev/null) || return 1
	[ "$wr_u" -ge "${wr_p#* }" ]
}

# pg_takes <cluster>: what this install set for a cluster that runs is in force after this. It is started again only when it has to be: custody's tokenize ends
# with its primary, and comes back once the standby is in sync.
pg_takes() {
	pg_ctlcluster "$PG_VERSION" "$1" reload >/dev/null 2>&1 || true
	! pg_wants_restart "$1" || pg_ctlcluster "$PG_VERSION" "$1" restart >/dev/null 2>&1 || true
	pg_in_force "$1"
}

# pg_comes_up <cluster>: starts it, or ends this with what Postgres itself said: systemd
# only says that it failed.
pg_comes_up() {
	cu_said=$(pg_ctlcluster "$PG_VERSION" "$1" start 2>&1) || true
	cu_n=0 cu_s=0
	until cu_now=$(su postgres -c "psql -d postgres -p $(pg_port_of "$1") -Atqc 'SELECT 1'" 2>&1) && [ "$cu_now" = 1 ]; do
		# One that replays much log says that it is starting up, however long that takes.
		case $cu_now in
			*"starting up"* | *"not yet accepting connections"* | *"not accepting connections"* )
				cu_s=$((cu_s + 1)); [ $((cu_s % 30)) -ne 0 ] || say "  $1 is starting up: it replays its log" ;;
			* ) cu_n=$((cu_n + 1)) ;;
		esac
		if [ "$cu_n" -gt "${UP_TRIES:-60}" ]; then
			printf '%s\n' "$cu_said" >&2
			for cu_l in "/var/log/postgresql/postgresql-$PG_VERSION-$1.log" $(find "$(pg_data_of "$1")/log" -type f 2>/dev/null | sort | tail -n 1); do
				[ ! -s "$cu_l" ] || { echo "-- $cu_l"; tail -n 12 "$cu_l"; } >&2
			done
			fail "$1 does not start (what it says is above)"
		fi
		sleep 1
	done
	pg_in_force "$1"
}

# pg_conninfo <cluster> <data directory>: whom pg_create_standby's cluster follows. This is
# the one place that writes the setting; "cut-off" in estate.sh empties it. Appended by this
# shell, not through su -c: the password must not be on a command line. -R wrote one that
# names a passfile that is gone; the last line counts.
#
# Where the gate below is on, the setting names the gate's file and holds no password.
pg_conninfo() {
	ci_how="password=$replpass"
	if pg_gated "$1"; then gate_peer "$1"; ci_how="passfile=$(gate_file "$1")"; fi
	put_output "$2/postgresql.auto.conf" 0600 postgres:postgres pg_conninfo_lines "$2/postgresql.auto.conf"
}
pg_conninfo_lines() {
	as_owner_of "$(dirname "$1")" grep -v '^primary_conninfo = ' "$1" || true
	printf "primary_conninfo = 'host=%s port=%s user=replicator %s application_name=standby1 sslmode=verify-full sslrootcert=/etc/xogta/tls/ca.pem'\n" \
		"$primary_host" "$primary_port" "$ci_how"
}

# --------------------------------------------------------- the gate of a standby --
#
# A vault host that is brought back from an older image boots with its services. Its standby
# is connected again within seconds, and that primary writes its log over the one that the
# standby's newer rows need. An older image has none of this release's scripts, so the
# standby looks for itself, before every connection.
#
# Its primary_conninfo names a password file in /run, which Postgres reads at each attempt.
# A unit on this host, xogta-standby-gate@<cluster>, puts it there once it has seen that the
# primary has all that this standby has, and takes it away as soon as the stream is up. After
# a boot there is none, so the gate is closed without anybody closing it. A stream that is up
# is left alone. The unit runs on both hosts and does nothing beside a primary.

gate_conf() { echo "/etc/xogta/gate-$1"; }
gate_dir() { echo "/run/xogta-gate/$1"; }
gate_file() { echo "$(gate_dir "$1")/pass"; }
GATE_BIN=/usr/local/lib/xogta/standby-gate.sh

# pg_gated <cluster>: whether the gate is on here. It is a file, so that a copy made by
# promote or rejoin is behind it as well.
pg_gated() { [ -e "$(gate_conf "$1").on" ] && [ -x "$GATE_BIN" ]; }

# gate_peer <cluster>: whom the gate asks, and as whom. For root alone.
gate_peer() {
	printf '%s:%s:replication:replicator:%s\n' "$primary_host" "$primary_port" "$replpass" | put_file "$(gate_conf "$1").pass" 0600 root:root
	printf 'GATE_HOST=%s\nGATE_PORT=%s\n' "$primary_host" "$primary_port" | put_file "$(gate_conf "$1").peer" 0600 root:root
}

# gate_close <cluster>; gate_open <cluster>: the file, which postgres alone can read, in a
# directory that is its own.
gate_close() { rm -f "$(gate_file "$1")" "$(gate_file "$1").new" "$(gate_dir "$1")"/.pass.*; } # .new is an earlier release's
gate_open() {
	install -d -m 0755 /run/xogta-gate
	install -d -o postgres -g postgres -m 0700 "$(gate_dir "$1")"
	put_file "$(gate_file "$1")" 0600 postgres:postgres <"$(gate_conf "$1").pass"
}
# gate_says <cluster> <what>: for verify and status, and in the journal when it changes.
gate_says() {
	[ "$(cat "/run/xogta-gate/$1.state" 2>/dev/null)" != "$2" ] || return 0
	printf '%s\n' "$2" >"/run/xogta-gate/$1.state.new" && mv -f "/run/xogta-gate/$1.state.new" "/run/xogta-gate/$1.state"
	echo "$1: $2"
}

# gate_ask <command>: of the primary, as the standby would.
gate_ask() {
	PGPASSFILE="$ga_conf.pass" PGCONNECT_TIMEOUT=3 timeout -k 5 30 psql -Atqc "$1" "host=$GATE_HOST port=$GATE_PORT user=replicator dbname=replication replication=true sslmode=verify-full sslrootcert=/etc/xogta/tls/ca.pem" 2>&1
}
# gate_where <cluster>: ga_tl and ga_end, how far this standby's own log goes. A standby that
# answers is asked: what it has received and what it has replayed, the later of the two. Its
# files say the same, and reading them takes minutes when the last checkpoint is far back.
# They are read only for one that takes no connection (GATE_FILES=yes).
gate_where() {
	ga_data=$(pg_data_of "$1") && ga_port=$(pg_port_of "$1") && [ -n "$ga_port" ] || { GATE_WHY="where this standby's files are could not be read"; return 1; }
	if [ "${GATE_FILES:-no}" = yes ]; then
		ga_at=$(pg_position "$ga_data" "$ga_port") || { GATE_WHY="how far this standby goes could not be read"; return 1; }
		ga_tl=${ga_at%% *} ga_did=${ga_at##* } ga_end=${ga_at#* }; ga_end=$(later "${ga_end% *}" "$ga_did"); return 0
	fi
	ga_at=$(su postgres -c "psql -d postgres -p $ga_port -Atq -F ' ' -c 'SELECT coalesce(pg_last_wal_replay_lsn()::text, chr(45)), coalesce(pg_last_wal_receive_lsn()::text, chr(45))'" 2>/dev/null) || ga_at=""
	# Postgres sets the second once it has read all the log it has, and asks for more.
	case $ga_at in "" ) GATE_WHY="this standby does not answer"; return 1 ;; *-* ) GATE_WHY="this standby still reads its own log"; return 1 ;; esac
	ga_end=$(later "${ga_at% *}" "${ga_at#* }")
	ga_tl=""
	for ga_h in $(find "$ga_data/pg_wal" -maxdepth 1 -name '*.history' | sort -r); do
		ga_from=$(awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9A-F]+\/[0-9A-F]+$/ { at = $2 } END { print at }' "$ga_h")
		[ -z "$ga_from" ] || [ "$(later "$ga_from" "$ga_end")" = "$ga_from" ] || { ga_tl=$(printf '%d' "0x$(basename "$ga_h" .history)"); break; }
	done
	[ -n "$ga_tl" ] || ga_tl=$(pg_control "$ga_data" | sed -n "s/^Latest checkpoint's TimeLineID: *//p")
	[ -n "$ga_tl" ] || { GATE_WHY="which history this standby is of could not be read"; return 1; }
}
# gate_check <cluster>: whether the primary has all that this standby has. GATE_WHY says why
# not. The two are compared at this standby's own end, however far the primary is.
gate_check() {
	ga_conf=$(gate_conf "$1")
	[ -s "$ga_conf.pass" ] && [ -s "$ga_conf.peer" ] || { GATE_WHY="this host has no password for the primary; run estate.sh rejoin"; return 1; }
	# shellcheck disable=SC1090 # written by gate_peer
	. "$ga_conf.peer"
	gate_where "$1" || return 1
	ga_is=$(gate_ask IDENTIFY_SYSTEM) || {
		case $ga_is in
			*"password authentication failed"* | *"no password supplied"* ) GATE_WHY="the primary refuses its password; run estate.sh rejoin" ;;
			*certificate* | *SSL* ) GATE_WHY="the primary's certificate is refused ($(printf '%s\n' "$ga_is" | tail -n 1 | cut -c1-160)); run estate.sh push and install" ;;
			*pg_hba* ) GATE_WHY="the primary admits no standby from here (its pg_hba.conf); run estate.sh rejoin" ;;
			* ) GATE_WHY="the primary at $GATE_HOST:$GATE_PORT does not answer" ;;
		esac
		return 1
	}
	ga_own=$(pg_control "$ga_data" | sed -n 's/^Database system identifier: *//p')
	[ -n "$ga_own" ] || { GATE_WHY="which database this standby is could not be read"; return 1; }
	[ "${ga_is%%|*}" = "$ga_own" ] || { GATE_WHY="the primary at $GATE_HOST:$GATE_PORT is another database"; return 1; }
	[ "$(gate_ask 'SHOW in_hot_standby')" = off ] || { GATE_WHY="the database at $GATE_HOST:$GATE_PORT is no primary"; return 1; }
	ga_ptl=$(printf '%s' "$ga_is" | cut -d'|' -f2) ga_lsn=$(printf '%s' "$ga_is" | cut -d'|' -f3)
	case $ga_ptl in "" | *[!0-9]* ) GATE_WHY="the primary did not say which timeline it is on"; return 1 ;; esac
	ga_ends=$ga_lsn
	if [ "$ga_ptl" != "$ga_tl" ]; then
		ga_hist=$(gate_ask "TIMELINE_HISTORY $ga_ptl") || { GATE_WHY="the primary did not say what its history is"; return 1; }
		ga_ends=$(printf '%s\n' "$ga_hist" | sed 's/^[^|]*|//' | awk -v t="$ga_tl" '$1 == t { print $2 }')
	fi
	if [ -z "$ga_ends" ] || [ "$(later "$ga_ends" "$ga_end")" != "$ga_ends" ]; then
		GATE_WHY="the primary is behind this standby, as after an older image (timeline and position $ga_ptl $ga_lsn there, $ga_tl $ga_end here). Run estate.sh verify, which says how to go on"; return 1
	fi
	if [ "$ga_ptl" = "$ga_tl" ]; then
		[ "${gr_shut:-1}" != 0 ] || echo "$1: the primary answered; its log up to $ga_end is compared"
		ga_diff=$(SW_RUN='sh -c' PG_BASEBACKUP_TRIES=1; pg_same_wal "$ga_data" "$ga_tl" "$ga_end" "$GATE_HOST" "$GATE_PORT" "$ga_conf.pass" >/dev/null || sw_no=yes; echo "$sw_bytes ${sw_no:+$sw_why}")
		[ "${gr_shut:-1}" != 0 ] || echo "$1: compared, ${ga_diff%% *} bytes were fetched"
		ga_diff=${ga_diff#* }
		case $ga_diff in
			"" ) ;;
			*"No space left"* | *"no directory could be made"* ) GATE_WHY="${PG_PRIVATE_IN:-/run} on this host is full, so the primary's log could not be compared; make room there"; return 1 ;;
			* ) GATE_WHY="$ga_diff. Run estate.sh verify, which says how to go on"; return 1 ;;
		esac
	fi
	GATE_WHY=""
}
# gate_around <cluster>: when the standby connects without the gate, why.
gate_around() {
	ge_f=/etc/postgresql/$PG_VERSION/$1/environment
	! grep -Eq '^[[:space:]]*PGPASSWORD' "$ge_f" 2>/dev/null || echo "NOT IN EFFECT: $ge_f sets PGPASSWORD, so this standby connects to any primary. Take that line out and run: systemctl restart postgresql@$PG_VERSION-$1"
}

# gate_run <cluster>: what the unit does, for as long as the host runs.
gate_run() {
	install -d -m 0755 /run/xogta-gate
	gate_close "$1"
	trap pg_private_ends EXIT; trap 'exit 1' HUP INT TERM
	# su writes to the log of logins each time, and this unit asks often.
	su() { env -i PATH="$PATH" LANG="${LANG:-C}" setpriv --reuid="$1" --regid="$1" --init-groups sh -c "$3"; }
	gate_own() { su postgres -c "psql -d postgres -p $gr_port -Atq -F ' ' -c \"SELECT pg_is_in_recovery(), CASE current_setting('primary_conninfo') WHEN '' THEN 'cut-off' ELSE 'set' END, (SELECT status || ' ' || pid FROM pg_stat_wal_receiver)\"" 2>/dev/null; }
	gr_quiet=0 gr_shut=0
	while :; do
		gr_port=$(pg_port_of "$1") gr_is="" GATE_FILES=no
		[ -z "$gr_port" ] || gr_is=$(gate_own) || gr_is=""
		gr_around=$(gate_around "$1")
		if [ -n "$gr_is" ]; then gr_quiet=0; else gr_quiet=$((gr_quiet + 1)); fi
		# One that takes no connection for half a minute may need its primary for that.
		if [ "$gr_quiet" -ge 60 ] && gr_c=$(pg_lsclusters -h) && printf '%s\n' "$gr_c" | awk -v c="$1" '$2 == c' | grep -q ' online'; then
			gr_is="t set" GATE_FILES=yes gr_quiet=30
			! grep -qx "primary_conninfo = ''" "$(pg_data_of "$1")/postgresql.auto.conf" || gr_is="t cut-off"
		fi
		case $gr_is in
			"t set streaming "* )
				gate_close "$1"; gate_says "$1" "${gr_around:-open: it is connected}"; gr_shut=0
				# Nothing to do while the process that receives is there.
				gr_n=0; while kill -0 "${gr_is##* }" 2>/dev/null && [ "$gr_n" -lt 120 ]; do gr_n=$((gr_n + 1)); sleep 0.5; done ;;
			"t cut-off"* ) gate_close "$1"; gate_says "$1" "closed: this standby is cut off from its primary on purpose"; sleep 2 ;;
			"t set"* )
				if [ -n "$gr_around" ]; then gate_close "$1"; gate_says "$1" "$gr_around"; sleep 5
				elif { [ "$gr_shut" != 0 ] || echo "$1: not connected; the primary is asked"; } && gate_check "$1"; then
					gate_says "$1" "open: the primary has all that this standby has"; gr_shut=0
					gate_open "$1"
					# Postgres tries every five seconds. A reload has it try now.
					pg_ctlcluster "$PG_VERSION" "$1" reload >/dev/null 2>&1 || true
					gr_n=0; until case $(gate_own) in "t set streaming "* ) ;; * ) false ;; esac || [ "$gr_n" -ge 50 ]; do gr_n=$((gr_n + 1)); sleep 0.2; done
					gate_close "$1"
				else
					gate_close "$1"; gate_says "$1" "closed: $GATE_WHY"
					# Once a second at first, for a primary that restarts.
					gr_shut=$((gr_shut + 1)); if [ "$gr_shut" -lt 30 ]; then sleep 1; else sleep 5; fi
				fi ;;
			f* ) gate_close "$1"; gate_says "$1" "nothing to do: this is the primary"; sleep 2 ;;
			* )
				gate_close "$1"; sleep 0.5
				[ "$gr_quiet" -gt 30 ] || gate_says "$1" "closed: this cluster does not answer" ;; # after that, what its files say
		esac
	done
}

# gate_program <lib.sh>: what the gate runs. gate_unit: its unit.
gate_program() {
	echo '#!/bin/sh'
	echo '# Written by the Artio estate installer: lib.sh, and the gate of a standby.'
	cat "$1"
	echo '[ ! -r /etc/xogta/estate.conf ] || . /etc/xogta/estate.conf'
	echo ': "${PG_VERSION:=17}"'
	echo 'gate_run "$1"'
}
gate_unit() {
	cat <<'UNIT'
[Unit]
Description=lets the standby %i reach its primary once that has all it has
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
ExecStart=/bin/sh /usr/local/lib/xogta/standby-gate.sh %i
# Whatever ends it, a kill too: no password stays in /run.
ExecStopPost=/bin/sh -c 'rm -f /run/xogta-gate/%i/pass /run/xogta-gate/%i/.pass.*'
Restart=always
RestartSec=1

[Install]
WantedBy=multi-user.target
UNIT
}
gate_put() { mkdir -p "$(dirname "$GATE_BIN")"; gate_program "$1" | put_file "$GATE_BIN" 0755; gate_unit | put_file /etc/systemd/system/xogta-standby-gate@.service 0644; systemctl daemon-reload; }

# gate_renew <lib.sh>: a gate that is on here runs by this release from here on. It opens by itself whenever its standby lost
# the connection, and an install takes that away more than once: so this comes before anything else is touched, and one of
# an earlier release opens no more. A stream that is up goes on meanwhile. Each file is whole and on the disk before the
# next, and the unit stays enabled: after a power cut the old one starts, or this one. Where there is no gate none is made.
# Also when the files are these already, as what runs can be from before them.
gate_renew() {
	[ -d /run/systemd/system ] && [ -e "$GATE_BIN" ] || return 0
	# shellcheck disable=SC2046 # one unit to a word
	set -- "$1" $(for gw_f in /etc/xogta/gate-*.on; do [ ! -e "$gw_f" ] || { gw_f=${gw_f##*/gate-}; echo "xogta-standby-gate@${gw_f%.on}"; }; done)
	[ $# -gt 1 ] || return 0
	gate_put "$1"; shift
	# By systemd in one step, which goes on when this is killed.
	systemctl restart "$@" || fail "the gate of a standby did not start again ($*): see journalctl -u for it. Nothing else was changed. Run this again"
}

# gate_files <cluster> <lib.sh>: the unit, on both hosts of a vault. It is on from here for
# a cluster that is made a standby later, by promote or rejoin.
gate_files() {
	[ -d /run/systemd/system ] || return 0
	gate_put "$2"
	put_file "$(gate_conf "$1").on" 0644 </dev/null
	systemctl enable "xogta-standby-gate@$1" >/dev/null 2>&1 || true
	systemctl restart "xogta-standby-gate@$1"
}

# gate_on <cluster> <lib.sh>: behind a standby that pg_create_standby has just made or kept,
# and that follows. The check passes once before anything is changed. When the standby does
# not come back through the gate, it gets its password back and goes on without.
gate_on() {
	[ -d /run/systemd/system ] || return 0
	gn_port=$(pg_port_of "$1")
	gn_up() {
		gn_n=0; until [ "$(su postgres -c "psql -d postgres -p $gn_port -Atqc 'SELECT status FROM pg_stat_wal_receiver'" 2>/dev/null)" = streaming ]; do
			gn_n=$((gn_n + 1)); [ "$gn_n" -lt "$1" ] || return 1; sleep 1
		done
	}
	gn_up 60 || { warn "the gate of $1 is not on: it does not follow its primary yet. Install again"; return 0; }
	gn_a=$(gate_around "$1"); [ -z "$gn_a" ] || { warn "the gate of $1 is $gn_a. Then install again"; return 0; }
	if ! pg_gated "$1"; then
		gate_peer "$1"
		gate_check "$1" || { warn "the gate of $1 is not on: $GATE_WHY"; return 0; }
	fi
	pg_gated "$1" || (umask 077; mkdir -p /run/xogta; : >"/run/xogta/gate-put-in-$1") # for in-sync in estate.sh
	gate_files "$1" "$2"
	pg_conninfo "$1" "$(pg_data_of "$1")"
	pg_ctlcluster "$PG_VERSION" "$1" reload >/dev/null
	sleep 1
	if gn_up 60; then say "the gate of $1 is on: it reaches its primary only when that has all it has"; return 0; fi
	gn_why=$(cat "/run/xogta-gate/$1.state" 2>/dev/null) || gn_why=""
	systemctl disable --now "xogta-standby-gate@$1" >/dev/null 2>&1 || true
	rm -f "$(gate_conf "$1").on"
	pg_conninfo "$1" "$(pg_data_of "$1")"
	pg_ctlcluster "$PG_VERSION" "$1" reload >/dev/null
	warn "the gate of $1 was taken off again: the standby did not come back through it ($gn_why)"
}

# pg_tls <cluster>: serve TLS from the estate's certificate.
#
# The vault reaches its database over TCP on this host's loopback, and the
# standby reaches it across the network; both carry wrapped keys and sealed
# card numbers. Without this the cluster keeps the distribution's self-signed
# certificate, the standby refuses it with "unknown ca", and the pair never
# forms — which is exactly what happened before this function existed.
# pg_heal <cluster>: puts right what keeps a cluster from starting and is not its data: the
# files pg_createcluster writes, which a power cut soon after can leave empty, and the
# certificates its configuration names, which are in its data directory. A drop-in that
# names some that are not there goes until pg_tls writes both back.
pg_heal() {
	he_etc="/etc/postgresql/$PG_VERSION/$1"
	# Every setting of ours is in conf.d. pg_createcluster takes the line that includes it from
	# createcluster.conf, which a cut in the package step can leave empty for good: Postgres
	# then starts without any of them, and says nothing.
	grep -Eqs "^[[:space:]]*include_dir[[:space:]]*=?[[:space:]]*'(conf\.d|$he_etc/conf\.d)/?'" "$he_etc/postgresql.conf" ||
		printf "include_dir = 'conf.d'\n" | add_to_file "$he_etc/postgresql.conf"
	[ -s "$he_etc/start.conf" ] || echo auto | put_file "$he_etc/start.conf" 0644 postgres:postgres
	for he_f in environment pg_ctl.conf pg_ident.conf; do
		[ -s "$he_etc/$he_f" ] || echo '# nothing set' | put_file "$he_etc/$he_f" 0644 postgres:postgres
	done
	[ -f "$he_etc/conf.d/20-xogta-tls.conf" ] || return 0
	if [ -f "/var/lib/postgresql/$PG_VERSION/$1/server.crt" ]; then
		pg_tls_files "$1" # a copy that is empty or damaged keeps it from starting
	else
		rm -f "$he_etc/conf.d/20-xogta-tls.conf"
	fi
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
	pg_conf_d "$(dirname "$conf")"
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
	pg_socket_rule "$cluster"
}

# pg_password_fits <port> <db> <role> <password>: false when the login has another password in the
# database than the one that is kept on this host. A copy of the vault's files can bring an old
# one back, which somebody may have stolen: that one is not to be given to the login again.
pg_password_fits() {
	! pg_password_refused "$@" || {
		warn "the password of $3 that is kept here is not the one it has in the database, as after a restore from an older copy. It gets a new one"
		return 1
	}
}
pg_password_refused() {
	# A login that is not there yet is refused with the same words.
	[ "$(local_db "$1" postgres "SELECT count(*) FROM pg_authid WHERE rolname = '$3' AND rolpassword IS NOT NULL")" = 1 ] || return 1
	case $(PGPASSWORD=$4 PGCONNECT_TIMEOUT=5 psql -X "host=localhost port=$1 dbname=$2 user=$3 sslmode=require" -Atqc 'SELECT 1' 2>&1 </dev/null) in *"password authentication failed"* ) ;; * ) return 1 ;; esac
}
# dsn_with <dsn> <login> <password>: that DSN with this login. By the shell itself: what is given to
# sed, or to any other program, is seen by everybody on the host who runs ps.
dsn_with() { printf '%s\n' "${1%%://*}://$2:$3@${1#*@}"; }

# pg_password_new <port> <role> <password> <file>...: after pg_app_role. When that gave the login
# another password, the services' files get it at once, as an install can end before it comes to
# them, and whoever is in with the old one is put out.
pg_password_new() {
	[ "$PASS_IS_NEW" = yes ] || return 0
	pn_port=$1 pn_role=$2 pn_pass=$3; shift 3
	for pn_f in "$@"; do
		[ -s "$pn_f" ] || continue
		pn_dsn=$(dsn_clean "$pn_f") || return 1
		dsn_with "$pn_dsn" "$pn_role" "$pn_pass" | put_file "$pn_f" 0400 "$(stat -c %U:%G "$pn_f")"
	done
	unset pn_pass pn_dsn
	local_db "$pn_port" postgres "SELECT count(pg_terminate_backend(pid, 5000)) FROM pg_stat_activity WHERE usename = '$pn_role'" >/dev/null
}

# pg_app_role <port> <db> <role> <password> [postgres]: the account a service connects as.
# Not postgres: a service that owns the cluster can drop it. It owns its database, unless the
# last word says that postgres does.
pg_app_role() {
	port=$1 db=$2 role=$3 pass=$4 owner=${5:-$3}
	# The password goes in on stdin, never as an argument: a psql command line
	# is visible in ps to every account on the box.
	su postgres -c "psql -d postgres -p $port -qtAc \"SELECT 1 FROM pg_roles WHERE rolname='$role'\"" | grep -q 1 ||
		printf "CREATE ROLE %s LOGIN;\n" "$role" |
			pg_own "$port" "-q -v ON_ERROR_STOP=1" >/dev/null
	# Set every run, like the replication role's. A role that survives a
	# re-install keeps the password from the previous one, and the services are
	# configured with the new one: the database then refuses its own
	# application with "password authentication failed", which looks like a
	# configuration error and is really a stale role.
	PASS_IS_NEW=no; ! pg_password_refused "$port" "$db" "$role" "$pass" || PASS_IS_NEW=yes
	scram=$(pg_scram "$pass") || exit 1
	printf "ALTER ROLE %s LOGIN PASSWORD '%s';\n" "$role" "$scram" |
		pg_own "$port" "-q -v ON_ERROR_STOP=1" >/dev/null
	su postgres -c "psql -d postgres -p $port -qtAc \"SELECT 1 FROM pg_database WHERE datname='$db'\"" | grep -q 1 ||
		su postgres -c "PGOPTIONS='-c synchronous_commit=local' createdb -p $port -O $owner $db"
	[ "$owner" = postgres ] || pg_own "$port" "-d $db -qc \"GRANT ALL ON SCHEMA public TO $role\"" >/dev/null
	# pg_stat_replication shows its columns as NULL to an unprivileged caller,
	# and both vaults read it to decide whether they may mint at all: without
	# this they see a standby with no sync_state and refuse to start. This is
	# the read-only monitoring role, not superuser.
	pg_own "$port" "-qc \"GRANT pg_read_all_stats TO $role\"" >/dev/null
}

# pg_wait_attached <port> [tries]: wait for the standby to be streaming at all,
# synchronously or not. This is the state the primary can reach on its own.
# vault_roles <port>: ends this when a login of the vaults has more than it was given. Until
# v1.11.0 a stolen one could become the superuser, and what that one did here nobody can tell.
vault_roles() {
	ro_not=$(local_db "$1" postgres "SELECT rolname || concat_ws(', ', CASE WHEN rolsuper THEN ' is a superuser' END, CASE WHEN rolcreaterole THEN ' may make roles' END, CASE WHEN rolcreatedb THEN ' may make databases' END,
	CASE WHEN rolbypassrls THEN ' sees every row' END, CASE WHEN rolreplication AND rolname <> 'replicator' THEN ' may copy the whole database' END) FROM pg_roles
	WHERE rolname IN ('keyvault_app', 'tok_app', 'tok_keys', 'replicator') AND (rolsuper OR rolcreaterole OR rolcreatedb OR rolbypassrls OR rolreplication AND rolname <> 'replicator')
UNION ALL SELECT m.rolname || ' is a member of ' || r.rolname FROM pg_auth_members a JOIN pg_roles m ON m.oid = a.member JOIN pg_roles r ON r.oid = a.roleid
	WHERE m.rolname IN ('keyvault_app', 'tok_app', 'tok_keys', 'replicator') AND NOT (r.rolname = 'pg_read_all_stats' AND m.rolname <> 'replicator') AND NOT (r.rolname = 'postgres' AND m.rolname = 'tok_keys')") ||
		fail "the database on port $1 did not say what its logins may do. Nothing was changed. Run this again"
	[ -z "$ro_not" ] || fail "a login of the vault has rights that Artio never gave it:
$ro_not
Take this host for lost: somebody was the superuser of its Postgres, or can be. Nothing was changed, and nothing here mends it. What to do is in docs/ESTATE.md, \"When a login has become more than that\""
	ro_su=$(local_db "$1" postgres "SELECT string_agg(rolname, ' ') FROM pg_roles WHERE rolsuper AND oid <> 10") || ro_su=""
	[ -z "$ro_su" ] || warn "the Postgres on port $1 has superusers that Artio did not make: $ro_su. They were left as they are. If nobody here made them, take this host for lost (docs/ESTATE.md, \"When a login has become more than that\")"
}

# vault_settings <port> <database>: takes away what was set for a vault's database or for its
# login. The login can set both, and with them keep everybody from connecting, or have their
# sessions begin with another search_path. Asked in the database postgres, where it can set nothing.
vault_settings() {
	[ "$(local_db "$1" postgres "SELECT pg_is_in_recovery()")" = f ] || return 0
	se_is=$(local_db "$1" postgres "SELECT string_agg(c, ', ') FROM pg_db_role_setting s, unnest(setconfig) c WHERE setdatabase = (SELECT oid FROM pg_database WHERE datname = '$2') OR setrole = (SELECT oid FROM pg_roles WHERE rolname = '$(login_of "$2")')") || return 1
	[ -n "$se_is" ] || return 0
	warn "$2 or its login $(login_of "$2") had settings of its own, which Artio does not set. They are taken away: $se_is"
	pg_own "$1" "-q -v ON_ERROR_STOP=1" >/dev/null <<SQL
ALTER DATABASE $2 RESET ALL;
ALTER ROLE $(login_of "$2") RESET ALL;
ALTER ROLE $(login_of "$2") IN DATABASE $2 RESET ALL;
SQL
}

# custody_ours <port>: ends this when custody's database has something in it that a login can have
# put there. What belongs to a superuser, and extensions with all of theirs, is taken for what it
# is. Artio's own tables may belong to the login, as a rotation could leave them until v1.11.0:
# custody_takeover takes those over. But they have no trigger, rule or policy, and no function in
# a check, a default or an index but three of Postgres's own, and its casts. It reads the
# catalogs alone, and waits for no lock on a table, which somebody can hold for hours. Postgres
# takes one to print an expression, so what is read is the expression as it is stored, where
# functions are numbers: those of others begin at 16384.
custody_ours() {
	co_not=$(local_db "$1" tokenization "SELECT line FROM ($(custody_look)) l ORDER BY o, line") || fail "custody's database did not say what is in it, so nothing was done with it. Run this again"
	[ -z "$co_not" ] || fail "in custody's database is something that Artio did not put there, and that the services' login could have: code that would run with other rights than its own. ${2:-Nothing was changed.} Find out whose it is before anything else, and keep a copy of it: somebody may have the password of tok_app (docs/ESTATE.md, \"What a stolen login of a vault's database can do\"). To remove it, as root on this host, run
  su postgres -c \"PGOPTIONS='-c search_path=pg_catalog' psql -X -p $1 -d tokenization\"
and there what of this is to go. Never with CASCADE, which would take cards along. A line that begins with -- is for you to decide:
$co_not
Then run this again. It can name something more that this was in front of"
}
# Custody's own tables: the names that tok-schemagen and a rotation give them, and the partitions
# of these, whatever they are called.
CUSTODY_TABLES="WITH RECURSIVE named AS (SELECT oid FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r', 'p') AND relname ~ '^((pan_index|vault)(_v[0-9]+)?(_p[0-9]+)?|delta_watermark(_v[0-9]+)?|reveal_(grant_(window|span|slot|rate)|run_count)|export_approval|custody_vault|index_key_check|key_version)\$'
	UNION SELECT inhrelid FROM pg_inherits JOIN named ON inhparent = named.oid) SELECT oid FROM named"
custody_look() {
	cat <<SQL
WITH tables AS (
	SELECT c.oid, c.oid::regclass::text AS name, c.oid IN ($CUSTODY_TABLES) AS ours, NOT rolsuper AS theirs,
		CASE relkind WHEN 'p' THEN true ELSE coalesce((pg_stat_file(pg_relation_filepath(c.oid), true)).size, 0) > 0 END AS rows, relispartition
	FROM pg_class c JOIN pg_namespace n ON n.oid = relnamespace JOIN pg_roles r ON r.oid = relowner WHERE relkind IN ('r', 'p') AND (c.oid IN ($CUSTODY_TABLES) OR NOT rolsuper)
), expressions AS (
	SELECT conrelid AS t, format('ALTER TABLE %s DROP CONSTRAINT %I;', conrelid::regclass, conname) AS line, contype IN ('p', 'u', 'n') AS fine, conbin::text AS tree FROM pg_constraint WHERE coninhcount = 0
	UNION ALL SELECT adrelid, format('ALTER TABLE %s ALTER COLUMN %I DROP DEFAULT;', adrelid::regclass, attname), false, adbin::text FROM pg_attrdef JOIN pg_attribute ON attrelid = adrelid AND attnum = adnum
), lines AS (
	SELECT 1 AS o, format('DROP TRIGGER %s;', (pg_identify_object('pg_trigger'::regclass, oid, 0)).identity) AS line FROM pg_trigger WHERE NOT tgisinternal AND tgparentid = 0
	UNION ALL SELECT 1, format('DROP %s %s;', upper(i.type), i.identity) FROM pg_policy p JOIN tables ON polrelid = tables.oid, pg_identify_object('pg_policy'::regclass, p.oid, 0) i
	UNION ALL SELECT 1, format('DROP RULE %I ON %s;', rulename, name) FROM pg_rewrite JOIN tables ON ev_class = tables.oid
	UNION ALL SELECT 1, line FROM expressions JOIN tables ON t = tables.oid WHERE NOT fine AND (tree IS NULL OR regexp_replace(tree, ':location [0-9]+', '', 'g') ~ ':[a-z_]+ [0-9]{5,}' OR EXISTS
		(SELECT 1 FROM regexp_matches(tree, ':funcid ([0-9]+)', 'g') f WHERE f[1]::oid NOT IN (SELECT unnest(ARRAY['octet_length(bytea)', 'now()', 'gen_random_uuid()']::regprocedure[])::oid UNION SELECT castfunc FROM pg_cast WHERE oid < 16384)))
	UNION ALL SELECT 1, format('DROP INDEX %s;', indexrelid::regclass) FROM pg_index JOIN tables ON indrelid = tables.oid JOIN pg_class c ON c.oid = indexrelid
		WHERE NOT c.relispartition AND (indexprs IS NOT NULL OR indpred IS NOT NULL OR EXISTS (SELECT 1 FROM unnest(indclass::oid[]) x WHERE x >= 16384))
	UNION ALL SELECT DISTINCT 2, format('-- %s has a column of a type that is not one of Postgres. See what it is; Artio has no such column', name) FROM pg_attribute JOIN tables ON attrelid = tables.oid WHERE atttypid >= 16384 AND NOT attisdropped
	UNION ALL SELECT 2, format('-- %s has rows, belongs to the login, and is not one of Artio''s tables. See whose they are. If somebody needs them, take them to a database of their own, and then this away', name) FROM tables WHERE theirs AND NOT ours AND rows AND NOT relispartition
	UNION ALL SELECT 4, format('DROP TABLE %s;', name) FROM tables WHERE theirs AND NOT ours AND NOT rows AND NOT relispartition
	UNION ALL SELECT CASE i.type WHEN 'view' THEN 3 WHEN 'type' THEN 5 WHEN 'schema' THEN 7 ELSE 6 END, format('DROP %s %s;', upper(i.type), i.identity)
	FROM pg_shdepend d JOIN pg_roles r ON r.oid = refobjid AND NOT rolsuper, pg_identify_object(d.classid, d.objid, d.objsubid) i
	WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database()) AND refclassid = 'pg_authid'::regclass AND deptype = 'o' AND classid NOT IN ('pg_default_acl'::regclass, 'pg_largeobject'::regclass)
		AND NOT (classid = 'pg_class'::regclass AND (objid IN (SELECT oid FROM tables) OR EXISTS (SELECT 1 FROM pg_depend p WHERE p.classid = d.classid AND p.objid = d.objid AND p.refclassid = d.classid AND p.deptype IN ('a', 'i'))))
		AND NOT (classid = 'pg_namespace'::regclass AND i.identity = 'public')
	UNION ALL SELECT 8, CASE WHEN EXISTS (SELECT 1 FROM pg_class c WHERE c.relnamespace <> n.oid AND relname = 'pan_index' AND relkind = 'p') THEN 'ALTER SCHEMA public RENAME TO public_set_aside;' ELSE 'ALTER SCHEMA public OWNER TO pg_database_owner;' END
	FROM pg_namespace n JOIN pg_roles r ON r.oid = nspowner WHERE nspname = 'public' AND rolname <> 'pg_database_owner' AND NOT rolsuper
	UNION ALL SELECT DISTINCT 9, format('ALTER SCHEMA %I RENAME TO public;', nspname) FROM pg_class c JOIN pg_namespace n ON n.oid = relnamespace WHERE relname = 'pan_index' AND relkind = 'p' AND nspname NOT IN ('public', 'public_set_aside')
	UNION ALL SELECT 1, format('ROLLBACK PREPARED %L;', gid) FROM pg_prepared_xacts WHERE database = current_database()
) SELECT o, regexp_replace(line, '[[:cntrl:]]', '?', 'g') AS line FROM lines
SQL
}

# keys_login_off <port>: the login that a command on custody's keys has, with the rights of postgres, is none any more, and what it had open ends.
keys_login_off() {
	local_db "$1" postgres "ALTER ROLE tok_keys NOLOGIN PASSWORD NULL; REVOKE postgres FROM tok_keys; SELECT count(pg_terminate_backend(pid, 5000)) FROM pg_stat_activity WHERE usename = 'tok_keys'" >/dev/null
}
# keys_login_ends <port>: takes away the one that a command left which was killed. A command that is at work keeps its own: estate.sh has its directory in
# memory for as long.
keys_login_ends() {
	[ "$(local_db "$1" postgres "SELECT pg_is_in_recovery()")" = f ] || return 0
	ke_is=$(local_db "$1" postgres "SELECT count(*) FROM pg_roles r WHERE rolname = 'tok_keys' AND (rolcanlogin OR EXISTS (SELECT 1 FROM pg_auth_members m WHERE m.member = r.oid AND m.roleid = 'postgres'::regrole))") || return 1
	case $ke_is in 0 ) return 0 ;; 1 ) ;; * ) return 1 ;; esac
	if [ "${VAULT:-}" != custody ] || [ -z "${KEY_CUSTODY_LOCK:-}" ]; then
		[ ! -d /run/xogta/key-custody-custody ] || { warn "a command on custody's keys is at work, or was cut short: its login tok_keys stays (estate.sh key-custody custody clear)"; return 0; }
	fi
	keys_login_off "$1" || return 1
	warn "a command on custody's keys that was killed had left its login tok_keys, with the rights of postgres. It is none any more"
}

# custody_rights <port> [keys]: the database and its tables belong to postgres, and the services
# log in as tok_app, which reads and writes rows and makes nothing. Up to v1.11.0 it owned the
# database and could make triggers. What tables come later get the same by the default
# privileges. With "keys", when the services have written which vault this is and what k_index
# was, they only read that from here on. They write down which versions of the keys they use, and
# none may say that one was retired: rotate and tok-keys do both of those, with a login that
# exists while they run (key-custody.sh, database_login).
custody_rights() {
	# What a session of it began while it still could, and has not committed, would come after
	# the look. So once the rights are gone every session of it ends, if they were not in
	# order: the services connect again. If they were, only one that has a lock which no read
	# or write of rows takes, as one can be left when an install ended just here. So does a
	# session of anybody else but a superuser that makes something: the login can have let it.
	cr_all=$(local_db "$1" tokenization "SELECT pg_get_userbyid(datdba) <> 'postgres' OR has_database_privilege('tok_app', oid, 'CREATE, TEMPORARY') OR has_schema_privilege('tok_app', 'public', 'CREATE')
	OR EXISTS (SELECT 1 FROM pg_class WHERE relkind IN ('r', 'p') AND oid >= 16384 AND (relowner = 'tok_app'::regrole OR has_table_privilege('tok_app', oid, 'TRIGGER, TRUNCATE, REFERENCES'))) FROM pg_database WHERE datname = current_database()") || return 1
	cr_ends() {
		local_db "$1" postgres "SELECT count(pg_terminate_backend(pid, 5000)) FROM pg_stat_activity a JOIN pg_roles r ON r.oid = usesysid AND NOT rolsuper WHERE datname = 'tokenization' AND ('$cr_all' = 't' AND usename = 'tok_app' OR EXISTS
(SELECT 1 FROM pg_locks l WHERE l.pid = a.pid AND (locktype = 'object' OR usename = 'tok_app' AND locktype = 'relation' AND mode IN ('ShareUpdateExclusiveLock', 'ShareRowExclusiveLock', 'ExclusiveLock', 'AccessExclusiveLock'))))" >/dev/null
	}
	cr_who=$(local_db "$1" tokenization "$(custody_acl) SELECT pg_get_userbyid(grantee) || CASE WHEN bool_or(more) THEN ' had more than the right to read in custody''s database, ' || coalesce(string_agg(DISTINCT rights, ', '), 'and could give it to others') || '. That is taken away' ELSE ' may read in custody''s database. That is left as it is' END FROM has WHERE other GROUP BY grantee") || return 1
	[ -z "$cr_who" ] || printf '%s\n' "$cr_who" | while read -r cr_l; do warn "the role $cr_l"; done
	cr_n=0 cr_done=no
	until [ "$cr_done" = yes ] || [ "$cr_n" -ge 5 ]; do
		cr_n=$((cr_n + 1))
		cr_ends "$1" && custody_grants "$@" && cr_ends "$1" && custody_takeover "$@" && cr_done=yes || sleep 1
	done
	[ "$cr_done" = yes ] || warn "custody's tables may be held by: $(custody_held "$1")"
	# Also where that failed: what is there can be the reason, and is what somebody has to see.
	custody_ours "$1" "Only the rights of tok_app were taken away."
	[ "$cr_done" = yes ]
}
# custody_held <port>: who has a lock on one of its tables.
custody_held() { local_db "$1" tokenization "SELECT string_agg(DISTINCT format('%s (pid %s, %s, since %s)', usename, a.pid, state, xact_start), ', ') FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid WHERE locktype = 'relation' AND relation IN ($CUSTODY_TABLES) AND a.pid <> pg_backend_pid()"; }
# custody_acl: who has a right on what in custody's schema, but for its owner, as the start of a
# query. "other" is a role that is none of Artio's nor of Postgres's: somebody here made it.
custody_acl() {
	cat <<SQL
WITH objects AS (
	SELECT c.oid, relkind, relowner, relacl AS acl FROM pg_class c WHERE relkind IN ('r', 'p', 'v', 'm', 'f', 'S') AND (relnamespace = 'public'::regnamespace OR c.oid IN ($CUSTODY_TABLES))
		AND NOT EXISTS (SELECT 1 FROM pg_depend WHERE classid = 'pg_class'::regclass AND objid = c.oid AND deptype = 'e')
), acls AS (
	SELECT oid, relkind, relowner, acl, NULL AS col FROM objects WHERE acl IS NOT NULL UNION ALL SELECT oid, relkind, relowner, attacl, quote_ident(attname) FROM objects JOIN pg_attribute ON attrelid = oid WHERE attacl IS NOT NULL
), has AS (
	SELECT CASE relkind WHEN 'S' THEN 'SEQUENCE ' ELSE 'TABLE ' END || oid::regclass AS name, col, grantee, bool_or(privilege_type = 'SELECT') AS reads, grantee >= 16384 AND pg_get_userbyid(grantee) NOT IN ('tok_app', 'tok_keys', 'keyvault_app', 'replicator') AS other,
		bool_or(privilege_type <> 'SELECT' OR is_grantable) AS more, bool_or(is_grantable) AS options, string_agg(DISTINCT privilege_type, ', ') FILTER (WHERE privilege_type <> 'SELECT') AS rights
	FROM acls, aclexplode(acl) WHERE grantee <> relowner GROUP BY 1, 2, 3
)
SQL
}
# custody_set [keys]: the rights in custody's database, as statements: everything goes from everybody
# but the owner, and then each of Artio's logins gets what it needs. They are set and not
# subtracted, as the login could give rights to others while it owned something. A role that
# somebody here made keeps SELECT where it has it. Nobody has TEMP: a function can be made there.
custody_set() {
	# Everybody, and a role that somebody here made, may still connect and name what is there.
	cs_stays="(grantee = 0 OR grantee >= 16384 AND pg_get_userbyid(grantee) NOT IN ('tok_app', 'tok_keys', 'keyvault_app', 'replicator'))"
	cat <<SQL
SELECT format('REVOKE %s ON DATABASE tokenization FROM %s CASCADE', CASE WHEN stays THEN 'CREATE, TEMPORARY' ELSE 'ALL' END, who), CASE WHEN stays THEN format('REVOKE GRANT OPTION FOR CONNECT ON DATABASE tokenization FROM %s CASCADE', who) END
FROM (SELECT 'PUBLIC' AS who, true AS stays UNION SELECT CASE grantee WHEN 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(grantee)) END, $cs_stays FROM pg_database, aclexplode(datacl) WHERE datname = 'tokenization' AND grantee <> datdba) w \\gexec
GRANT CONNECT ON DATABASE tokenization TO tok_app;
SELECT format('REVOKE %s ON SCHEMA public FROM %s CASCADE', CASE WHEN stays THEN 'CREATE' ELSE 'ALL' END, who), CASE WHEN stays THEN format('REVOKE GRANT OPTION FOR USAGE ON SCHEMA public FROM %s CASCADE', who) END
FROM (SELECT DISTINCT CASE grantee WHEN 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(grantee)) END AS who, $cs_stays AS stays FROM pg_namespace, aclexplode(nspacl) WHERE nspname = 'public' AND grantee <> nspowner) w \\gexec
GRANT USAGE ON SCHEMA public TO tok_app;
-- All of it is worked out before the first is run. A role can have its right to read from another
-- one, and loses it with that one's option to give it: so whoever may read is given it again, last.
$(custody_acl), who AS (SELECT *, CASE grantee WHEN 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(grantee)) END AS who FROM has)
SELECT line FROM (
	SELECT 1 AS o, CASE WHEN other THEN format('REVOKE %s ON %s FROM %s CASCADE', rights, name, who) ELSE format('REVOKE ALL ON %s FROM %s CASCADE', name, who) END AS line FROM who WHERE NOT other OR rights IS NOT NULL
	UNION ALL SELECT 1, format('REVOKE GRANT OPTION FOR SELECT ON %s FROM %s CASCADE', name, who) FROM who WHERE other AND options
	UNION ALL SELECT 2, format('GRANT SELECT%s ON %s TO %s', ' (' || col || ')', name, who) FROM who WHERE other AND reads
) l ORDER BY o \\gexec
SELECT format('GRANT SELECT, INSERT, UPDATE, DELETE ON %s TO tok_app', oid::regclass) FROM ($CUSTODY_TABLES) t \\gexec
SELECT format('GRANT SELECT, USAGE ON SEQUENCE %s TO tok_app', objid::regclass) FROM pg_depend JOIN pg_class c ON c.oid = objid AND relkind = 'S' WHERE classid = 'pg_class'::regclass AND refclassid = classid AND deptype IN ('a', 'i') AND refobjid IN ($CUSTODY_TABLES) \\gexec
${1:+REVOKE INSERT, UPDATE, DELETE ON public.custody_vault, public.index_key_check, public.key_version FROM tok_app;
GRANT INSERT (kind, version, check_value, used), UPDATE (used) ON public.key_version TO tok_app;}
SELECT format('ALTER DEFAULT PRIVILEGES FOR ROLE %I%s REVOKE ALL ON %s FROM %s', pg_get_userbyid(defaclrole), CASE WHEN defaclnamespace <> 0 THEN ' IN SCHEMA ' || defaclnamespace::regnamespace ELSE '' END,
	CASE defaclobjtype WHEN 'r' THEN 'TABLES' WHEN 'S' THEN 'SEQUENCES' WHEN 'f' THEN 'FUNCTIONS' WHEN 'T' THEN 'TYPES' ELSE 'SCHEMAS' END, CASE grantee WHEN 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(grantee)) END)
FROM (SELECT DISTINCT defaclrole, defaclnamespace, defaclobjtype, grantee FROM pg_default_acl, aclexplode(defaclacl) WHERE defaclrole IN ('postgres'::regrole, 'tok_app'::regrole) AND grantee <> defaclrole) d \\gexec
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO tok_app;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT SELECT, USAGE ON SEQUENCES TO tok_app;
SQL
}
custody_grants() {
	{
		printf "SET lock_timeout = '10s';\nBEGIN;\nSELECT 'ALTER DATABASE tokenization OWNER TO postgres' FROM pg_database WHERE datname = 'tokenization' AND pg_get_userbyid(datdba) <> 'postgres' \\\\gexec\n"
		custody_set "${2:-}"
		echo 'COMMIT;'
	} | pg_own "$1" "-d tokenization -q -v ON_ERROR_STOP=1" >/dev/null
}
# custody_takeover <port> [keys]: Artio's own tables that belong to the login go to postgres, all of
# them or none: a partition can have been put in while that waited. They are looked at under the
# lock that the change of the owner takes, and
# before anybody sees it: once they are the superuser's, his autovacuum runs what an index has.
custody_takeover() {
	[ "$(local_db "$1" tokenization "SELECT count(*) FROM pg_class WHERE relowner = 'tok_app'::regrole AND oid IN ($CUSTODY_TABLES)")" != 0 ] || return 0
	{
		cat <<SQL
SET lock_timeout = '10s';
BEGIN;
SELECT format('ALTER TABLE %s OWNER TO postgres', oid::regclass) FROM pg_class WHERE relowner = 'tok_app'::regrole AND oid IN ($CUSTODY_TABLES) \\gexec
SELECT EXISTS (SELECT 1 FROM ($(custody_look)) l) OR EXISTS (SELECT 1 FROM pg_class JOIN pg_roles r ON r.oid = relowner WHERE pg_class.oid IN ($CUSTODY_TABLES) AND NOT rolsuper) AS found \\gset
\\if :found
DO \$\$ BEGIN RAISE EXCEPTION 'what belongs to tok_app was not taken over, as something is there that Artio did not make'; END \$\$;
\\endif
SQL
		custody_set "${2:-}"
		echo 'COMMIT;'
	} | pg_own "$1" "-d tokenization -q -v ON_ERROR_STOP=1" >/dev/null
}

pg_wait_attached() {
	# Twice a second: in an install over a vault in use tokenize waits for what comes after this.
	port=$1 tries=$((${2:-180} * 4))
	while [ "$tries" -gt 0 ]; do
		state=$(su postgres -c "psql -d postgres -p $port -qtAc \"SELECT state FROM pg_stat_replication WHERE application_name='standby1'\"" 2>/dev/null || true)
		[ "$state" = streaming ] && return 0
		[ $((tries % 60)) -ne 20 ] || say "  still waiting for the standby to attach to port $port"
		tries=$((tries - 1))
		given_up 0.5
	done
	return 1
}

# ------------------------------------------------------------- an Orchestra Agent --
#
# An Agent before v1.7.0 leaves its job when it is stopped, or when the Master's host takes the way to the bus from it. The job that runs is begun again
# from its start then, also when it had ended well, and what it loaded can be there twice. From v1.7.0 on an Agent lets its job end and reports it.
AGENT=xogta-orchestra-agent
# agent_jobs: the jobs that run in the Agent's container now, one to a line: the contract that a load is of, or the program's name. The Agent starts
# each as a child of its own; what "docker exec" starts is none. 1 when Docker does not say, or no Agent is among them.
agent_jobs() {
	aj_top=$(docker top "$AGENT" -eo pid,ppid,args 2>&1) || { printf '%s\n' "$aj_top" | tail -n 1 >&2; return 1; }
	aj_f=$(mktemp)
	printf '%s\n' "$aj_top" | awk 'NR > 1 { p[NR] = $1; of[NR] = $2; there[$1] = 1; $1 = $2 = ""; sub(/^ +/, ""); is[NR] = $0 }
		END { for (i in p) if (!(of[i] in there) && is[i] ~ /artio_orchestra_agent|artio-orchestra-agent/) agent = p[i]; for (i in p) if (of[i] == agent) print is[i]; exit agent == "" }' >"$aj_f" ||
		{ rm -f "$aj_f"; echo "its container runs, and no Agent is seen in it" >&2; return 1; }
	sed -E -e 's#^.*/artio-run run ([^ ]*/)?([^ /]+)[.]yaml( .*)?$#\2#' -e t -e 's#^([^ ]*/)?([^ /]+)( .*)?$#\2#' "$aj_f" | sort; rm -f "$aj_f"
}
# agent_early: whether an Agent from before v1.7.0 runs here: 0 yes, 1 a later one does, or there is no Docker, 2 Docker does not say, 3 none runs. The container is asked for the setting that a later one
# has: the file has the new one's already after an install that was cut.
agent_early() {
	command -v docker >/dev/null 2>&1 || return 1
	ae_c=$(docker ps -q --filter "name=^$AGENT\$" 2>&1) || { printf '%s\n' "$ae_c" | tail -n 1 >&2; return 2; }
	[ -n "$ae_c" ] || return 3
	ae_e=$(docker container inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$ae_c" 2>&1) || { printf '%s\n' "$ae_e" | tail -n 1 >&2; return 2; }
	! printf '%s\n' "$ae_e" | grep -q '^ARTIO_ORCHESTRA_STOP_LIMIT_SECONDS='
}
# agent_says: for estate.sh, before it touches Orchestra's host: "early" when an Agent from before v1.7.0 is here, "job <name>" for each of its jobs, and
# then "end". A name is shown as far as it can be: that there is a job is said by the line. What Docker does not say is asked again, as a container may
# be ending just then. Where none runs, systemd has to say that none is wanted: one that it starts, or is about to start again, may take its job up once
# more. One that is not seen within a minute either is no answer, and neither is a systemd that says nothing.
agent_says() {
	as_n=0
	while :; do
		as_rc=0 as_max=8; agent_early || as_rc=$?
		case $as_rc in
			0 ) if as_j=$(agent_jobs); then echo early; [ -z "$as_j" ] || printf '%s\n' "$as_j" | LC_ALL=C tr -c ' -~\n' '?' | sed 's/^/job /'; break; fi ;;
			1 ) break ;;
			3 ) as_max=30 as_is=$(systemctl is-active "$AGENT.service" 2>/dev/null) || :; case $as_is in inactive | failed | unknown ) break ;; esac ;;
		esac
		as_n=$((as_n + 1))
		if [ "$as_n" -ge "$as_max" ]; then
			[ "$as_rc" != 3 ] || echo "no Agent is seen to run there, and systemd says of it: ${as_is:-nothing}. When it cannot start, run on that host: systemctl stop $AGENT. An install of that host starts the new one" >&2
			return 1
		fi
		sleep 2
	done
	echo end
}
# agent_idle: waits until such an Agent has no job, for $STOP_LIMIT seconds, before it is replaced.
agent_idle() {
	ai_n=0
	while :; do
		ai_said=$(agent_says 2>&1) || fail "whether a job of this host's Agent runs could not be told: $(printf '%s\n' "$ai_said" | tail -n 1). The Agent that was here goes on"
		printf '%s\n' "$ai_said" | grep -q '^job ' || return 0
		ai_j=$(printf '%s\n' "$ai_said" | sed -n 's/^job //p' | paste -sd, - | sed 's/,/, /g')
		[ "$ai_n" -lt "$STOP_LIMIT" ] || fail "a job of this host is still running, or a new one began: $ai_j. The Agent that is here is from before v1.7.0, and would be stopped in the middle of it. It goes on. On the machine that you run the estate from: sh estate.sh pause, again until none runs, and then install again"
		[ $((ai_n % 30)) != 0 ] || say "waiting for a job to end before its Agent is replaced: $ai_j"
		sleep 5; ai_n=$((ai_n + 5))
	done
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
	rm -f "/etc/xogta/alone-$cluster" # see pg_alone
	su postgres -c "psql -d postgres -p $port -qtAc 'SELECT pg_reload_conf()'" >/dev/null
}

# pg_alone <cluster> <port>: written by a promotion after which the vault has no standby, as the operator said that the other host is down. It has the
# timeline that began then, and goes when a standby is there. A primary without a standby and without this may be the one that was lost: a host that comes
# back starts its old database as the primary that it was.
pg_alone() {
	pa_t=$(su postgres -c "psql -d postgres -p $2 -Atqc 'SELECT left(pg_walfile_name(pg_current_wal_lsn()), 8)'") && [ "${#pa_t}" = 8 ] || fail "$1 does not say which timeline it is on, so that it leads the keyring's day alone could not be written down. Run this again"
	echo "$pa_t" | put_file "/etc/xogta/alone-$1" 0600
}

# pg_wait_sync <primary port>: the pair is not up until the primary says the
# standby is synchronous. Every gate in both vaults depends on this being true.
pg_wait_sync() {
	port=$1 tries=${2:-120}
	while [ "$tries" -gt 0 ]; do
		state=$(su postgres -c "psql -d postgres -p $port -qtAc \"SELECT sync_state FROM pg_stat_replication WHERE application_name='standby1'\"" 2>/dev/null || true)
		[ "$state" = sync ] && return 0
		[ $((tries % 30)) -ne 10 ] || say "  still waiting for the standby to be synchronous (it is ${state:-not attached})"
		tries=$((tries - 1))
		sleep 1
	done
	return 1
}

# until_in_sync <cluster> <port> <DSN file> <what for>: for what writes to the vault. Its programs ask once
# whether a commit is confirmed by a standby, and end when not; the install of the standby's host cuts that
# connection for some seconds. With a primary elsewhere (primary_at) that one is asked.
until_in_sync() {
	us_n=0 us_ask="SELECT coalesce(string_agg(application_name || ': ' || state || ', ' || sync_state, '; '), 'none is connected') || CASE WHEN bool_or(state = 'streaming' AND sync_state IN ('sync', 'quorum')) THEN ' IN SYNC' ELSE '' END FROM pg_stat_replication"
	while :; do
		if [ -n "${primary_at:-}" ]; then us_is=$(vault_db "$3" "$us_ask" 2>/dev/null) || us_is=""; else us_is=$(local_db "$2" postgres "$us_ask" 2>/dev/null) || us_is=""; fi
		case $us_is in *" IN SYNC" ) return 0 ;; esac
		us_is=${us_is:-the database does not answer}
		case ${primary_at:+here}$1 in here* ) us_c=$1 us_h="this host" ;; keyring ) us_c=keyring_standby us_h=${KEYRING_STANDBY_IP:-this host} ;; * ) us_c=custody_standby us_h=${CUSTODY_STANDBY_IP:-this host} ;; esac
		[ "$us_n" -lt "${SYNC_WAIT:-120}" ] || fail "$4 needs the standby of $1 (standby1, $us_c on $us_h), so that a failover loses nothing of it, and that one is not in sync with its primary after $us_n seconds ($us_is). Nothing of it was begun, and what runs here was left as it is. On $us_h look at: systemctl status postgresql@$PG_VERSION-$us_c xogta-standby-gate@$us_c. estate.sh verify says how the pair is. Then run this again"
		[ $((us_n % 15)) != 0 ] || say "  waiting for the standby of $1, on $us_h, to be in sync ($us_is)"
		us_n=$((us_n + 1)); sleep 1
	done
}

# pg_prewarm_all loads a database's tables and indexes into shared buffers,
# heaps first so the indexes are the ones that survive if they do not all fit.
# A cold vault reads every random page from disk instead, which is the
# difference between minting tens of thousands a second and hundreds.
pg_prewarm_all() {
	port=$1 db=$2
	local_db "$port" "$db" 'CREATE EXTENSION IF NOT EXISTS pg_prewarm SCHEMA public' >/dev/null 2>&1 || return 0
	vault_sql "$port" "$db" 'SELECT sum(public.pg_prewarm(relid::regclass)) FROM pg_stat_user_tables' >/dev/null 2>&1 || true
	vault_sql "$port" "$db" 'SELECT sum(public.pg_prewarm(indexrelid::regclass)) FROM pg_stat_user_indexes' >/dev/null 2>&1 || true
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
	printf "ARGS='%s'\n" "$2" | put_file "/etc/xogta/$1.args" 0644
	{
		printf '[Unit]\nStartLimitIntervalSec=0\n[Service]\nRestartSec=5\n'
		[ -z "${3:-}" ] || printf 'EnvironmentFile=%s\n' "$3"
		printf 'EnvironmentFile=/etc/xogta/%s.args\n' "$1"
	} | put_file "$_ml_d/10-bind.conf" 0644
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
		prom_d=$(mktemp -d)
		fetch_pinned "https://github.com/prometheus/prometheus/releases/download/v$v/prometheus-$v.linux-$a.tar.gz" "$want" "$prom_d/prom.tgz" ||
			{ warn "could not fetch prometheus; skipping the metrics server"; rm -rf "$prom_d"; return 0; }
		tar xzf "$prom_d/prom.tgz" -C "$prom_d"
		install -m 0755 "$prom_d/prometheus-$v.linux-$a/prometheus" /usr/local/bin/prometheus
		install -m 0755 "$prom_d/prometheus-$v.linux-$a/promtool" /usr/local/bin/promtool
		rm -rf "$prom_d"
		prom_bin=/usr/local/bin/prometheus
		say "prometheus $v installed from upstream (not in this distribution's archive)"
	fi
	ensure_user prometheus
	install -d -o prometheus -g prometheus -m 0750 /var/lib/prometheus /etc/prometheus
	copy_file /etc/xogta/prometheus.yml /etc/prometheus/prometheus.yml 0644 prometheus:prometheus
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
	apt_source grafana https://apt.grafana.com/gpg.key "deb [SIGNED] https://apt.grafana.com stable main" ||
		warn "could not fetch Grafana's signing key"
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
		_si_new=$(mktemp -d) || fail "no directory could be made in ${TMPDIR:-/tmp}"
		(
			umask 077
			cd "$_si_new" || exit 1
			openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
				-subj "/CN=object store internal CA" -keyout ca.key -out ca.crt 2>/dev/null &&
				openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
					-subj "/CN=object store internal" -keyout tls.key -out tls.csr 2>/dev/null &&
				printf 'subjectAltName = IP:127.0.0.1, DNS:localhost\nextendedKeyUsage = serverAuth, clientAuth\n' >tls.ext &&
				openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 3650 \
					-extfile tls.ext -out tls.crt 2>/dev/null
		)
		as_owner_of "$(dirname "$_si_dir")" install -d -m 0700 "$_si_dir"
		for _si_f in ca.crt tls.crt tls.key; do put_file "$_si_dir/$_si_f" 0600 "$2:$2" <"$_si_new/$_si_f"; done
		rm -rf "$_si_new"
		openssl verify -CAfile "$_si_dir/ca.crt" "$_si_dir/tls.crt" >/dev/null 2>&1 ||
			fail "could not make the object store's internal certificate"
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
		printf 's3.bucket.list\n' | timeout -k 5 60 weed shell -master "$1" 2>/dev/null |
			awk -v want="$2" '$1 == want { found = 1 } END { exit !found }' && return 0
		[ "$_br_try" != last ] || break
		[ "$_br_try" = 1 ] || sleep "${BUCKET_READY_PAUSE:-3}"
		_br_said=$(printf 's3.bucket.create -name %s\n' "$2" | timeout -k 5 60 weed shell -master "$1" 2>&1) || true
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

# ------------------------------------------------------------- the keyring's day --
#
# Once a day each host of the keyring runs this:
#   clean   what an erased key leaves in Postgres's own files and log is overwritten, by
#           artio-keyringd clean, one of them at work on each host (artio-keyring, ADR 0005)
#   dump    the database as it is then, encrypted for whoever keeps the backups, and sent to one or
#           two targets, each of which keeps the newest 30
#   dates   from what they keep, the day on which no dump has an erased person's wrapped key any more
# The host with the primary does the dump and the dates. docs/ESTATE.md, "The keyring's day".
#
# What decides is numbers and not dates, as a clock can jump. Each dump of ours has a number, in a
# list that we sign. The target has numbers of its own for the order in which they came. It deletes
# only when a new one has arrived whole.
#
# KD has what estate.sh push brings: for.pem, targets, secret. KDS is what the run writes.
KD=/etc/xogta/keyring-day KDS=/var/lib/xogta/keyring-day KD_BIN=/usr/local/lib/xogta/keyring-day.sh
KD_ANSWER=12000000 # what a target may say at once, in bytes: 31 lists, of 256 KB at most
KD_PIECE=${KD_PIECE:-256M} # of a dump, in one encrypted piece: opening one takes three times that in memory

# kd_now: the one place that asks the clock, in seconds.
kd_now() { date -u +%s; }
kd_date() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
# kd_here: the clusters of the keyring on this host.
kd_here() { pg_lsclusters -h | awk -v v="$PG_VERSION" '$1 == v && ($2 == "keyring" || $2 == "keyring_standby") { print $2 }'; }
# **Nothing here is in the vault's database as Postgres's superuser.** The daemon's login owns the
# tables, so whoever has it can put a trigger on one, or a view with a function in the place of one, and
# that runs with the rights of whoever writes or reads. SET ROLE does not help, as such code can take it
# back. So kd_q logs in as the owner itself, over the socket: that session cannot get more. The dump is
# made like that too, and is the same. The superuser asks kd_su, in the database "postgres" alone,
# where the daemon can make nothing.
KD_OWNER=keyvault_app
# kd_q [<timeout ...>] <statement on stdin>: asks the vault's database, at $kd_port. It waits for no standby.
# The rows of dumps are taken in READ COMMITTED alone, whatever is the default here.
kd_q() { su postgres -c "PGOPTIONS='-c default_transaction_isolation=read\\ committed -c synchronous_commit=local -c statement_timeout=0 -c idle_in_transaction_session_timeout=0' ${1:-} psql -XqAt -v ON_ERROR_STOP=1 -p $kd_port -U $KD_OWNER -d keyring"; }
# kd_su <port> <statement on stdin>
kd_su() { su postgres -c "PGOPTIONS='-c synchronous_commit=local -c search_path=pg_catalog' psql -XqAt -v ON_ERROR_STOP=1 -p $1 -d postgres"; }
# kd_rules <cluster> [<address of the standby>]: who may log in for this: this host's postgres as the
# tables' owner, and from the standby its part of the clean-up, by a certificate of the estate. Before
# all others, as the first line that fits decides.
kd_rules() {
	pg_socket_login "$(pg_port_of "$1")" || return 1
	kl_e="/etc/postgresql/$PG_VERSION/$1" kl_new="" kl_of=""
	if [ -n "${2:-}" ]; then
		kl_of=$(openssl x509 -noout -subject -nameopt multiline -in /etc/xogta/tls/host.crt | sed -n 's/^ *commonName *= [^.]*\.//p' | sed 's/[.]/\\./g')
		[ -n "$kl_of" ] || return 1
		kl_new="hostssl keyring keyring_clean $2/32 cert map=keyring_clean # xogta keyring-day"
	fi
	# Read as postgres, whose files they are, and once: what cannot be read is not written anew.
	kl_h=$(as_owner_of "$kl_e" timeout 60 cat "$kl_e/pg_hba.conf") && kl_i=$(as_owner_of "$kl_e" timeout 60 cat "$kl_e/pg_ident.conf") && [ -n "$kl_h" ] || return 1
	# The rule of pg_socket_login stays the first.
	kl_hba() { printf '%s\n' "$kl_h" | sed -n 1p; [ -z "$kl_new" ] || echo "$kl_new"; printf '%s\n' "$kl_h" | sed -e 1d -e '/# xogta keyring-day$/d'; }
	kl_map() { printf '%s\n' "$kl_i" | sed '/^keyring_clean /d'; [ -z "$kl_of" ] || echo "keyring_clean /^[^.]+\\.$kl_of\$ keyring_clean"; }
	[ "$(printf '%s\n' "$kl_h" | sed -n '/# xogta keyring-day$/p')" != "$kl_new" ] || [ "$(kl_map)" != "$kl_i" ] || return 0
	put_output "$kl_e/pg_hba.conf" 0640 postgres:postgres kl_hba && put_output "$kl_e/pg_ident.conf" 0640 postgres:postgres kl_map || return 1
	pg_ctlcluster "$PG_VERSION" "$1" reload >/dev/null; sleep 1
}
# kd_says <step> <ok, warn or fail> <what>: for verify, and in the journal.
kd_says() { ky_t=$(printf '%s' "$3" | tr '\n\t' '  ' | LC_ALL=C tr -cd ' -~'); printf '%s %s %s\n' "$1" "$2" "$ky_t" >>"$KDS/result.new"; echo "$1: $ky_t"; [ "$2" != fail ] || kd_bad=yes; }
# kd_sign <file>: its signature, by the secret that the vault's hosts and the operator have.
kd_sign() { KD_KEY=$(cat "$KD/secret") perl -MDigest::SHA=hmac_sha256_hex -e 'local $/; print hmac_sha256_hex(<STDIN>, $ENV{KD_KEY})' <"$1"; }
# kd_ask <target> <command>: what the target's own program answers. Its host key is the one that the
# inventory names, and the login can run that program alone.
# It may take so long and say so much, and no more: $KD_ANSWER, and 4 KB of errors.
kd_ask() { # kd_ask <target> <command> [<seconds>]
	ka_at=${1#*@} ka_port=22; case $ka_at in *:* ) ka_port=${ka_at##*:} ka_at=${ka_at%:*} ;; esac
	{ { timeout -k 10 "${3:-${KD_PATIENCE:-300}}" ssh -F /dev/null -i "$KD/login" -p "$ka_port" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$KD/known_hosts" -o GlobalKnownHostsFile=/dev/null \
		-o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "${1%%@*}@$ka_at" "$2" 2>&1 >&3 ||
		case $? in 124 | 137 ) echo "it did not answer in ${3:-${KD_PATIENCE:-300}} seconds" ;; esac; } | head -c 4000 >&2; } 3>&1 | head -c "$KD_ANSWER"
}

kd_run() {
	[ -s "$KD/targets" ] && [ -s "$KD/for.pem" ] || { echo "the inventory names no target for the keyring's dumps any more"; return 0; }
	umask 077; mkdir -p "$KDS"
	# verify takes the lock for a moment, to see whether a run is at work.
	exec 9>"$KDS/lock"; flock -w 5 9 || { echo "another run is at work here; this one ends"; return 0; }
	: >"$KDS/result.new"; kd_bad=no kd_port="" kd_lead="" kd_has=""
	sync "$KDS" # it is there until this run is through: see kd_result
	# Two empty answers would be the same, and a dump of nobody's ours.
	[ -n "$(kd_sign /dev/null)" ] || { kd_says run fail "no signature can be made or checked: it needs $KD/secret, and perl with Digest::SHA (apt-get install perl)"; kd_end; return 1; }
	# An install restarts the database, and a key-custody command the vault.
	kw_n=0; while pgrep -f '/xogta/release/install[.]sh --role' >/dev/null || [ -d /run/xogta/key-custody-keyring ]; do
		kw_n=$((kw_n + 1)); [ "$kw_n" -lt "${KD_WAIT:-120}" ] || { kd_says run fail "an install or a key-custody command was at work on this host for two hours, so nothing was done"; kd_end; return 1; }
		sleep 60
	done
	pg_lsclusters -h >/dev/null 2>&1 || { kd_says run fail "pg_lsclusters fails, so which databases are here is not known, and nothing was done. Run it on this host: it says what it cannot read"; kd_end; return 1; }
	kd_use="" # those that answered, and whose login rules are right. The clean-up and the dump do their part with these, beside one that does not answer
	for kr_c in $(kd_here); do
		kr_p=$(pg_port_of "$kr_c"); kr_is=$(su postgres -c "psql -d postgres -p $kr_p -Atqc 'SELECT pg_is_in_recovery()'" 2>/dev/null) || kr_is=""
		case $kr_is in f ) [ -z "$kd_lead" ] || { kd_says run fail "there are two primaries on this host, $kd_lead and $kr_c: see estate.sh verify"; kd_end; return 1; }; kd_lead=$kr_c kd_port=$kr_p ;; t ) kd_use="$kd_use $kr_c" ;; * ) kd_says run fail "$kr_c does not answer, and nothing in it was cleaned up" ;; esac
	done
	[ -n "$(kd_here)" ] || kd_says run fail "this host has no database of the keyring"
	kd_odd=""
	for kr_c in $kd_use; do (kd_rules "$kr_c") || { kd_says run fail "the login rules of $kr_c could not be read or written, and nothing in it was cleaned up"; kd_use=$(printf '%s' "$kd_use " | sed "s/ $kr_c / /; s/ \$//"); }; done
	# The standby can be without its connection for the moment, as after this host was off at the hour of the run. Without its address its part of the
	# clean-up is not let in, and the
	# clean-up's own program on the standby's host ends when that follows nobody, so both sides wait here.
	kr_n=0; until kd_attached || [ "$kr_n" -ge "${KD_ATTACH_WAIT:-120}" ]; do kr_n=$((kr_n + 2)); sleep 2; done
	# All that a run writes is in the vault's database, and its dump takes the day's place at the targets.
	[ -z "$kd_lead" ] || kd_leads || { kd_says run fail "$kd_lead is a primary, and no standby is connected to it. The vault can be on the other host by now, so nothing was written or dumped here. Nobody is taken in or erased without a standby: the newest dump lacks nothing from after that one went. It is begun again today once a standby is connected; estate.sh verify says whose vault it is and what to run"; kd_end; return 1; }
	kr_s=$(kd_standby)
	[ -z "$kd_lead" ] || if (kd_rules "$kd_lead" "$kr_s"); then kd_use="$kd_lead$kd_use"; else kd_says run fail "the login rules of $kd_lead could not be read or written, or this host's certificate does not say which estate it is of. So nothing was cleaned up, on the standby's host neither"; kd_use=""; fi
	# Before the dump, so that nothing copied after it has the keys. The dump does not depend on it: it
	# reads rows.
	kd_clean || true
	if [ -n "$kd_lead" ]; then
		kd_dump || true
		kd_dates || true
	else [ "$kd_bad" = yes ] || kd_says run ok "the primary is on the other host, which makes the dump"; fi
	kd_end; [ "$kd_bad" = no ]
}

# kd_again: starts today's run once more when this host's record of it is not one of a good end: it was cut, a step of it failed, or it left the dump to
# a primary on the other host, and the primary is here now. Three times for a day, and only on that day, by UTC: the targets take one dump for each
# day of theirs, so one after midnight would be the next day's. A dump that arrived whole is not made again, as the run asks the targets first.
# A primary that does not lead, see kd_leads, begins nothing.
kd_again() {
	[ -s "$KD/targets" ] && [ -s "$KD/for.pem" ] || return 0
	[ -e "$KDS/result" ] || [ -e "$KDS/result.new" ] || return 0 # it never ran here
	kg_h=$(cut -d: -f1 "$KD/time") kg_m=$(cut -d: -f2 "$KD/time") kg_now=$(kd_now)
	kg_due=$((kg_now / 86400 * 86400 + ${kg_h#0} * 3600 + ${kg_m#0} * 60))
	[ "$kg_now" -ge $((kg_due + 120)) ] || return 0
	flock -n "$KDS/lock" true || return 0 # one is at work
	kd_lead=""
	for kg_c in $(kd_here); do case $(su postgres -c "psql -d postgres -p $(pg_port_of "$kg_c") -Atqc 'SELECT pg_is_in_recovery()'" 2>/dev/null) in f ) kd_lead=$kg_c ;; t ) ;; * ) echo "$kg_c does not answer yet"; return 0 ;; esac; done
	kg_why=""
	if [ -e "$KDS/result.new" ]; then kg_why="it was cut short"
	elif [ "$(sed -n 's/^at //p' "$KDS/result")" -lt "$kg_due" ]; then kg_why="it did not begin"
	elif grep -q '^[a-z]* fail ' "$KDS/result"; then kg_why="a step of it failed"
	elif [ -n "$kd_lead" ] && grep -q '^run ok the primary is on the other host' "$KDS/result"; then kg_why="the primary is here since"; fi
	[ -n "$kg_why" ] || return 0
	kg_n=$(sed -n "s/^$kg_due //p" "$KDS/tries" 2>/dev/null) || kg_n=""
	[ "${kg_n:-0}" -lt 3 ] || { echo "today's run has no good end, as $kg_why, and was begun again three times"; return 0; }
	[ -z "$kd_lead" ] || kd_leads || { echo "today's run has no good end, as $kg_why; it is begun again when the standby is connected"; return 0; }
	echo "$kg_due $((${kg_n:-0} + 1))" >"$KDS/tries.new"; sync "$KDS/tries.new"; mv "$KDS/tries.new" "$KDS/tries"
	echo "today's run is begun again, as $kg_why"
	systemctl start --no-block xogta-keyring-day.service
}

# kr_notes: where the keyring's daemon notes an index file that the vault does not know of while no standby is in sync, so that the clean-up gives no
# evidence before that is settled (artio-keyring, ADR 0005). The daemon writes in one directory of it and reads the other, the clean-up the other way
# round. Without it the daemon removes such a file. It is made on both hosts before anything of the keyring runs; the standby's has no daemon.
KR_NOTES=/var/lib/artio-keyring-notes
kr_notes() {
	kn_u=root; ! id keyvault >/dev/null 2>&1 || kn_u=keyvault
	install -d -o root -g root -m 0755 "$KR_NOTES"
	install -d -o "$kn_u" -g "$kn_u" -m 0755 "$KR_NOTES/daemon"
	install -d -o postgres -g postgres -m 0755 "$KR_NOTES/clean"
}

# KD_RUN: where the clean-up lets the log go while it runs, a file for each cluster. Under /run, so
# that a restart of the host takes away what a killed run left. verify looks for it.
KD_RUN=/run/artio-keyring-clean
# kd_program: the keyring's program on this host; the standby's host has it for this alone.
kd_program() { for kp_r in keyring standby; do [ ! -x "/opt/xogta/$kp_r/current/bin/artio-keyringd" ] || { readlink -f "/opt/xogta/$kp_r/current/bin/artio-keyringd"; return 0; }; done; return 1; }
# kd_cleans <port>: whether this release of the keyring has a clean-up.
kd_cleans() { kd_program >/dev/null && [ "$(echo "SELECT to_regclass('clean_run') IS NOT NULL" | kd_port=$1 kd_q 2>/dev/null)" = t ]; }

# kd_clean: one program for each cluster of the keyring here, at the same time.
kd_clean() {
	[ -n "${kd_use# }" ] || return 1
	kc_p=$(pg_port_of "$(printf '%s\n' $kd_use | head -n 1)")
	kd_cleans "$kc_p" || { kd_says clean ok "what an erased key leaves in Postgres's own files is not cleaned up: not in this release"; return 0; }
	install -d -o postgres -g postgres -m 0700 "$KD_RUN"
	for kc_c in $kd_use; do
		kc_f="/etc/postgresql/$PG_VERSION/$kc_c/conf.d/45-xogta-clean.conf" kc_is="include_if_exists = '$KD_RUN/$kc_c.conf'"
		[ "$(as_owner_of "$(dirname "$kc_f")" cat "$kc_f" 2>/dev/null)" = "$kc_is" ] || { echo "$kc_is" | put_file "$kc_f" 0644; pg_ctlcluster "$PG_VERSION" "$kc_c" reload >/dev/null; }
	done
	[ -z "$kd_lead" ] || kd_let_in || return 1
	kc_on=""
	for kc_c in $kd_use; do
		[ "$kc_c" != "$kd_lead" ] || continue
		kd_clean_as "$kc_c" standby & kc_on="$kc_on $!"
	done
	if [ -n "$kd_lead" ]; then
		kc_rc=0; kd_clean_as "$kd_lead" primary || kc_rc=$?
		kc_left=$(kd_q <<-'SQL'
			SELECT count(*) || ' ' || count(*) FILTER (WHERE erased_at < now() - interval '7 days') FROM erasure_event WHERE live_store_gone_at IS NULL
		SQL
		) || kc_left="? 0"
		kc_why=$(sed -n -e 's/.*"outcome":"pending".*"why":"\(.*\)".*/\1/p' -e t -e 's/.*"msg":"\(.*\)","service".*/\1/p' "$KDS/clean.$kd_lead" | tail -n 1 | cut -c1-400)
		case $kc_rc in
			0 ) kd_says clean ok "nothing is left of an erased key in Postgres's files and log, on both hosts" ;;
			3 ) kd_says clean "$([ "${kc_left#* }" = 0 ] && echo warn || echo fail)" "${kc_left% *} erasures are not proved to be gone from the live store${kc_left:+, ${kc_left#* } of them for more than 7 days}: ${kc_why:-pending}" ;;
			* ) kd_says clean fail "the clean-up ended with $kc_rc: ${kc_why:-$(tail -n 1 "$KDS/clean.$kd_lead" | cut -c1-300)}" ;;
		esac
	fi
	kc_not=""; for kc_w in $kc_on; do wait "$kc_w" || kc_not="ended with $?"; done
	# The dump that comes now would bring this grant to a server that has no such login.
	[ -z "$kd_lead" ] || echo "REVOKE ALL ON FUNCTION clean_answered(bigint, int, text, text, pg_lsn, jsonb) FROM keyring_clean" | kd_q >/dev/null 2>&1 || true
	[ -n "$kd_lead" ] || if [ -z "$kc_not" ]; then kd_says clean ok "this host's part of it was done"
	else kd_says clean warn "this host's part of it $kc_not: $(tail -q -n 1 "$KDS"/clean.keyring* 2>/dev/null | cut -c1-400)"; fi
}
# kd_clean_as <cluster> <primary or standby>
kd_clean_as() {
	ks_d=$(pg_data_of "$1") ks_p=$(pg_port_of "$1") ks_dsn=""
	if [ "$2" = standby ]; then
		# Over the same address as the replication, or the answer is refused; as this host, by the
		# certificate that the estate gave it.
		ks_i=$(su postgres -c "psql -d postgres -p $ks_p -XAtqc 'SHOW primary_conninfo'") || return 1
		ks_h=$(printf '%s\n' "$ks_i" | sed -n 's/.*host=\([^ ]*\).*/\1/p') ks_r=$(printf '%s\n' "$ks_i" | sed -n 's/.*port=\([^ ]*\).*/\1/p') ks_t="/var/lib/postgresql/$PG_VERSION/$1"
		echo "host=$ks_h port=$ks_r dbname=keyring user=keyring_clean sslmode=verify-full sslrootcert=$ks_t/root.crt sslcert=$ks_t/server.crt sslkey=$ks_t/server.key" | put_file "$KD_RUN/$1.dsn" 0400 postgres:postgres
		ks_dsn="-primary-dsn-file $KD_RUN/$1.dsn"
		# The first time the primary's part makes this login, and the two do not begin at the same
		# second. The right to answer it gives before it asks for one.
		ks_n=0; until [ "$(echo "SELECT 1" | su postgres -c "PGCONNECT_TIMEOUT=5 psql -XAtq -U keyring_clean -d \"\$(cat $KD_RUN/$1.dsn)\"" 2>/dev/null)" = 1 ]; do
			ks_n=$((ks_n + 1)); [ "$ks_n" -lt "${KD_LET_IN:-60}" ] || break # the program says what is wrong
			sleep 5
		done
	fi
	su postgres -c "cd / && exec $(kd_program) clean -data-dir $ks_d -local 'host=/var/run/postgresql port=$ks_p dbname=keyring application_name=$KD_NAME' -owner-dsn-file $(kd_owner_dsn "$ks_p") -settings $KD_RUN/$1.conf $ks_dsn ${KD_CLEAN_ARGS:-}" >"$KDS/clean.$1" 2>&1 </dev/null
}
# kd_owner_dsn <port>: the file by which the clean-up logs in as the tables' owner, on this host.
kd_owner_dsn() {
	mkdir -p "$KD_RUN"
	echo "host=/var/run/postgresql port=$1 dbname=keyring user=$KD_OWNER application_name=$KD_NAME" | put_file "$KD_RUN/owner-$1.dsn" 0400 postgres:postgres
	echo "$KD_RUN/owner-$1.dsn"
}
# kd_standby: the address that the replication comes from; nothing when there is not one standby, which the
# clean-up itself says. So it is right after a failover too.
# kd_leads: whether the primary here is the vault's: its standby is connected, or it was promoted as the other host was down, and has had none since.
# A standby that follows is proof enough, also one that is not synchronous yet: nobody promoted it.
kd_leads() {
	kd_l=$(echo "SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_stat_replication WHERE application_name = 'standby1' AND state = 'streaming') THEN 'yes' ELSE left(pg_walfile_name(pg_current_wal_lsn()), 8) END" | kd_su "$(pg_port_of "$kd_lead")" 2>/dev/null) || return 1
	[ "$kd_l" = yes ] || { [ -n "$kd_l" ] && [ "$(cat "/etc/xogta/alone-$kd_lead" 2>/dev/null)" = "$kd_l" ]; }
}
kd_standby() {
	[ -n "$kd_lead" ] || return 0
	kb_a=$(echo "SELECT DISTINCT client_addr FROM pg_stat_replication WHERE state = 'streaming' AND client_addr IS NOT NULL" | kd_su "$(pg_port_of "$kd_lead")") || kb_a=""
	[ "$(printf '%s\n' "$kb_a" | wc -l)" != 1 ] || echo "$kb_a"
}
# kd_attached: whether each database here is connected: the primary to one standby, and a standby to its primary.
kd_attached() {
	[ -z "$kd_lead" ] || [ -n "$(kd_standby)" ] || return 1
	for ka_c in $kd_use; do [ "$(echo "SELECT count(*) FROM pg_stat_wal_receiver WHERE status = 'streaming'" | kd_su "$(pg_port_of "$ka_c")" 2>/dev/null)" = 1 ] || return 1; done
}
# kd_let_in: the standby's program may call the one function that takes its answer, and nothing else.
kd_let_in() {
	echo "SELECT 'CREATE ROLE keyring_clean LOGIN' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'keyring_clean') \\gexec" | kd_su "$kd_port" >/dev/null &&
		echo "GRANT EXECUTE ON FUNCTION clean_answered(bigint, int, text, text, pg_lsn, jsonb) TO keyring_clean" | kd_q >/dev/null || { kd_says clean fail "the login of the standby's part could not be made"; return 1; }
}

# pg_server_name <data directory>: the name that the clean-up gave this server, for as long as the
# file is the one that was made here. In a copy of the directory it says nothing.
pg_server_name() {
	sn_f="$1/pgsql_tmp.artio-keyring-name"
	sn_n=$(as_owner_of "$1" timeout 60 head -c 100 "$sn_f" 2>/dev/null) || return 1
	sn_i=${sn_n#* } sn_n=${sn_n%% *}
	case $sn_n in *[!0-9a-f]* ) return 1 ;; esac
	[ "${#sn_n}" = 16 ] && [ "$sn_i" = "$(stat -c %i "$sn_f")" ] && echo "$sn_n"
}
# kd_deleted: the names of servers whose directory was deleted on this host, and by what. Each run
# of the clean-up asks for them until the primary was told. A name is written down before its
# directory goes, and counts once that is gone.
kd_deleted() {
	[ -s "$KDS/deleted" ] || return 0
	while read -r kx_n kx_d kx_by; do [ -e "$kx_d" ] || [ -e "$(echo "$kx_d" | sed 's/\.[a-z]*-\([0-9TZ]*\)$/.removing-\1/')" ] || echo "$kx_n $kx_by"; done <"$KDS/deleted"
}
# kd_place_ok <kind:name>: whether it has the form of one, of one line, and nothing for a shell.
kd_place_ok() { [ "$(printf '%s\n' "$1" | wc -l)" = 1 ] && printf '%s\n' "$1" | grep -qxE 'server:[0-9a-f]{16}|index:[A-Za-z0-9._/-]{1,200}'; }
# kd_forget <kind:name> <who says so>: on the primary's host.
kd_forget() {
	kf_c=$(for kf_c in $(kd_here); do [ "$(su postgres -c "psql -d postgres -p $(pg_port_of "$kf_c") -Atqc 'SELECT pg_is_in_recovery()'" 2>/dev/null)" != f ] || echo "$kf_c"; done)
	[ -n "$kf_c" ] && kd_cleans "$(pg_port_of "$kf_c")" || return 0 # nothing asks for it
	kf_by=$(printf '%s' "$2" | tr -cd 'A-Za-z0-9 ._@:,()/-')
	# The name can come from a table that the vault's login owns, and this is a shell's line.
	kd_place_ok "$1" || fail "that is no name of a server or an index file: $(printf '%s' "$1" | LC_ALL=C tr -cd ' -~' | cut -c1-80)"
	su postgres -c "cd / && exec $(kd_program) clean -owner-dsn-file $(kd_owner_dsn "$(pg_port_of "$kf_c")") -forget '$1' -by '$kf_by'" 2>&1 </dev/null
}
kd_end() { rm -rf "$KDS"/out.*; { echo "at $(kd_now)"; cat "$KDS/result.new"; } >"$KDS/result.whole"; sync "$KDS/result.whole"; mv "$KDS/result.whole" "$KDS/result"; rm "$KDS/result.new"; sync "$KDS"; }
# kd_result: how the last day went, for verify. One that began, and is not at work and did not end, went wrong, whatever
# ended it: a fault, systemctl stop, or the power.
kd_result() {
	cat "$KDS/result" 2>/dev/null || true
	[ -e "$KDS/result.new" ] && flock -n "$KDS/lock" true || return 0
	kr_t=$(stat -c %Y "$KDS/result.new") || return 0 # it has just ended
	printf 'at %s\nrun fail it began and did not come to its end; it last wrote at %s. journalctl -u xogta-keyring-day says more\n' "$kr_t" "$(kd_date "$kr_t")"
}

# kd_lists: asks every target what it keeps, into $KDS/at/<target>: its clock, whether it has taken a
# dump today, and its id; and then a line for each dump: its place there, ours or not, our number, when
# it was made, and its signature. Only what the target's own program says is read as such: each line
# of a list comes with a sign in front, so nothing that somebody sent can look like an answer.
kd_lists() {
	rm -rf "$KDS/at"; mkdir "$KDS/at"
	while read -r kl_t _ <&3; do
		[ -n "${kl_t:-}" ] || continue
		kl_why=""
		kd_ask "$kl_t" list </dev/null >"$KDS/at/.said" 2>"$KDS/at/.why"
		if [ "$(tail -n 1 "$KDS/at/.said")" != end ]; then
			kl_why=$(grep -v '^$' "$KDS/at/.why" | tail -n 1 | cut -c1-300); [ "$(wc -c <"$KDS/at/.said")" -ne "$KD_ANSWER" ] || kl_why="its answer is longer than $((KD_ANSWER / 1000000)) MB"
		fi
		sed -n -e '/^==/q' -e 's/^\(now [0-9]*\|today yes\|today no\|id [0-9a-f]\{32\}\)$/\1/p' "$KDS/at/.said" >"$KDS/at/.head"
		if [ -n "$kl_why" ] || [ "$(tail -n 1 "$KDS/at/.said")" != end ] || [ "$(cut -d' ' -f1 "$KDS/at/.head" | sort | paste -sd' ' -)" != "id now today" ]; then
			echo "- $kl_t does not answer: ${kl_why:-what it says is no list}" >>"$KDS/at/.silent"; continue
		fi
		rm -rf "$KDS/at/.one"; mkdir -p "$KDS/at/.one" "$KDS/at/.lists"
		awk -v d="$KDS/at/.one" '/^== [1-9][0-9]*$/ { f = d "/" $2; printf "" >f; next } /^==sig [0-9a-f]+$/ && length($2) == 64 { print $2 >(f ".sig"); close(f ".sig"); close(f); f = ""; next } /^\|/ && f { print substr($0, 2) >f }' "$KDS/at/.said"
		for kl_l in $(find "$KDS/at/.one" -name '[0-9]*' ! -name '*.sig' | sed 's#.*/##' | sort -n); do
			kl_o="$KDS/at/.one/$kl_l" kl_n=0 kl_ours=no kl_g=$(cat "$KDS/at/.one/$kl_l.sig" 2>/dev/null) || kl_g=none
			if [ "$kl_g" = "$(kd_sign "$kl_o")" ] && [ "$(sed -n 's/^vault //p' "$kl_o")" = "$kd_vault" ]; then kl_ours=ours kl_n=$(sed -n 's/^number //p' "$kl_o"); mv "$kl_o" "$KDS/at/.lists/$kl_t.$kl_l"; kl_o="$KDS/at/.lists/$kl_t.$kl_l"; fi
			echo "dump $kl_l $kl_ours ${kl_n:-0} $(sed -n 's/^made //p' "$kl_o" | head -n 1 | tr -cd '0-9' | grep . || echo 0) $kl_g" >>"$KDS/at/.head"
		done
		mv "$KDS/at/.head" "$KDS/at/$kl_t"
	done 3<"$KD/targets"
	rm -rf "$KDS/at/.one" "$KDS/at/.said" "$KDS/at/.head"
}
# kd_ask_vault: what the vault says of its dumps and targets, each answer in a file: in $KDS, or in $KDA for whoever
# asks beside a run. A question that fails is no answer, and a pipe hides that it did: so each is asked by itself, and
# nothing goes on without it.
#   rows    the dumps that this database has recorded, "<number> <when>", to the microsecond
#   kept    the targets that it waits for, and "gone" those that a person gave up: "<id> <target>"
#   asks    "yes" when it waits for a person's word on targets that it cannot know of
# The tables are the daemon's, and what they say goes into later statements. psql takes a line with a backslash for a
# command to itself, and it runs as postgres. So a number, a time and a target have their own form, or are none.
KD_ROW='^[0-9]{1,18} [0-9]{4,6}(-[0-9]{2}){2}T[0-9]{2}(:[0-9]{2}){2}[.][0-9]{6}Z$'
# kd_fits <file, or ->: every line of it is a number and a time. One that cannot be read is not.
kd_fits() { kf_rc=0; grep -qvE "$KD_ROW" "$1" || kf_rc=$?; [ "$kf_rc" = 1 ]; }
KD_TARGET='[a-z_][a-z0-9_-]*@[A-Za-z0-9.-]+(:[0-9]+)?'
kd_ask_vault() {
	kd_has=$(echo "SELECT to_regclass('dump_target') IS NOT NULL" | kd_q) || return 1
	case $kd_has in t ) ;; f ) return 0 ;; * ) return 1 ;; esac
	echo "SELECT number || ' ' || to_char(begun_at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"') FROM vault_dump" | kd_q >"${KDA:-$KDS}/rows" || return 1
	kd_fits "${KDA:-$KDS}/rows" || { echo "a row of vault_dump is no number and time as this release writes them, or could not be read" >&2; return 1; }
	kv_word="EXISTS (SELECT 1 FROM dump_word WHERE target = t.id) ORDER BY about, known_at, id"
	echo "SELECT id || ' ' || about FROM dump_target t WHERE NOT $kv_word" | kd_q >"${KDA:-$KDS}/kept" || return 1
	echo "SELECT id || ' ' || about FROM dump_target t WHERE $kv_word" | kd_q >"${KDA:-$KDS}/gone" || return 1
	echo "SELECT CASE WHEN count(*) > 1 AND NOT EXISTS (SELECT 1 FROM dump_word WHERE target = 'unknown' AND said_in = (SELECT max(id) FROM vault_database)) THEN 'yes' ELSE 'no' END FROM vault_database" | kd_q >"${KDA:-$KDS}/asks" || return 1
	grep -qx 'yes\|no' "${KDA:-$KDS}/asks"
}
# kd_place: whether this release of the keyring has a place for all that.
kd_place() { [ "$kd_has" = t ]; }
kd_asks() { grep -qx yes "${KDA:-$KDS}/asks"; }
# kd_away: the targets that keep dumps and are not here now.
kd_away() { { kd_all | sed -n 's/^id /here /p'; cat "${KDA:-$KDS}/kept"; } | awk '$1 == "here" { h[$2] = 1; next } !($1 in h)'; }
# kd_other: writes the dumps that are kept and that this database did not record into the file "other":
# "<when recorded> <number> <day> <target>".
kd_other() {
	: >"$KDS/other"; [ -d "$KDS/at/.lists" ] || return 0
	find "$KDS/at/.lists" -type f >"$KDS/lists" || return 1
	while read -r ko_f <&5; do
		ko_n=$(sed -n 's/^number //p' "$ko_f") && ko_b=$(sed -n 's/^begun //p' "$ko_f") && printf '%s\n' "$ko_n ${ko_b:-2000-01-01T00:00:00.000000Z}" | kd_fits - || { echo "a list that a target keeps has no number and time as this release writes them: $ko_f" >"$KDS/refused"; return 1; }
		grep -qxF "$ko_n $ko_b" "${KDA:-$KDS}/rows" || echo "${ko_b:-none} $ko_n $(sed -n 's/^date \(.*\)T.*/\1/p' "$ko_f") $(basename "$ko_f" | sed 's/[.][0-9]*$//')" >>"$KDS/other"
	done 5<"$KDS/lists"
	sort -o "$KDS/other" "$KDS/other"
}
# kd_known: brings into the vault what it has to know before a dump goes anywhere, or a date is written:
#   each target that can keep dumps, by the id that it has on its disk: those that answer, and those that a
#   dump that is seen names, as a restored database can lack one. A disk that is not mounted has no id, and a
#   new one another: what was there is waited for until a person says that nothing is left (dump_word).
#   that this database is not the one, or not in the state, that the vault had: it was restored, or a dump is
#   there that it did not record, as when both hosts came back from older images. Then it cannot know which
#   targets came since, and asks once.
kd_known() {
	: >"$KDS/refused"
	kd_ask_vault 2>"$KDS/refused" || return 1
	kd_place || return 0
	kd_other || return 1
	{
		echo "INSERT INTO vault_database (database) VALUES (vault_database_here()) ON CONFLICT DO NOTHING;"
		grep '^[0-9]' "$KDS/other" | tail -n 1 | awk -v q="'" '{ printf "INSERT INTO vault_database (database) SELECT vault_database_here() || %s without dump %s of %s%s WHERE NOT EXISTS (SELECT 1 FROM vault_database WHERE began_at > timestamptz %s%s%s) ON CONFLICT DO NOTHING;\n", q, $2, $1, q, q, $1, q }'
		{
			while read -r kn_t _ <&3; do [ ! -e "$KDS/at/$kn_t" ] || sed -n "s#^id \(.*\)#keeps \1 $kn_t#p" "$KDS/at/$kn_t"; done 3<"$KD/targets"
			[ ! -d "$KDS/at/.lists" ] || find "$KDS/at/.lists" -type f -exec cat {} +
		} | grep -E "^keeps [0-9a-f]{32} $KD_TARGET\$" | awk -v q="'" '!seen[$2]++ { printf "INSERT INTO dump_target (id, about) VALUES (%s%s%s, %s%s%s) ON CONFLICT DO NOTHING;\n", q, $2, q, q, $3, q }'
		echo "SELECT 'all of it';"
	} >"$KDS/tell"
	kd_q <"$KDS/tell" >"$KDS/told" 2>"$KDS/refused" && grep -qx 'all of it' "$KDS/told" && kd_ask_vault 2>"$KDS/refused"
}
# kd_error: what the vault said against it.
kd_error() { sed -n 's/^\(psql: \)*[a-z: ]*\(ERROR\|FATAL\): *//p' "$KDS/refused" | head -n 1 | cut -c1-300 | grep . || tail -n 1 "$KDS/refused" | cut -c1-300; }
# kd_question: what it asks, and then what it knew last and what is seen now.
kd_question() {
	kq_was=$(echo "SELECT 'its database was restored, or came back in an older state, and was seen so first on ' || to_char(began_at AT TIME ZONE 'UTC', 'YYYY-MM-DD') || '. The last dump that it knows from before is ' ||
		coalesce((SELECT number || ' of ' || to_char(d.begun_at AT TIME ZONE 'UTC', 'YYYY-MM-DD') FROM vault_dump d WHERE d.begun_at < v.began_at ORDER BY number DESC LIMIT 1), 'none') FROM vault_database v ORDER BY id DESC LIMIT 1" | kd_q) || kq_was="its database was restored, or came back in an older state"
	echo "is there a dump of this vault at any other place than at the targets named here? If there is none: estate.sh keyring-dumps gone unknown. If there is: put that target into the inventory, or delete its dumps. It is asked because $kq_was. The vault knows these targets: $(while read -r kq_i kq_t; do
		kq_f=$(grep -lx "id $kq_i" "$KDS"/at/*@* 2>/dev/null | head -n 1)
		echo "$kq_t with the id $kq_i, $([ -z "$kq_f" ] && echo "which does not answer" || awk '$1 == "dump" { if (!m || $5 > m) m = $5 } END { print m + 0 }' "$kq_f" | while read -r kq_m; do [ "$kq_m" = 0 ] && echo "without a dump" || echo "whose newest dump is of $(kd_date "$kq_m" | cut -c1-10)"; done)"
	done <"${KDA:-$KDS}/kept" | paste -sd';' - | sed 's/;/; /g')"
}
kd_of() { cat "$KDS/at/$1" 2>/dev/null; }
# kd_all: the lines of every target that answered.
kd_all() { cat /dev/null "$KDS"/at/*@* 2>/dev/null || true; }

kd_dump() {
	kd_vault=$(echo 'SELECT vault_id FROM vault_state' | kd_q) && printf '%s\n' "$kd_vault" | grep -qxE '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' && [ "${#kd_vault}" = 36 ] || { kd_vault=""; kd_says dump fail "the vault's database does not say which vault it is; there is no dump of today"; return 1; }
	kd_lists
	# The clean-up and the targets' answers can take a while.
	kd_leads || { kd_says dump fail "the standby is not connected any more, and the vault can be on the other host by now: there is no dump of today from here"; kd_vault=""; return 1; }
	kd_known || { kd_says dump fail "which targets there are could not be written down in the vault, so there is no dump of today: $(kd_error)"; return 1; }
	# Of the newest by its number: one of a day when the clock was ahead has the latest date for 30 days.
	kd_before=$(kd_all | awk '$1 == "dump" && $3 == "ours" && $4 > n { n = $4; m = $5 } END { print m + 0 }')
	kd_clocks
	kd_to=""; while read -r ku_t _ <&4; do
		if [ ! -e "$KDS/at/$ku_t" ]; then kd_says dump fail "$(grep -hF " $ku_t does not answer" "$KDS/at/.silent" | cut -d' ' -f2-)"
		elif kd_of "$ku_t" | grep -qx 'today yes' && grep -qs "^[^ ]* $(kd_of "$ku_t" | awk '$1 == "dump" { n = $4 } END { print n + 0 }') [^ ]* $ku_t\$" "$KDS/other"; then
			kd_says dump warn "$ku_t has today's dump already, and this database did not record that one, as after a restore, or a failover that lost the last row. The first dump of this database gets there tomorrow"
		elif kd_of "$ku_t" | grep -qx 'today yes'; then kd_says dump ok "$ku_t has today's dump already"
		else kd_to="$kd_to $ku_t"; fi
	done 4<"$KD/targets"
	[ -n "$kd_to" ] || return 0
	kd_n=0; ! kd_place || { kd_n=$(echo 'SELECT coalesce(max(number), 0) FROM vault_dump' | kd_q) && [ "${#kd_n}" -le 18 ] && case $kd_n in "" | *[!0-9]* ) false ;; esac; } || { kd_says dump fail "the vault's database does not say which number the last dump had; there is no dump of today"; return 1; }
	kd_n=$( { kd_all | awk '$1 == "dump" { print $4 }'; echo "$kd_n"; } | sort -n | tail -n 1); kd_n=$((kd_n + 1))
	# Which erasures this one is the first without. Written down before the snapshot: what is erased
	# in between is the next dump's, though this one may lack it already.
	# It is on the standby before the dump begins, so that a failover loses no number. Without a
	# standby that takes a minute, and the dump is made all the same.
	# Postgres has no limit of its own for that wait. A cancel ends it, and the row stays. When the
	# standby has this row, it has all from before it, a new target's id too.
	kd_begun="" kd_sure=yes
	if kd_place; then
		kd_q "timeout -s INT -k 30 ${KD_STANDBY_WAIT:-60}" <<-SQL || kd_sure=no
		SET synchronous_commit = on;
		INSERT INTO vault_dump (number, begun_at, erasures, purges) SELECT $kd_n, clock_timestamp(),
			ARRAY(SELECT id FROM erasure_event EXCEPT SELECT unnest(erasures) FROM vault_dump ORDER BY 1),
			ARRAY(SELECT id FROM purge_event EXCEPT SELECT unnest(purges) FROM vault_dump ORDER BY 1);
		SQL
		kd_ask_vault && kd_begun=$(sed -n "s/^$kd_n //p" "${KDA:-$KDS}/rows") && [ -n "$kd_begun" ] || { kd_says dump fail "which erasures the dump is the first without could not be written down; there is no dump of today"; return 1; }
	fi
	kd_out="$KDS/out.$kd_n"; rm -rf "$KDS"/out.*; mkdir "$kd_out" || return 1
	kd_make || { rm -rf "$kd_out"; kd_says dump fail "there is no dump of today: $kd_why"; return 1; }
	for ks_t in $kd_to; do
		# Its first dump is there only when no failover can lose that the vault knows it.
		[ "$kd_sure" = yes ] || kd_of "$ks_t" | grep -q '^dump [0-9]* ours ' || { kd_says dump fail "$ks_t is new, and the standby has not confirmed that the vault knows it. It gets its first dump when it has"; continue; }
		if (cd "$kd_out" && tar -cf - list sig word piece.*) | kd_ask "$ks_t" take 14400 >"$KDS/said" 2>"$KDS/why" && grep -qx "taken $(cat "$kd_out/sig")" "$KDS/said"; then
			kd_says dump ok "dump $kd_n is at $ks_t, whole: $(sed -n 's/^count //p' "$kd_out/list" | sed 's/|/: /' | paste -sd, - | sed 's/,/, /g')"
		else kd_says dump fail "$ks_t did not take dump $kd_n, and keeps the ones it had: $(cat "$KDS/why" "$KDS/said" | grep -v '^$' | tail -n 1 | tr -cd '[:print:]' | cut -c1-200)"; fi
	done
	rm -rf "$kd_out" "$KDS/said" "$KDS/why"
	kd_lists
}

# kd_make: the dump in $kd_out, and why not in kd_why. Nothing of it is on a disk in the clear.
kd_make() {
	kd_why="the database could not be asked for it"
	{
		printf '%s\n' '\set ON_ERROR_STOP on' 'begin isolation level repeatable read read only;' 'select pg_export_snapshot() as snap \gset' '\setenv SNAP :snap' '\o | cat >&2' \
			"select 'count people under KEK ' || dek_version, count(*) from subject where dek_ct is not null group by 1" \
			"union all select 'count erased', count(*) from subject where shredded_at is not null" \
			"union all select 'count retained copies under KEK ' || dek_version, count(*) from retained_copy group by 1 order by 1;" \
			"select 'lsn ' || pg_current_wal_lsn() || E'\\ntimeline ' || timeline_id from pg_control_checkpoint();" \
			'\o' '\! pg_dump -Fc -p "$PORT" -U "$OWNER" $(pg_dump --help | grep -o -m 1 -e --no-statistics) --exclude-table-data=erased_note --snapshot="$SNAP" keyring' \
			'\if :SHELL_ERROR' 'select 1/0;' '\endif' '\o | cat >&2' "select 'whole';" '\o'
	} >"$KDS/script"
	km_made=$(kd_now)
	{ (export PORT="$kd_port" OWNER="$KD_OWNER" PGAPPNAME=$KD_NAME PGOPTIONS='-c statement_timeout=0 -c idle_in_transaction_session_timeout=0'; RUN_AS_ENV="PORT OWNER PGAPPNAME PGOPTIONS"; run_as postgres psql -XqAt -p "$kd_port" -U "$KD_OWNER" -d keyring) <"$KDS/script" 2>"$KDS/told" || true; } | # its last word is "whole"
		(cd "$kd_out" && FOR="$KD/for.pem" split -b "$KD_PIECE" -d -a 4 --filter='openssl cms -encrypt -binary -aes-256-gcm -outform DER -out "$FILE" "$FOR"' - piece.) ||
		{ kd_why="it could not be encrypted, or this host's disk is full"; return 1; }
	grep -qx whole "$KDS/told" && [ -s "$kd_out/piece.0000" ] || { kd_why=$(grep -v '^count \|^lsn \|^timeline \|^whole$' "$KDS/told" | tail -n 1 | tr -cd '[:print:]' | cut -c1-200); kd_why=${kd_why:-pg_dump did not come to its end}; return 1; }
	km_word=$(rand_hex 16); printf '%s' "$km_word" | openssl cms -encrypt -binary -aes-256-gcm -outform DER -out "$kd_out/word" "$KD/for.pem" || return 1
	{
		echo "number $kd_n"; echo "vault $kd_vault"; echo "made $km_made"; echo "date $(kd_date "$km_made")"; echo "host $(uname -n)"
		grep '^count .*|[0-9]*$\|^lsn \|^timeline ' "$KDS/told"
		echo "for $(openssl x509 -noout -fingerprint -sha256 -in "$KD/for.pem" | sed 's/^.*=//; s/://g' | tr A-F a-f)"
		echo "proof $(printf '%s' "$km_word" | sha256sum | cut -c1-64)"
		[ -z "$kd_begun" ] || echo "begun $kd_begun"
		! kd_place || sed 's/^/keeps /' "${KDA:-$KDS}/kept"
		(cd "$kd_out" && sha256sum word piece.*)
	} >"$kd_out/list"
	kd_sign "$kd_out/list" >"$kd_out/sig"; echo >>"$kd_out/sig"; rm -f "$KDS/script" "$KDS/told"
}

# kd_clocks: kd_odd is why this host's clock is not to be believed today, by the targets' clocks and
# by the time since the newest dump.
kd_clocks() {
	kc_now=$(kd_now) kd_odd=""
	for kc_t in $(kd_all | sed -n 's/^now //p'); do
		kc_d=$((kc_now - kc_t)); [ "${kc_d#-}" -lt 43200 ] || kd_odd="this host's clock says $(kd_date "$kc_now"), and that of a target $(kd_date "$kc_t")"
	done
	if [ -z "$kd_odd" ] && [ "${kd_before:-0}" != 0 ]; then
		kc_d=$((kc_now - kd_before)); [ "$kc_d" -lt 345600 ] && [ "$kc_d" -gt -43200 ] || kd_odd="this host's clock says $(kd_date "$kc_now"), and the newest dump before today was made at $(kd_date "$kd_before")"
	fi
}

# kd_dates: writes down which dumps are the oldest that anybody keeps: whoever was erased before
# them is in none any more. No target may be silent, nor keep a dump that is not ours.
kd_dates() {
	[ -n "${kd_vault:-}" ] || return 1
	kt_not=$(kd_all | awk '$1 == "dump" && $3 != "ours" { n++ } END { print n + 0 }')
	{ while read -r ku_t _ <&4; do [ ! -e "$KDS/at/$ku_t" ] || kd_of "$ku_t" | awk -v t="$ku_t" '$1 == "dump" { n++; if ($3 == "ours") { if (!old) old = $5; new = $5; low = low ? low : $4; last = "ours" } else last = "no" } END { print "target", t, n + 0, old + 0, new + 0, last ? last : "none" }'; done 4<"$KD/targets"; } >>"$KDS/result.new"
	if [ "$kt_not" != 0 ]; then kd_says dates fail "$kt_not dumps at the targets are not ours: their signature is not of this vault's hosts. No date is stated"; return 1; fi
	kd_leads || { kd_says dates warn "no date is stated: the standby is not connected any more, and the vault can be on the other host by now"; return 1; }
	kd_known || { kd_says dates fail "which targets there are could not be written down in the vault: $(kd_error)"; return 1; }
	if ! kd_place; then kd_says dates warn "on which day an erased person's key is in no dump any more is not written down: this release of the keyring has no place for it"; return 0; fi
	if [ -s "$KDS/at/.silent" ]; then kd_says dates warn "a target does not answer, so nobody's date is stated today: $(cut -d' ' -f2 "$KDS/at/.silent" | paste -sd' ' -). Bring it back. If it is gone for good: take it out of the inventory, run estate.sh push, and then estate.sh keyring-dumps gone <id>, with the id that the next run names"; return 1; fi
	[ -z "$kd_odd" ] || { kd_says dates warn "nobody's date is stated today: $kd_odd"; return 1; }
	kt_same=$(kd_all | sed -n 's/^id //p' | sort | uniq -d)
	[ -z "$kt_same" ] || { kd_says dates fail "nobody's date is stated: two targets answer with the same id, $kt_same, as when one disk is a copy, a snapshot or a clone of the other. Remove the file id at the copy, and give that one its own there (keyring-dumps.sh <directory> setup)"; return 1; }
	kt_away=$(kd_away | sed 's/\([^ ]*\) \(.*\)/\2, which had the id \1/' | paste -sd';' -)
	[ -z "$kt_away" ] || { kd_says dates warn "nobody's date is stated: dumps are kept where nobody answers: $kt_away. Mount that disk, or put the target back. When all dumps there are deleted: estate.sh keyring-dumps gone <id>"; return 1; }
	! kd_asks || { kd_says dates warn "nobody's date is stated until you answer this: $(kd_question)"; return 1; }
	kt_back=$(kd_all | sed -n 's/^id //p' | while read -r kt_i; do ! grep -q "^$kt_i " "${KDA:-$KDS}/gone" || echo "$kt_i"; done | paste -sd' ' -)
	[ -z "$kt_back" ] || { kd_says dates fail "nobody's date is stated: a target answers whose dumps were said to be deleted, $kt_back. Delete them, and give it a new id (keyring-dumps.sh <directory> setup)"; return 1; }
	# A higher number is a later state only within one history of the database. A restore begins another,
	# and so does a failover that lost the last row: dumps from before can have a higher number and
	# older keys. So each that is kept has to be one that this database recorded, by number and time.
	kt_other=$(awk '{ print $2, "of", $3, "at", $4 }' "$KDS/other" | sort -n)
	[ -z "$kt_other" ] || { kd_says dates warn "nobody's date is stated: $(printf '%s\n' "$kt_other" | wc -l | tr -d ' ') dumps are kept that this database did not record, as after a restore or a failover: $(printf '%s\n' "$kt_other" | head -n 5 | paste -sd';' - | sed 's/;/; /g'). They can have keys that were erased since. They go by themselves, each when 30 newer ones have come"; return 1; }
	kt_low=$(kd_all | awk '$1 == "dump" { if (!m || $4 < m) m = $4 } END { print m + 0 }')
	[ "$kt_low" != 0 ] || { kd_says dates warn "the targets keep no dump, so no date is stated"; return 1; }
	# The vault takes a date only when each target that it knows has answered, or was given up.
	kt_here=$(kd_all | sed -n 's/^id //p' | paste -sd, -)
	# Row by row, as the vault can refuse one: that of a dump which was recorded by a clock that was
	# ahead gets its date when that time has come, and nobody else waits for it. Why is said in the
	# vault's own words.
	kd_q <<-SQL 2>"$KDS/refused" || { kd_says dates fail "the dates could not be written down: $(kd_error)"; return 1; }
		DO \$\$ DECLARE d bigint; BEGIN
			FOR d IN SELECT number FROM vault_dump WHERE older_gone_at IS NULL AND number <= $kt_low ORDER BY number LOOP
				BEGIN UPDATE vault_dump SET older_gone_at = clock_timestamp(), answered = '{$kt_here}' WHERE number = d; EXCEPTION WHEN restrict_violation THEN RAISE WARNING 'refused: %', SQLERRM; END;
			END LOOP;
		END \$\$;
	SQL
	kt_said() { sed -n 's/^WARNING:  refused: //p' "$KDS/refused" | grep $1 'cannot have the date' | sort -u; }
	[ -z "$(kt_said -v)" ] || { kd_says dates fail "the vault refused dates: $(kt_said -v | head -n 3 | paste -sd';' -)"; return 1; }
	[ -z "$(kt_said -e)" ] || kd_says dates warn "$(kt_said -e | wc -l | tr -d ' ') dumps were recorded by a clock that was ahead, and get their date only after that day: $(kt_said -e | head -n 3 | paste -sd';' -)"
	kd_says dates ok "$(kd_q <<-'SQL'
		SELECT format('%s erasures are in no dump that is kept any more; %s are not there yet', count(*) FILTER (WHERE d.older_gone_at IS NOT NULL), count(*) FILTER (WHERE d.older_gone_at IS NULL))
		  FROM erasure_event e LEFT JOIN vault_dump d ON e.id = ANY (d.erasures);
	SQL
	)"
}

# kd_files <lib.sh>: the program, its unit and its timer; without a certificate and a target none.
kd_files() {
	systemctl disable --now xogta-keyring-day.timer >/dev/null 2>&1 || true
	systemctl disable --now xogta-keyring-day-again.timer >/dev/null 2>&1 || true
	if [ ! -s "$KD/targets" ] || [ ! -s "$KD/for.pem" ]; then
		rm -f /etc/systemd/system/xogta-keyring-day.timer /etc/systemd/system/xogta-keyring-day.service /etc/systemd/system/xogta-keyring-day-again.service /etc/systemd/system/xogta-keyring-day-again.timer; return 0
	fi
	pkg_install openssh-client util-linux
	[ -s "$KD/login" ] || { ssh-keygen -q -t ed25519 -N '' -C "keyring-day@$(uname -n)" -f "$KD/login.new" && mv "$KD/login.new.pub" "$KD/login.pub" && sync "$KD/login.new" && mv "$KD/login.new" "$KD/login"; } || fail "no login for the dumps' target could be made"
	awk '{ t = $1; sub(/^[^@]*@/, "", t); if (t ~ /:/) { p = t; sub(/^.*:/, "", p); sub(/:[^:]*$/, "", t); t = "[" t "]:" p } print t, $2, $3 }' "$KD/targets" | put_file "$KD/known_hosts" 0600
	mkdir -p "$(dirname "$KD_BIN")"
	{
		echo '#!/bin/sh'; echo '# Written by the Artio estate installer: lib.sh, and the keyring'"'"'s day.'; echo 'set -eu'
		cat "$1"
		echo '. /etc/xogta/estate.conf'; echo ': "${PG_VERSION:=17}"'; echo 'case ${1:-} in again ) kd_again ;; * ) kd_run ;; esac'
	} | put_file "$KD_BIN" 0755
	put_file /etc/systemd/system/xogta-keyring-day.service 0644 <<-EOF
		[Unit]
		Description=the keyring's day: its dump, and the 30 days
		After=network-online.target postgresql.service
		Wants=network-online.target

		[Service]
		Type=oneshot
		ExecStart=/bin/sh $KD_BIN
		Nice=10
	EOF
	# systemd knows that the timer fired, and not how the run ended; a run that was cut by the power, or that another host began, is over for it. So
	# every half hour, and after a boot, the run's own record is looked at: see kd_again.
	put_file /etc/systemd/system/xogta-keyring-day-again.service 0644 <<-EOF
		[Unit]
		Description=the keyring's day once more, when today's has no good end
		After=network-online.target postgresql.service

		[Service]
		Type=oneshot
		ExecStart=/bin/sh $KD_BIN again
	EOF
	put_file /etc/systemd/system/xogta-keyring-day-again.timer 0644 <<-EOF
		[Unit]
		Description=looks whether the keyring's day of today has a good end

		[Timer]
		OnBootSec=3min
		OnUnitActiveSec=30min
		AccuracySec=1min

		[Install]
		WantedBy=timers.target
	EOF
	# UTC, so that no day is skipped or done twice when the clocks change. A host that was off at
	# that time does it when it comes up.
	put_file /etc/systemd/system/xogta-keyring-day.timer 0644 <<-EOF
		[Unit]
		Description=the keyring's day

		[Timer]
		OnCalendar=*-*-* $(cat "$KD/time"):00 UTC
		Persistent=true
		AccuracySec=1min

		[Install]
		WantedBy=timers.target
	EOF
	systemctl daemon-reload; systemctl enable --now xogta-keyring-day-again.timer >/dev/null 2>&1 && systemctl enable --now xogta-keyring-day.timer >/dev/null 2>&1 || fail "the timer of the keyring's day could not be switched on"
	say "the keyring's day begins at $(cat "$KD/time") UTC. Its login for the targets: $KD/login.pub"
}
# kd_migrated <DSN file> <command>...: the command changes the vault's tables, which the keyring's day may not hold meanwhile,
# with its dump or the primary's part of its clean-up. Whichever host is at it, after a failover the other, its sessions have a name
# in the database. So it is waited for there, and again when it began just then. Somebody else is not waited for: the command says
# what holds the tables.
# Nor is the standby's part of the clean-up. It is connected for hours before a run, holds nothing while it waits, and waits itself for
# the day on the primary's host, which waits for an install there: each would wait for the next. If it was in the way with an
# answer at just that moment, the command is tried again.
KD_NAME=artio-keyring-day KD_STOP="It can be stopped for an install that cannot wait: systemctl stop xogta-keyring-day on that host. It is begun again within half an hour, and waits for the install then"
kd_dumping() { # since when, in kg_since
	kg_since=$(vault_db "$1" "SELECT to_char(min(backend_start) AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI') FROM pg_stat_activity WHERE datname = current_database() AND application_name = '$KD_NAME'" 2>/dev/null) || return 1
	case $kg_since in "" | *[!0-9:\ -]* ) return 1 ;; esac
}
kd_migrated() {
	kg_dsn=$1 kg_n=0 kg_more=0; shift
	kg_goes_on() { [ "$kg_n" -lt "${KD_DUMP_WAIT:-720}" ] || fail "the keyring's day is at work in the vault's database since $kg_since UTC. The tables were not changed by this install, or not all, and the vault goes on. Run this again when it has ended. $KD_STOP"; }
	while :; do
		while kd_dumping "$kg_dsn"; do
			[ $((kg_n % 6)) != 0 ] || say "  waiting for the keyring's day, which is at work in the database since $kg_since UTC. The tables are changed when it is through; this waits $((${KD_DUMP_WAIT:-720} * ${KD_DUMP_PAUSE:-10} / 60)) minutes at most"
			kg_n=$((kg_n + 1)); kg_goes_on
			sleep "${KD_DUMP_PAUSE:-10}"
		done
		"$@" && return 0
		if ! kd_dumping "$kg_dsn"; then
			kg_more=$((kg_more + 1)); [ "$kg_more" -lt 3 ] && [ "$(vault_db "$kg_dsn" "SELECT count(*) > 0 FROM pg_stat_activity WHERE datname = current_database() AND application_name LIKE 'artio-keyringd clean%'" 2>/dev/null)" = t ] || return 1
			say "  the standby's part of the keyring's day is connected, and may have been in the way. Once more in ${KD_DUMP_PAUSE:-10} seconds"
			sleep "${KD_DUMP_PAUSE:-10}"; continue
		fi
		kg_n=$((kg_n + 9)); kg_goes_on # -migrate waits a minute and a half for the tables before it gives up
	done
}
# kd_busy: an install does not begin while a run is at work.
kd_busy() {
	! systemctl is-active --quiet xogta-keyring-day.service 2>/dev/null && [ "$(systemctl show xogta-keyring-day.service -p ActiveState --value 2>/dev/null)/$(systemctl show xogta-keyring-day.service -p SubState --value 2>/dev/null)" != activating/start ] ||
		fail "the keyring's day is at work on this host (systemctl status xogta-keyring-day). Nothing was changed. Run this again when it has ended. $KD_STOP"
}
