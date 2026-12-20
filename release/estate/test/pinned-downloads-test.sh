#!/bin/sh
# The estate roles run as root, so nothing they install from upstream may be
# a moving target. This checks that:
#
#   - no role, and not lib.sh, pipes curl or wget into a shell;
#   - fetch_pinned (lib.sh) keeps a download whose sha256 matches, and
#     removes and refuses one that does not, or that could not be fetched;
#   - every pinned checksum in the roles is a full sha256;
#   - install.sh sends XOGTA_DOWNLOAD_TOKEN as one whole Authorization
#     header on curl's stdin, never as words on its command line.
#
#   release/estate/test/pinned-downloads-test.sh            offline checks
#   release/estate/test/pinned-downloads-test.sh --online   also downloads each
#       pinned upstream file (helm, k3s and its install script, prometheus,
#       seaweedfs) for both architectures and checks it against the committed sha256
#
# Needs sh, curl and sha256sum.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ESTATE=$HERE/..
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fails=0
ok() { echo "ok   $1"; }
no() { echo "FAIL $1"; fails=$((fails + 1)); }

# 1. No curl/wget output piped into a shell, outside comments: straight into
# sh/bash, or into a command behind variable assignments, which is how
# `curl https://get.k3s.io | INSTALL_K3S_EXEC="..." sh -` looks when the
# assignment's value runs on over several lines.
piped=$(grep -nE '(curl|wget)[^#]*[^|]\|[[:space:]]*(sudo[[:space:]]+)?(env[[:space:]]+)?((ba|da|z|k)?sh([[:space:]]|$)|[A-Za-z_][A-Za-z0-9_]*=)' \
	"$ESTATE/lib.sh" "$ESTATE"/roles/*/*.sh | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
if [ -z "$piped" ]; then
	ok "no download is piped into a shell"
else
	no "a download is piped into a shell:"
	echo "$piped" | sed 's/^/     /'
fi

# 2. fetch_pinned.
# shellcheck disable=SC1091 # lib.sh is found at run time from this script's directory ($ESTATE); CI lints without -x
. "$ESTATE/lib.sh"
printf 'pinned content\n' > "$W/src"
good=$(sha256sum "$W/src" | awk '{print $1}')
bad=0000000000000000000000000000000000000000000000000000000000000000

if fetch_pinned "file://$W/src" "$good" "$W/got" 2>/dev/null && cmp -s "$W/src" "$W/got"; then
	ok "a matching sha256 is kept"
else
	no "a matching sha256 was not kept"
fi

rc=0; fetch_pinned "file://$W/src" "$bad" "$W/bad" 2>/dev/null || rc=$?
if [ "$rc" = 2 ] && [ ! -e "$W/bad" ]; then
	ok "a different sha256 is refused and the file removed"
else
	no "a different sha256 gave rc=$rc$( [ -e "$W/bad" ] && echo ', file left behind')"
fi

rc=0; fetch_pinned "file://$W/src" "" "$W/none" 2>/dev/null || rc=$?
if [ "$rc" = 2 ] && [ ! -e "$W/none" ]; then
	ok "no sha256 is refused"
else
	no "no sha256 gave rc=$rc"
fi

rc=0; fetch_pinned "file://$W/absent" "$good" "$W/absent.out" 2>/dev/null || rc=$?
if [ "$rc" = 1 ] && [ ! -e "$W/absent.out" ]; then
	ok "a failed download is reported"
else
	no "a failed download gave rc=$rc"
fi

# 3. Every pinned checksum is 64 hex digits.
short=$(grep -hoE '(SHA256[A-Z0-9_]*=|want=)[0-9a-fx]+' "$ESTATE/lib.sh" "$ESTATE"/roles/*/*.sh |
	grep -vE '=[0-9a-f]{64}$' || true)
if [ -z "$short" ]; then
	ok "every pinned sha256 is 64 hex digits"
else
	no "malformed pinned sha256: $short"
fi

# 4. install.sh's download token: one whole "Authorization: Bearer <token>"
# header, given to curl on stdin. Word-split on the command line it became
# a header with no token plus a stray URL made of the token, and it showed
# in ps. curl, id and uname are shims: nothing is downloaded or installed.
mkdir -p "$W/shim"
cat > "$W/shim/curl" <<'SHIM'
#!/bin/sh
printf '%s\n' "$@" >> "$SHIM_LOG.argv"
case " $* " in *" -H @- "*) cat >> "$SHIM_LOG.stdin" ;; esac
exit 22
SHIM
printf '#!/bin/sh\necho 0\n' > "$W/shim/id"
cat > "$W/shim/uname" <<'SHIM'
#!/bin/sh
case ${1:-} in -m) echo x86_64 ;; *) echo Linux ;; esac
SHIM
chmod +x "$W/shim/curl" "$W/shim/id" "$W/shim/uname"
SHIM_LOG=$W/curl PATH="$W/shim:$PATH" XOGTA_DOWNLOAD_TOKEN='t0ken with space' \
	sh "$ESTATE/install.sh" --role keyring --version 0.0.0 --install-dir "$W/inst" \
	--bin-dir "$W/bin" --skip-setup >/dev/null 2>&1 || true
if [ -s "$W/curl.argv" ] && ! grep -F t0ken "$W/curl.argv" >/dev/null &&
	[ "$(sed -n 1p "$W/curl.stdin" 2>/dev/null)" = "Authorization: Bearer t0ken with space" ]; then
	ok "install.sh sends the download token as one header on stdin"
else
	no "install.sh does not send the download token as one header on stdin:"
	sed 's/^/     argv: /' "$W/curl.argv" 2>/dev/null || true
fi

# 5. Online: the committed checksums are those of the real files.
if [ "${1:-}" = "--online" ]; then
	pins() { sed -n "s/^$1=//p" "$ESTATE/roles/orchestra/setup.sh"; }
	K3S_RELEASE=https://github.com/k3s-io/k3s/releases/download/$(pins K3S_TAG)
	HELM_VERSION=$(pins HELM_VERSION)
	check() {
		if fetch_pinned "$1" "$2" "$W/online" >/dev/null 2>&1; then ok "$1"; else no "$1 does not match its pinned sha256"; fi
		rm -f "$W/online"
	}
	check "$K3S_RELEASE/k3s" "$(pins K3S_SHA256_AMD64)"
	check "$K3S_RELEASE/k3s-arm64" "$(pins K3S_SHA256_ARM64)"
	check "https://raw.githubusercontent.com/k3s-io/k3s/$(pins K3S_TAG)/install.sh" "$(pins K3S_INSTALL_SH_SHA256)"
	check "https://get.helm.sh/helm-$HELM_VERSION-linux-amd64.tar.gz" "$(pins HELM_SHA256_AMD64)"
	check "https://get.helm.sh/helm-$HELM_VERSION-linux-arm64.tar.gz" "$(pins HELM_SHA256_ARM64)"
	prom=$(sed -n 's/.*PROMETHEUS_VERSION:-\([0-9.]*\)}.*/\1/p' "$ESTATE/lib.sh")
	for a in amd64 arm64; do
		want=$(sed -n "s/^[[:space:]]*$a ) want=\([0-9a-f]*\) ;;/\1/p" "$ESTATE/lib.sh")
		check "https://github.com/prometheus/prometheus/releases/download/v$prom/prometheus-$prom.linux-$a.tar.gz" "$want"
	done
	weed=$(sed -n 's/^[[:space:]]*tag=\([0-9.]*\)$/\1/p' "$ESTATE/roles/target/setup.sh")
	for a in amd64 arm64; do
		want=$(sed -n "s/^[[:space:]]*$a ) want=\([0-9a-f]*\) ;;/\1/p" "$ESTATE/roles/target/setup.sh")
		check "https://github.com/seaweedfs/seaweedfs/releases/download/$weed/linux_$a.tar.gz" "$want"
	done
fi

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "all passed"
