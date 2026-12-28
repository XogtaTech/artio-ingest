#!/bin/sh
# Install one estate role on this host, from a binary release.
#
#   curl -fsSL https://downloads.xogtatech.com/estate/install.sh | sudo sh -s -- --role keyring
#
# Air-gapped, or a host that cannot reach the release server:
#
#   sh install.sh --role custody --archive xogta-custody-0.1.0-linux-amd64.tar.gz --checksums SHA256SUMS
#
# The roles, and what each box becomes:
#
#   keyring   the key vault: artio-keyringd and its synchronous Postgres pair
#   custody   the PCI vault: gateway, tokenize, vaultsvc, hmacsvc, HashiCorp
#             Vault, and its synchronous Postgres pair
#   source    the source system: the artio tools that read the mainframe file
#             and call both vaults
#   orchestra           the control plane: k3s, the master chart, and the metrics stack
#   standby   a vault's synchronous Postgres standby, on its own host
#   target    the destination: MinIO, an Iceberg catalog and the loader
#
# This script does the part that is the same for every role — verify the
# archive, install the binaries, put the mesh up — and then runs the role's own
# setup.sh from inside the archive. The role script is versioned with the
# binaries it configures, so upgrading a host cannot leave a new service
# running under an old unit file.
#
# What it needs before it runs, written by estate.sh on the operator's machine:
#
#   /etc/xogta/estate.conf   the hosts, their mesh addresses, this host's role
#   /etc/xogta/tls/          the estate CA and this host's certificate and key
#   /etc/xogta/wg.key        this host's WireGuard private key
#
# Nothing here generates a certificate or a mesh key. A host that mints its own
# identity is a host that can be replaced by any other host that does the same.
#
# The whole script is inside main(), so a download cut short by the network
# runs nothing rather than half of it.

set -eu

usage() {
	cat <<'EOF'
Install an xogtatech estate role.

Usage: install.sh --role <keyring|custody|source|orchestra> [options]

  --role ROLE           what this host becomes                      XOGTA_ROLE
  --version VERSION     release to install (default: latest)        XOGTA_VERSION
  --install-dir DIR     where versions are kept                      XOGTA_INSTALL_DIR
                        (default /opt/xogta/<role>, so two roles can share a host)
  --bin-dir DIR         where commands are linked (default /usr/local/bin)
  --base-url URL        release server or internal mirror           XOGTA_BASE_URL
  --archive FILE        install from a local archive; no network    XOGTA_ARCHIVE
  --checksums FILE      SHA256SUMS for --archive (required with it) XOGTA_CHECKSUMS
  --estate-conf FILE    the estate description                      XOGTA_ESTATE_CONF
                        (default /etc/xogta/estate.conf)
  --skip-setup          install the binaries but do not configure the host
  -h, --help            show this help

  XOGTA_DOWNLOAD_TOKEN  a bearer token sent with every download, for a release
                        behind authentication
EOF
}

say()  { printf '%s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }
need_arg() { [ $# -ge 2 ] || fail "$1 needs a value"; }

main() {
	role=${XOGTA_ROLE:-}
	version=${XOGTA_VERSION:-latest}
	# Per role, so one host can carry two of them: the orchestra control plane
	# beside a vault's standby, say. A shared "current" symlink would have the
	# second install quietly replace the first one's role files.
	install_dir=${XOGTA_INSTALL_DIR:-}
	bin_dir=${XOGTA_BIN_DIR:-/usr/local/bin}
	base_url=${XOGTA_BASE_URL:-https://downloads.xogtatech.com/estate}
	archive=${XOGTA_ARCHIVE:-}
	checksums=${XOGTA_CHECKSUMS:-}
	estate_conf=${XOGTA_ESTATE_CONF:-/etc/xogta/estate.conf}
	skip_setup=no

	while [ $# -gt 0 ]; do
		case $1 in
			--role) need_arg "$@"; role=$2; shift 2 ;;
			--role=*) role=${1#*=}; shift ;;
			--version) need_arg "$@"; version=$2; shift 2 ;;
			--version=*) version=${1#*=}; shift ;;
			--install-dir) need_arg "$@"; install_dir=$2; shift 2 ;;
			--install-dir=*) install_dir=${1#*=}; shift ;;
			--bin-dir) need_arg "$@"; bin_dir=$2; shift 2 ;;
			--bin-dir=*) bin_dir=${1#*=}; shift ;;
			--base-url) need_arg "$@"; base_url=$2; shift 2 ;;
			--base-url=*) base_url=${1#*=}; shift ;;
			--archive) need_arg "$@"; archive=$2; shift 2 ;;
			--archive=*) archive=${1#*=}; shift ;;
			--checksums) need_arg "$@"; checksums=$2; shift 2 ;;
			--checksums=*) checksums=${1#*=}; shift ;;
			--estate-conf) need_arg "$@"; estate_conf=$2; shift 2 ;;
			--estate-conf=*) estate_conf=${1#*=}; shift ;;
			--skip-setup) skip_setup=yes; shift ;;
			-h | --help) usage; exit 0 ;;
			*) usage >&2; fail "unknown option: $1" ;;
		esac
	done

	case $role in
		keyring | custody | source | orchestra | standby | target | agent ) ;;
		"" ) usage >&2; fail "--role is required" ;;
		* ) fail "unknown role '$role'" ;;
	esac
	[ -n "$install_dir" ] || install_dir=/opt/xogta/$role
	[ "$(id -u)" = 0 ] || fail "this must run as root: it installs packages, units and a firewall"
	[ -n "$archive" ] || command -v curl >/dev/null 2>&1 || fail "curl is required to download a release"

	os=$(uname -s | tr '[:upper:]' '[:lower:]')
	[ "$os" = linux ] || fail "the estate roles install on linux; this is $os"
	case $(uname -m) in
		x86_64 | amd64 ) arch=amd64 ;;
		aarch64 | arm64 ) arch=arm64 ;;
		* ) fail "unsupported architecture: $(uname -m)" ;;
	esac

	if command -v sha256sum >/dev/null 2>&1; then
		sha256() { sha256sum "$@"; }
	elif command -v shasum >/dev/null 2>&1; then
		sha256() { shasum -a 256 "$@"; }
	else
		fail "need sha256sum or shasum to verify the archive"
	fi

	tmp=$(mktemp -d)
	op_here=no
	trap 'rm -rf "$tmp"; [ "$op_here" = no ] || rm -f /run/xogta/vault-operator.env' EXIT
	trap 'exit 1' HUP INT TERM PIPE

	# A download is an archive plus the checksums that vouch for it. Both, or
	# neither: an archive installed without its SHA256SUMS is an archive
	# nobody checked.
	if [ -n "$archive" ]; then
		[ -n "$checksums" ] || fail "--archive needs --checksums"
		[ -r "$archive" ] || fail "cannot read $archive"
		[ -r "$checksums" ] || fail "cannot read $checksums"
		cp "$archive" "$tmp/" && cp "$checksums" "$tmp/SHA256SUMS"
		name=$(basename "$archive")
		version=$(printf '%s' "$name" | sed -e "s/^xogta-$role-//" -e "s/-$os-$arch\.tar\.gz$//")
	else
		# The token goes to curl as a header read from stdin, so it is one
		# whole header and never on a command line another user can see in ps.
		fetch() {
			if [ -n "${XOGTA_DOWNLOAD_TOKEN:-}" ]; then
				printf 'Authorization: Bearer %s\n' "$XOGTA_DOWNLOAD_TOKEN" | curl -fsSL -H @- "$@"
			else
				curl -fsSL "$@"
			fi
		}
		if [ "$version" = latest ]; then
			version=$(fetch "$base_url/latest.txt" | tr -d ' \t\r\n') ||
				fail "cannot read $base_url/latest.txt"
			[ -n "$version" ] || fail "$base_url/latest.txt is empty"
		fi
		name="xogta-$role-$version-$os-$arch.tar.gz"
		say "fetching $name"
		fetch -o "$tmp/$name" "$base_url/$version/$name" ||
			fail "cannot download $base_url/$version/$name"
		fetch -o "$tmp/SHA256SUMS" "$base_url/$version/SHA256SUMS" ||
			fail "cannot download $base_url/$version/SHA256SUMS"
	fi

	( cd "$tmp" && grep " $name\$" SHA256SUMS >expected.sums &&
		[ -s expected.sums ] && sha256 -c expected.sums >/dev/null ) ||
		fail "$name does not match SHA256SUMS; nothing was installed"
	say "verified $name"

	# One install at a time on this host. Of one that was ended from the operator's machine the role can be at work for some minutes more: it ends at
	# the next thing it says. The role does not get the lock, or whatever it starts would keep it.
	if ! (umask 077; mkdir -p /run/xogta && : >>/run/xogta/install.lock) || ! exec 9>>/run/xogta/install.lock; then fail "/run/xogta/install.lock could not be opened; nothing was installed"; fi
	if ! flock -n 9; then
		say "waiting for another install on this host: $(cat /run/xogta/install.lock)"
		flock -w "${XOGTA_INSTALL_WAIT:-300}" 9 ||
			fail "another install is still at work on this host: $(cat /run/xogta/install.lock). Nothing was installed. See what it does (ps -p <process>), and run this again when it is through"
	fi
	echo "$role $version, process $$, since $(date -u +%H:%M:%S) UTC" >/run/xogta/install.lock

	( cd "$tmp" && gzip -dc "$name" | tar -xf - )
	unpacked="$tmp/xogta-$role-$version-$os-$arch"
	[ -d "$unpacked" ] || fail "archive did not contain xogta-$role-$version-$os-$arch"

	# Versions live side by side and a symlink says which one is current, so a
	# bad upgrade is one symlink away from the previous one. Same shape as
	# release/install.sh, for the same reason.
	dest="$install_dir/versions/$version"
	mkdir -p "$install_dir/versions"
	# The tools of a source host can be at work in a job of the Agent's, which has this directory mounted. The same release again leaves it as it is, when
	# also each file's owner and mode are those that this install would give it. Another build of it, or one that was changed, is copied beside, and takes its place in one step; the one before goes with the next that comes.
	if [ "$role" = source ] && [ -d "$dest" ]; then
		modes() { (cd "$1" && find . -exec ls -ldn {} + | awk '{ print $1, $3, $4, $NF }' | sort); }
		rm -rf "$install_dir/versions/.new"
		cp -R "$unpacked" "$install_dir/versions/.new"
		if diff -r "$install_dir/versions/.new" "$dest" >/dev/null 2>&1 && [ "$(modes "$install_dir/versions/.new")" = "$(modes "$dest")" ]; then
			rm -rf "$install_dir/versions/.new"
		else
			rm -rf "$install_dir/versions/.was"
			mv "$dest" "$install_dir/versions/.was"; mv "$install_dir/versions/.new" "$dest"
		fi
	else
		rm -rf "$dest"
		cp -R "$unpacked" "$dest"
	fi
	in_use() {
		ln -sfn "$dest" "$install_dir/current"
		mkdir -p "$bin_dir"
		for f in "$install_dir/current/bin/"*; do
			[ -f "$f" ] || continue
			ln -sfn "$f" "$bin_dir/$(basename "$f")"
		done
	}
	# The vaults' roles end where something is not as it has to be, and the release that was
	# here goes on: after a restart too, when units of 1.0.0.103 and before start what
	# "current" names. So over a vault that is there the links change when its role is through,
	# or has written a unit for this version.
	later=no
	case $role in keyring | custody ) [ "$skip_setup" = yes ] || { [ ! -e "$install_dir/current" ] && [ ! -L "$install_dir/current" ]; } || later=yes ;; esac
	[ "$later" = yes ] || in_use
	say "installed $role $version into $dest"

	[ "$skip_setup" = yes ] && { say "skipping host setup (--skip-setup)"; exit 0; }

	[ -r "$estate_conf" ] ||
		fail "no estate description at $estate_conf; estate.sh writes it, or pass --estate-conf"

	# What estate.sh sent of a Vault for this install, and not for the one before it. It goes when this ends, however.
	[ -z "${XOGTA_OPERATOR_FROM:-}" ] || { op_here=yes; mv -f "$XOGTA_OPERATOR_FROM" /run/xogta/vault-operator.env; }
	rc=0
	XOGTA_ROLE=$role XOGTA_VERSION=$version XOGTA_INSTALL_DIR=$install_dir \
		XOGTA_BIN_DIR=$bin_dir XOGTA_ESTATE_CONF=$estate_conf \
		sh "$dest/role/setup.sh" 9>&- || rc=$?
	if [ "$later" = yes ]; then
		if [ "$rc" = 0 ] || grep -qsF "$dest/" /etc/systemd/system/xogta-*.service; then in_use
		else say "$role $version is not in use: $install_dir/current is still $(readlink "$install_dir/current")"; fi
	fi
	exit "$rc"
}

main "$@"
