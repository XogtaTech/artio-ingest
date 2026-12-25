#!/bin/sh
# Install the xogtatech data platform's command-line tools from a binary release.
#
#   curl -fsSL https://downloads.xogtatech.com/artio/install.sh | sh
#   curl -fsSL https://downloads.xogtatech.com/artio/install.sh | sudo sh -s -- --version 1.4.0
#
# Air-gapped hosts: copy the archive and its SHA256SUMS across, then
#
#   sh install.sh --archive artio-1.4.0-linux-amd64.tar.gz --checksums SHA256SUMS
#
# Run as root it installs system-wide (/opt/artio, linked into /usr/local/bin);
# as anyone else, into their home (~/.local/share/artio, ~/.local/bin). It
# never calls sudo itself. Every option has an environment variable, for
# configuration management that would rather not build a command line.
#
# What it guarantees:
#   - the archive matches SHA256SUMS, or nothing is installed;
#   - every tool in it runs on this host and reports the version the archive
#     records for it (TOOL_VERSIONS: artio-etl reports its own release, not
#     the channel's) before the live installation is touched, so a failed
#     upgrade leaves the previous version exactly as it was;
#   - all tools switch version together, through one symlink. A mixed set is
#     the failure docs/INSTALL.md warns about: artio-run passes flags that an
#     older artio-load rejects.
#   - the previous version is kept beside the new one, for rollback.
#
# The whole script is inside main(), so a download cut short by the network
# runs nothing rather than half of it.

set -eu

usage() {
	cat <<'EOF'
Install the xogtatech data platform command-line tools.

Usage: install.sh [options]

  --version VERSION     release to install (default: latest)       ARTIO_VERSION
  --install-dir DIR     where versions are kept                     ARTIO_INSTALL_DIR
                        (default: /opt/artio as root, else ~/.local/share/artio)
  --bin-dir DIR         where the commands are linked               ARTIO_BIN_DIR
                        (default: /usr/local/bin as root, else ~/.local/bin)
  --base-url URL        release server or internal mirror           ARTIO_BASE_URL
                        (default: https://downloads.xogtatech.com/artio)
  --archive FILE        install from a local archive; no network    ARTIO_ARCHIVE
  --checksums FILE      SHA256SUMS for --archive (required with it) ARTIO_CHECKSUMS
  --uninstall           remove the tools and every installed version

  ARTIO_DOWNLOAD_TOKEN  a bearer token sent with every download, for a
                        release behind authentication (a private bucket)
  -h, --help            show this help

Examples:
  curl -fsSL https://downloads.xogtatech.com/artio/install.sh | sh
  curl -fsSL https://downloads.xogtatech.com/artio/install.sh | sudo sh -s -- --version 1.4.0
  sh install.sh --archive artio-1.4.0-linux-amd64.tar.gz --checksums SHA256SUMS

  # From a private Google Cloud Storage bucket:
  T=$(gcloud auth print-access-token)
  curl -fsSL -H "Authorization: Bearer $T" https://storage.googleapis.com/BUCKET/artio/install.sh |
    ARTIO_DOWNLOAD_TOKEN=$T sh -s -- --base-url https://storage.googleapis.com/BUCKET/artio
EOF
}

say() { printf '%s\n' "$*"; }
fail() {
	printf 'error: %s\n' "$*" >&2
	exit 1
}

main() {
	version=${ARTIO_VERSION:-latest}
	install_dir=${ARTIO_INSTALL_DIR:-}
	bin_dir=${ARTIO_BIN_DIR:-}
	base_url=${ARTIO_BASE_URL:-https://downloads.xogtatech.com/artio}
	archive=${ARTIO_ARCHIVE:-}
	checksums=${ARTIO_CHECKSUMS:-}
	action=install

	while [ $# -gt 0 ]; do
		case $1 in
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
			--uninstall) action=uninstall; shift ;;
			-h | --help) usage; exit 0 ;;
			*) usage >&2; fail "unknown option: $1" ;;
		esac
	done

	if [ "$(id -u)" -eq 0 ]; then
		install_dir=${install_dir:-/opt/artio}
		bin_dir=${bin_dir:-/usr/local/bin}
	else
		[ -n "${HOME:-}" ] || fail "HOME is not set; pass --install-dir and --bin-dir"
		install_dir=${install_dir:-$HOME/.local/share/artio}
		bin_dir=${bin_dir:-$HOME/.local/bin}
	fi
	case $install_dir in /*) ;; *) fail "--install-dir must be an absolute path: $install_dir" ;; esac
	case $bin_dir in /*) ;; *) fail "--bin-dir must be an absolute path: $bin_dir" ;; esac
	install_dir=${install_dir%/}
	bin_dir=${bin_dir%/}
	base_url=${base_url%/}

	if [ "$action" = uninstall ]; then
		uninstall
		return
	fi

	# Binaries are read by every account that runs a pipeline, not only the
	# one that installed them.
	umask 022

	tmp=$(mktemp -d 2>/dev/null || mktemp -d -t artio-install)
	staging=""
	trap 'rm -rf "$tmp" ${staging:+"$staging"}' EXIT
	trap 'rm -rf "$tmp" ${staging:+"$staging"}; exit 130' INT TERM

	if [ -n "$archive" ]; then
		[ -n "$checksums" ] || fail "--archive needs --checksums: an archive is only installed once it is verified"
		[ -f "$archive" ] || fail "no such archive: $archive"
		[ -f "$checksums" ] || fail "no such checksums file: $checksums"
		file=$(basename "$archive")
		# The version and platform are the archive's, whatever this host is;
		# the run check below is what catches an archive for the wrong host.
		version=$(archive_version "$file")
		cp "$archive" "$tmp/$file"
		cp "$checksums" "$tmp/SHA256SUMS"
	else
		detect_platform
		if [ "$version" = latest ]; then
			fetch "$base_url/latest.txt" "$tmp/latest.txt" || fail "cannot read the latest version from $base_url/latest.txt"
			version=$(tr -d ' \t\r\n' <"$tmp/latest.txt")
		fi
		version=${version#v}
		check_version "$version"
		file="artio-$version-$platform.tar.gz"
		say "downloading artio $version for $platform"
		fetch "$base_url/$version/SHA256SUMS" "$tmp/SHA256SUMS" ||
			fail "cannot download $base_url/$version/SHA256SUMS; is $version a released version?"
		fetch "$base_url/$version/$file" "$tmp/$file" ||
			fail "cannot download $base_url/$version/$file; this platform may not be offered in $version"
	fi

	verify_checksum "$tmp/$file" "$file" "$tmp/SHA256SUMS"
	say "checksum ok"

	mkdir -p "$tmp/unpack"
	gzip -dc "$tmp/$file" | (cd "$tmp/unpack" && tar -xf -) || fail "cannot unpack $file"
	src="$tmp/unpack/${file%.tar.gz}"
	[ -d "$src/bin" ] || fail "$file does not contain ${file%.tar.gz}/bin; not a artio release archive"

	ensure_writable "$install_dir"
	ensure_writable "$bin_dir"
	mkdir -p "$install_dir/versions" "$bin_dir"

	# Staged beside its final place, so the move into place is a rename on one
	# filesystem, and so the tools are tried where they will run: a noexec /tmp
	# says nothing about whether they run from the install directory.
	staging="$install_dir/versions/.$version.$$"
	rm -rf "$staging"
	cp -R "$src" "$staging"

	# Run everything before switching anything. This is where an archive for
	# another architecture is found while the running installation is still
	# untouched. Each tool must report the version TOOL_VERSIONS records for
	# it: the archive is artio-ingest's release, and a sibling's tool
	# (artio-etl) reports its own. An archive without TOOL_VERSIONS (1.4.0)
	# records one version for every tool, the archive's.
	listed="$staging/TOOL_VERSIONS"
	if [ -f "$listed" ]; then
		while read -r tool want rest; do
			[ -n "$tool" ] || continue
			[ -n "$want" ] && [ -z "$rest" ] || fail "TOOL_VERSIONS in $file has a malformed line: $tool $want $rest"
			[ -f "$staging/bin/$tool" ] || fail "TOOL_VERSIONS in $file lists $tool, which the archive does not contain"
		done <"$listed"
	fi
	tools=""
	for tool_path in "$staging"/bin/*; do
		[ -f "$tool_path" ] || continue
		tool=$(basename "$tool_path")
		want=$version
		if [ -f "$listed" ]; then
			want=$(awk -v t="$tool" '$1 == t { n++; v = $2 } END { if (n == 1) print v }' "$listed")
			[ -n "$want" ] || fail "$tool is not listed exactly once in TOOL_VERSIONS in $file"
			check_version "$want"
		fi
		chmod 0755 "$tool_path"
		out=$("$tool_path" --version 2>&1) || fail "$tool does not run on this host: $out"
		case " $out " in
			*" $want "*) ;;
			*) fail "$tool reports '$out', expected version $want" ;;
		esac
		tools="$tools $tool"
	done
	[ -n "$tools" ] || fail "$file contains no tools"

	# A command this installer did not put there (a package manager's, a
	# hand-copied build) is not overwritten. Checked before the switch, so
	# refusing leaves nothing half done.
	for tool in $tools; do
		link="$bin_dir/$tool"
		if [ -e "$link" ] && [ ! -L "$link" ]; then
			fail "$link exists and is not a link this installer made; move it aside and run again"
		fi
	done

	previous=""
	if [ -f "$install_dir/current/VERSION" ]; then
		previous=$(cat "$install_dir/current/VERSION")
	fi

	dest="$install_dir/versions/$version"
	if [ -e "$dest" ]; then
		rm -rf "$dest.old.$$"
		mv "$dest" "$dest.old.$$"
		mv "$staging" "$dest"
		rm -rf "$dest.old.$$"
	else
		mv "$staging" "$dest"
	fi
	staging=""

	# The one switch: every tool resolves through current, so they change
	# version together.
	sync # the version is on the disk before anything names it
	ln -s "versions/$version" "$install_dir/.current.$$"
	# GNU mv -T replaces the link in one rename. Elsewhere (macOS, AIX) there
	# is a moment with no current; ln -n is not portable enough to lean on.
	if ! mv -T "$install_dir/.current.$$" "$install_dir/current" 2>/dev/null; then
		rm -f "$install_dir/.current.$$" "$install_dir/current"
		ln -s "versions/$version" "$install_dir/current"
	fi

	for tool in $tools; do
		link="$bin_dir/$tool"
		rm -f "$link"
		ln -s "$install_dir/current/bin/$tool" "$link"
	done

	# Links left by a tool an earlier version had and this one does not.
	for link in "$bin_dir"/artio-*; do
		[ -L "$link" ] || continue
		case $(link_target "$link") in
			"$install_dir"/current/bin/*) [ -e "$link" ] || rm -f "$link" ;;
		esac
	done

	# Keep the new version and the one it replaced; nothing older. Each version
	# is several hundred megabytes. A reinstall of the running version replaced
	# nothing, so it prunes nothing: the rollback target has to survive a repair.
	if [ -n "$previous" ] && [ "$previous" != "$version" ]; then
		for old in "$install_dir"/versions/* "$install_dir"/versions/.[!.]*; do
			[ -e "$old" ] || continue
			name=$(basename "$old")
			[ "$name" = "$version" ] && continue
			[ "$name" = "$previous" ] && continue
			rm -rf "$old"
		done
	fi

	say ""
	say "installed artio $version into $install_dir/versions/$version"
	for tool in $tools; do
		printf '  %s\n' "$bin_dir/$tool"
	done
	if [ -n "$previous" ] && [ "$previous" != "$version" ]; then
		say ""
		say "previous version $previous is kept; to roll back:"
		say "  ln -sfn versions/$previous $install_dir/current"
	fi
	case ":${PATH:-}:" in
		*":$bin_dir:"*) ;;
		*)
			say ""
			say "$bin_dir is not on your PATH. Add it, for example:"
			say "  export PATH=\"$bin_dir:\$PATH\""
			;;
	esac
}

link_target() {
	readlink "$1" 2>/dev/null || ls -ld "$1" | sed 's/.* -> //'
}

need_arg() {
	[ $# -ge 2 ] || fail "$1 needs a value"
}

check_version() {
	case $1 in
		"" | .* | *[!0-9A-Za-z.+-]*) fail "not a version: '$1'" ;;
	esac
}

# artio-1.4.0-linux-amd64.tar.gz -> 1.4.0. The platform is the last two
# dash-separated fields, so a version may itself contain dashes (1.4.0-rc.1).
archive_version() {
	case $1 in
		artio-*-*-*.tar.gz) ;;
		*) fail "$1 is not named artio-<version>-<os>-<arch>.tar.gz" ;;
	esac
	v=${1#artio-}
	v=${v%.tar.gz}
	v=${v%-*}
	v=${v%-*}
	check_version "$v"
	printf '%s' "$v"
}

detect_platform() {
	os=$(uname -s)
	arch=$(uname -m)
	case $os in
		Linux) os=linux ;;
		Darwin) os=darwin ;;
		AIX) os=aix; arch=ppc64 ;;
		*) fail "unsupported operating system: $os (releases cover Linux, macOS and AIX)" ;;
	esac
	case $arch in
		x86_64 | amd64) arch=amd64 ;;
		aarch64 | arm64) arch=arm64 ;;
		ppc64le) arch=ppc64le ;;
		ppc64) [ "$os" = aix ] || fail "big-endian Linux on POWER is not offered; ppc64le is" ;;
		*) fail "unsupported architecture: $arch" ;;
	esac
	# A shell running under Rosetta reports x86_64 on Apple silicon; install
	# the native build rather than the translated one.
	if [ "$os" = darwin ] && [ "$arch" = amd64 ] &&
		[ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ]; then
		arch=arm64
	fi
	platform="$os-$arch"
}

find_downloader() {
	if command -v curl >/dev/null 2>&1; then
		downloader=curl
	elif command -v wget >/dev/null 2>&1; then
		downloader=wget
	else
		fail "need curl or wget to download; or use --archive with a copied release"
	fi
}

fetch() {
	# file:// is for a mirror on a mounted share. Anything else must be
	# https: SHA256SUMS comes from the same place as the archive, so a
	# connection someone can tamper with defeats the check.
	case $1 in
		file://*) cp "${1#file://}" "$2" 2>/dev/null; return ;;
		https://*) ;;
		*) fail "--base-url must be https:// or file://: $1" ;;
	esac
	[ -n "${downloader:-}" ] || find_downloader
	# The token goes in a config file only this user can read, never on a
	# command line, where every other account on the host could see it in ps.
	auth=""
	if [ -n "${ARTIO_DOWNLOAD_TOKEN:-}" ]; then
		auth="$tmp/download.conf"
		if [ ! -f "$auth" ]; then
			(
				umask 077
				case $downloader in
					curl) printf 'header = "Authorization: Bearer %s"\n' "$ARTIO_DOWNLOAD_TOKEN" ;;
					wget) printf 'header = Authorization: Bearer %s\n' "$ARTIO_DOWNLOAD_TOKEN" ;;
				esac >"$auth"
			)
		fi
	fi
	case $downloader in
		curl) curl --proto '=https' --tlsv1.2 -fsSL --retry 3 ${auth:+-K "$auth"} -o "$2" "$1" ;;
		wget) wget --https-only -q ${auth:+--config="$auth"} -O "$2" "$1" ;;
	esac
}

sha256_of() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | awk '{print $1}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$1" | awk '{print $1}'
	elif command -v openssl >/dev/null 2>&1; then
		openssl dgst -sha256 "$1" | awk '{print $NF}'
	else
		fail "need sha256sum, shasum or openssl to verify the download"
	fi
}

verify_checksum() {
	want=$(awk -v f="$2" '$2 == f || $2 == "*" f { print $1; exit }' "$3")
	[ -n "$want" ] || fail "$2 is not listed in SHA256SUMS"
	got=$(sha256_of "$1")
	[ "$got" = "$want" ] || fail "checksum mismatch for $2 (expected $want, got $got); nothing was installed"
}

# The nearest existing ancestor has to be writable, or mkdir will fail halfway
# through. Said up front, with the two ways out.
ensure_writable() {
	d=$1
	while [ ! -d "$d" ]; do
		d=$(dirname "$d")
	done
	[ -w "$d" ] || fail "$d is not writable; run with sudo for a system-wide install, or pass --install-dir and --bin-dir under your home"
}

uninstall() {
	# Only a directory this installer made is removed; a mistyped
	# --install-dir must not become rm -rf of something else.
	if [ ! -d "$install_dir/versions" ] && [ ! -L "$install_dir/current" ]; then
		fail "$install_dir does not look like a artio installation; nothing removed"
	fi
	for link in "$bin_dir"/artio-*; do
		[ -L "$link" ] || continue
		case $(link_target "$link") in
			"$install_dir"/current/bin/*) rm -f "$link" && say "removed $link" ;;
		esac
	done
	rm -rf "$install_dir/versions" "$install_dir/current"
	rmdir "$install_dir" 2>/dev/null || true
	say "removed $install_dir"
}

main "$@"
