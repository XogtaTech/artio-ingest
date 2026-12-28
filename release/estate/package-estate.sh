#!/bin/sh
# Build the estate release: one archive per role, for machines rather than laptops.
#
# release/package.sh publishes the six tools a customer runs against their own
# data. This publishes the services those tools talk to — the two vaults and
# the source-side toolchain — so that a host can be brought up from a URL and a
# role name instead of a checkout and a person who remembers the order.
#
# The layout is release/package.sh's, because estate-install.sh verifies it the
# same way and an admin should not have to learn two:
#
#   <outdir>/install.sh
#   <outdir>/latest.txt                                       the default version
#   <outdir>/<version>/xogta-<role>-<version>-<os>-<arch>.tar.gz
#   <outdir>/<version>/xogta-<role>-<version>-<os>-<arch>.BUILDINFO.txt
#   <outdir>/<version>/xogta-approver-<version>-<os>-<arch>.tar.gz   tok-keys alone, for the
#                                             machine of whoever approves a move
#                                             from one KMS to another (docs/ESTATE.md)
#   <outdir>/<version>/SHA256SUMS                         archives and inventories
#
# Each archive carries BUILDINFO.txt (`go version -m` per binary) and its own
# SHA256SUMS over bin/* and that file; see release/buildinfo.sh.
#
# Usage:  XOGTA_VERSION=0.1.0 sh release/estate/package-estate.sh [outdir]
#
#   XOGTA_TARGETS="linux/amd64 linux/arm64"   default is linux/amd64: these are
#                                             servers, and every other platform
#                                             in package.sh is a workstation
#   XOGTA_ROLES="keyring custody source"      default is all of them
#   XOGTA_APPROVER_TARGETS="darwin/arm64"     default is linux and darwin, amd64
#                                             and arm64; made with the custody role
#   XOGTA_ALLOW_DIRTY=yes                     rehearse from uncommitted trees
#   XOGTA_SET_LATEST=no                       publish without moving latest.txt
#   XOGTA_COMPONENT_VERSIONS="artio-ingest=1.6.0.1.0.0.0-1 artio-keyring=..."
#                                             a platform release: each binary is
#                                             stamped with its own repository's
#                                             full version, and XOGTA_VERSION is
#                                             the platform (1.0.0.0-1). The
#                                             artio umbrella's platform.py prints
#                                             this list (components --format
#                                             stamps). A repository not listed
#                                             is stamped XOGTA_VERSION
#   BUNDLE_KAFKA=1                            put Kafka's tarball and its .sha512
#                                             in the source archive, so a source
#                                             host needs no download (air-gapped
#                                             estates). BUNDLE_KAFKA=/path/to.tgz
#                                             bundles a tarball you already have;
#                                             KAFKA_VERSION and APACHE_MIRROR as
#                                             for the role (default 4.3.2)
#   ARTIO_WITH_DB2=1                          add artio-extract-db2 to the source
#                                             archive (linux/amd64): the extractor
#                                             built with -tags db2sql against IBM's
#                                             CLI driver, which a SOURCE_KIND=db2
#                                             host needs. Building it accepts IBM's
#                                             licence for the driver on this
#                                             machine, as ARTIO_WITH_DB2=1 ./setup.sh
#                                             does. The driver comes from
#                                             ARTIO_DB2_CLIDRIVER_TGZ or
#                                             ~/.artio/db2/linuxx64_odbc_cli.tar.gz,
#                                             fetched once if absent from IBM's
#                                             ibmdb/db2drivers at a pinned commit
#                                             (v12.1.4) and checked against its
#                                             sha256 (DB2_CLIDRIVER_URL and
#                                             DB2_CLIDRIVER_SHA256 override both), and
#                                             is not put in the archive: the host
#                                             installs its own (roles/source/setup.sh)
set -eu

version=${XOGTA_VERSION:?set XOGTA_VERSION to the release being cut, e.g. 0.1.0}
version=${version#v}
case $version in
	*[!0-9A-Za-z.+-]* | "" | .* ) echo "BAD_VERSION: '$version'" >&2; exit 1 ;;
esac

here=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
estate=$(CDPATH='' cd -- "$here/.." && pwd)
out=${1:-$here/dist-estate}
mkdir -p "$out"
out=$(CDPATH='' cd -- "$out" && pwd)

if [ -e "$out/$version" ]; then
	echo "ALREADY_RELEASED: $out/$version exists. A published version is immutable; cut a new one." >&2
	exit 1
fi

# artio-custody joins the sibling list release/package.sh needs: the vault
# services live there, and nothing in this repository builds them. artio-orchestra is
# checked later, and only when the orchestra role is being built: it ships charts
# rather than binaries, and most releases do not need it.
for sibling in artio-keyring artio-custody artio-etl mainframego; do
	if [ ! -d "$estate/$sibling" ]; then
		echo "MISSING_SIBLING: $estate/$sibling is not there (see docs/INSTALL.md)." >&2
		exit 1
	fi
done

# The keyring's day runs "artio-keyringd clean", and an earlier key set goes only when the one in use is shown to have the same keys:
# earlier releases have the one not, and go by the names of the keys.
if [ ! -d "$estate/artio-keyring/keyvault/remains" ] || [ ! -f "$estate/artio-keyring/kms/set/prove.go" ]; then
	echo "OLD_SIBLING: artio-keyring is earlier than v1.8.1, which this installer needs." >&2
	exit 1
fi
if ! grep -qE 'artio-keyring/kms v1\.(8\.[1-9]|9|[1-9][0-9])' "$estate/artio-custody/keycustody/go.mod"; then
	echo "OLD_SIBLING: artio-custody is earlier than v1.7.2, which this installer needs." >&2
	exit 1
fi
# The units send vaultsvc a SIGHUP to follow a failover, and only from this
# release on does it take it as that: an earlier one would end.
if [ ! -f "$estate/artio-custody/vaultsvc/cmd/vaultsvc/follow.go" ]; then
	echo "OLD_SIBLING: artio-custody is earlier than v1.7.0, which this installer needs." >&2
	exit 1
fi

# The vault roles keep keys in key sets, and give the two repositories' programs commands
# that only these releases on have.
for need in artio-keyring/kms/set/command.go artio-custody/tokenizesvc/keyversions/keyversions.go; do
	if [ ! -f "$estate/$need" ]; then
		echo "OLD_SIBLING: ${need%%/*} has no key sets, which this installer needs." >&2
		exit 1
	fi
done

if command -v sha256sum >/dev/null 2>&1; then
	sha256() { sha256sum "$@"; }
elif command -v shasum >/dev/null 2>&1; then
	sha256() { shasum -a 256 "$@"; }
else
	echo "NO_SHA256: need sha256sum or shasum." >&2
	exit 1
fi

if [ "${XOGTA_ALLOW_DIRTY:-no}" != yes ] && command -v git >/dev/null 2>&1; then
	for repo in "$here" "$estate/artio-keyring" "$estate/artio-custody" "$estate/artio-etl" "$estate/mainframego" "$estate/artio-orchestra"; do
		[ -d "$repo/.git" ] || continue
		if [ -n "$(cd "$repo" && git status --porcelain)" ]; then
			echo "DIRTY_TREE: $repo has uncommitted changes; a release is built from commits." >&2
			exit 1
		fi
	done
fi

git_head() {
	# -e, not -d: a submodule's .git is a file.
	if command -v git >/dev/null 2>&1 && [ -e "$1/.git" ]; then
		(cd "$1" && git rev-parse HEAD)
	fi
}

# What each role runs. "<module dir>:<package under that dir>:<installed name>",
# the module dir relative to the estate so a sibling repository sits in the same
# list as this one.
#
# keyring is the key vault and the custodian CLI that erases a subject.
# custody is the five services plus the two setup tools its schema and its
# shard files come from — a box that cannot lay out its own storage is a box
# that needs a laptop present to finish the install.
# source is package.sh's tool list: the machine that reads the mainframe file
# talks to both vaults and needs all of it.
keyring_tools="artio-keyring/keyvault:./cmd/artio-keyringd:artio-keyringd
artio-keyring/custodian:./cmd/artio-keyring:artio-keyring"

# On the standby's host it serves nobody. Once a day it overwrites what erased keys leave in that
# host's Postgres files (lib.sh, "the keyring's day").
standby_tools="artio-keyring/keyvault:./cmd/artio-keyringd:artio-keyringd"

custody_tools="artio-custody/gateway:./cmd/gateway:tok-gateway
artio-custody/tokenizesvc:./cmd/tokenize:tok-tokenize
artio-custody/vaultsvc:./cmd/vaultsvc:tok-vaultsvc
artio-custody/hmacsvc:./cmd/hmacsvc:tok-hmacsvc
artio-custody/rotatesvc:./cmd/rotate:tok-rotate
artio-custody/keycustody:./cmd/tok-keys:tok-keys
artio-custody/core:./cmd/schemagen:tok-schemagen
artio-custody/core:./cmd/shardinit:tok-shardinit"

target_tools="artio-ingest/artio-load:./cmd/artio-load:artio-load
artio-ingest/artio-ship:./cmd/artio-ship:artio-ship
artio-etl:./cmd/artio-etl:artio-etl"

source_tools="artio-ingest/artio-decode:./cmd/artio-decode:artio-decode
artio-ingest/artio-extract:./cmd/artio-extract:artio-extract
artio-ingest/artio-ship:./cmd/artio-ship:artio-ship
artio-ingest/artio-load:./cmd/artio-load:artio-load
artio-ingest/artio-run:./cmd/artio-run:artio-run
artio-etl:./cmd/artio-etl:artio-etl"

roles=${XOGTA_ROLES:-keyring custody source orchestra standby target agent}
targets=${XOGTA_TARGETS:-linux/amd64}

tarflags=""
if [ "$(uname -s)" = Darwin ]; then
	tarflags="--no-xattrs --no-mac-metadata"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
stage="$work/$version"
mkdir -p "$stage"

# version_of <repository>: the version its binaries are stamped with. In a
# platform release that is the repository's own full version
# (<its semver>.<platform>.<service pack>-<build>), so artio-keyringd -version
# names the keyring release inside the platform drop; otherwise the release
# being cut.
version_of() {
	for pair in ${XOGTA_COMPONENT_VERSIONS:-}; do
		[ "${pair%%=*}" = "$1" ] && { printf '%s' "${pair#*=}"; return; }
	done
	printf '%s' "$version"
}
for pair in ${XOGTA_COMPONENT_VERSIONS:-}; do
	case ${pair#*=} in
		*[!0-9A-Za-z.+-]* | "" | .* ) echo "BAD_VERSION: '$pair' in XOGTA_COMPONENT_VERSIONS" >&2; exit 1 ;;
	esac
done

# The revision stamped into a binary is its own repository's, so a manifest or
# a -version says which build of that service is running rather than which
# build of this one. The version is its own repository's too (version_of).
stamp_for() {
	rev=$(git_head "$estate/$1")
	v=$(version_of "$1")
	printf '%s' "-s -w -X github.com/xogtatech/artio-ingest/artio-obs/version.Version=$v -X main.version=$v${rev:+ -X github.com/xogtatech/artio-ingest/artio-obs/version.Revision=$rev -X main.revision=$rev}"
}

# The licence and notice files of every repository a role's binaries are built
# from, under notices/<repository>/ at the path they have in that repository.
# The archive's own LICENSE is this repository's and covers the role scripts;
# a keyring or custody binary is another repository's work, with its own
# LICENSE and NOTICE, and the notices the code it carries requires (custody's
# GCM-SIV is derived from Tink, whose NOTICE travels with it) belong beside it.
# The files come from the same sibling checkouts the binaries are built from:
# each repository's top-level files, and any nested ones inside the module
# directories actually built, so a notice for code that is not linked is not
# shipped as if it were. Test data and vendored trees are not shipped code.
notice_re='(^|/)(LICENSE|LICENCE|COPYING|NOTICE|THIRD_PARTY)[^/]*$'
copy_notices() {
	echo "$1" | while IFS=: read -r dir pkg tool; do
		repo=${dir%%/*}
		sub=${dir#"$repo"}; sub=${sub#/}
		if [ -d "$estate/$repo/.git" ] && command -v git >/dev/null 2>&1; then
			files=$(cd "$estate/$repo" && {
				git ls-files -- ':(top)' | grep -v / || true
				[ -n "$sub" ] && git ls-files -- "$sub" || true
			})
		else
			files=$(cd "$estate/$repo" && {
				find . -maxdepth 1 -type f | sed 's|^\./||'
				[ -n "$sub" ] && find "$sub" -type f || true
			})
		fi
		printf '%s\n' "$files" | grep -E "$notice_re" |
			grep -v -E '(^|/)(testdata|vendor|node_modules|third_party)/' |
			sort -u | while read -r f; do
				mkdir -p "$2/notices/$repo/$(dirname "$f")"
				cp "$estate/$repo/$f" "$2/notices/$repo/$f"
			done
	done
	# Every binary-bearing role carries at least its own repository's LICENSE.
	for repo in $(echo "$1" | cut -d: -f1 | cut -d/ -f1 | sort -u); do
		if [ ! -f "$2/notices/$repo/LICENSE" ]; then
			echo "MISSING_NOTICES: no LICENSE copied for $repo" >&2
			exit 1
		fi
	done
}

# Every helper a role calls must exist in lib.sh.
#
# This is here because it has already happened: an edit to lib.sh removed
# pg_tls and pg_app_role along with the function being rewritten, the archives
# built and verified cleanly, and two hosts got as far as "pg_tls: not found"
# at the step that gives Postgres its certificate. A shell script cannot be
# compiled, so this is the nearest thing to a compiler it gets.
missing=""
defined=$(grep -oE '^[a-z_][a-z0-9_]*\(\)' "$here/release/estate/lib.sh" | tr -d '()' | sort -u)

# Names that look like helpers and are not. Postgres ships some as commands,
# and others are configuration keys and catalogue views that appear inside
# strings: pg_hba.conf, the pg_stat_replication view, ssl_* GUCs. The list is
# explicit so that an unrecognised name fails the build rather than being
# quietly matched away — a new one here costs a line, a missed helper costs a
# host at the step that needed it.
not_a_function="pg_createcluster pg_ctlcluster pg_lsclusters pg_dropcluster
pg_basebackup pg_isready pg_dump pg_restore pg_config pg_upgrade pg_hba
pg_database pg_depend pg_temp pg_stat_replication pg_stat_wal_receiver pg_read_all_stats pg_is_in_recovery
pg_prewarm pg_roles pg_authid pg_replication_slots pg_tables pg_class pg_namespace
tls_cert_file tls_key_file tls_min_version"

for rolefile in "$here"/release/estate/roles/*/setup.sh "$here"/release/estate/roles/*/run.sh "$here"/release/estate/roles/*/key-custody.sh; do
	[ -r "$rolefile" ] || continue
	# Command position is not only the start of a line: the helper that went
	# missing was reached through "if pg_tls ...", and mem_mb is only ever
	# called as "$(mem_mb)". Anchoring to the line start could not see either,
	# which is how a guard against this defect failed to catch this defect.
	# Comments go first so that prose naming a helper cannot fail a build.
	called=$(sed 's/#.*//' "$rolefile" |
		grep -oE '(^|[[:space:];&|(){}]|\$\()[[:space:]]*(pg_[a-z0-9_]+|fw_[a-z0-9_]+|tls_[a-z0-9_]+|metrics_[a-z0-9_]+|storage_[a-z0-9_]+|net_[a-z0-9_]+|host_[a-z0-9_]+|kms_[a-z0-9_]+|unit_log|vault_db|install_unit|docker_install|bucket_ready|ensure_user|write_secret_env|wait_http|rand_hex|numa_nodes|mem_mb|need_root|os_check|pkg_install|kube_secret|dockerconfigjson)' |
		grep -oE '[a-z0-9_]+$' | sort -u)
	for fn in $called; do
		skip=no
		for known in $not_a_function; do
			case $fn in "$known" ) skip=yes ;; esac
		done
		[ "$skip" = no ] || continue
		printf '%s\n' "$defined" | grep -qx "$fn" ||
			missing="$missing$(basename "$(dirname "$rolefile")")/$(basename "$rolefile"): $fn\n"
	done
done
if [ -n "$missing" ]; then
	printf 'UNDEFINED_HELPER: a role calls something lib.sh does not define:\n' >&2
	printf "$missing" >&2
	exit 1
fi

# bundle_kafka <role dir>: Kafka's tarball and Apache's .sha512 for it, beside
# the role's setup.sh, which uses them before any download (roles/source/
# setup.sh, "kafka tarball"). Checked here too: a bad tarball fails the build,
# not a host.
bundle_kafka() {
	kv=${KAFKA_VERSION:-4.3.2}
	ktgz="kafka_${SCALA_VERSION:-2.13}-$kv.tgz"
	kcache="$work/kafka"
	mkdir -p "$kcache"
	if [ ! -s "$kcache/$ktgz.sha512" ]; then
		curl -fsSL --connect-timeout 20 --max-time 120 -o "$kcache/$ktgz.sha512" \
			"https://downloads.apache.org/kafka/$kv/$ktgz.sha512" ||
		curl -fsSL --connect-timeout 20 --max-time 120 -o "$kcache/$ktgz.sha512" \
			"https://archive.apache.org/dist/kafka/$kv/$ktgz.sha512" ||
		{ echo "KAFKA_SHA512: could not fetch Apache's .sha512 for $ktgz" >&2; exit 1; }
	fi
	if [ ! -s "$kcache/$ktgz" ]; then
		if [ -f "$BUNDLE_KAFKA" ]; then
			cp "$BUNDLE_KAFKA" "$kcache/$ktgz"
		else
			got=no
			for u in ${APACHE_MIRROR:+"${APACHE_MIRROR%/}/kafka/$kv/$ktgz"} \
				"https://dlcdn.apache.org/kafka/$kv/$ktgz" \
				"https://archive.apache.org/dist/kafka/$kv/$ktgz"; do
				echo "  kafka: fetching $ktgz from ${u%%/kafka/*}"
				if curl -fsSL -C - --connect-timeout 20 --retry 5 -o "$kcache/$ktgz" "$u"; then got=yes; break; fi
			done
			[ "$got" = yes ] || { echo "KAFKA_DOWNLOAD: could not fetch $ktgz" >&2; exit 1; }
		fi
	fi
	want=$(sed "s/^[^:]*://" "$kcache/$ktgz.sha512" | tr -d ' \n\t\r' | tr 'A-F' 'a-f' | tr -cd '0-9a-f')
	have=$(if command -v sha512sum >/dev/null 2>&1; then sha512sum "$kcache/$ktgz"; else shasum -a 512 "$kcache/$ktgz"; fi | cut -d' ' -f1)
	[ "${#want}" -eq 128 ] && [ "$have" = "$want" ] ||
		{ echo "KAFKA_SHA512: $ktgz does not match Apache's SHA-512" >&2; exit 1; }
	cp "$kcache/$ktgz" "$kcache/$ktgz.sha512" "$1/"
	printf '  %-14s %-8s %s\n' "bundled" source "$ktgz (SHA-512 checked)"
}

# build_db2_extract <out> <os> <arch>: artio-extract with -tags db2sql, linked
# against IBM's CLI driver with its rpath at /opt/xogta/db2/clidriver/lib, where
# the source role puts the driver on a db2 host. cgo cannot cross-compile, so
# on anything but a Linux amd64 machine with a C compiler the build runs in a
# linux/amd64 Go container, the sources, their vendored modules and the driver
# streamed in and the binary streamed out (no bind mount, which Docker Desktop
# does not share from every directory). The modules are vendored here, from
# this machine's module cache, so the container needs no network; its build
# cache is a named volume, so a second build reuses it.
build_db2_extract() {
	[ "$2/$3" = linux/amd64 ] ||
		{ echo "DB2_PLATFORM: the Db2 build is linux/amd64 only (IBM's CLI driver); not for $2/$3" >&2; exit 1; }
	cli_tgz=${ARTIO_DB2_CLIDRIVER_TGZ:-$HOME/.artio/db2/linuxx64_odbc_cli.tar.gz}
	if [ ! -s "$cli_tgz" ]; then
		mkdir -p "$(dirname "$cli_tgz")"
		# IBM's own driver repository at a fixed commit: public.dhe.ibm.com
		# refuses scripted downloads (403), and a commit cannot change under
		# the digest. Another URL needs its own DB2_CLIDRIVER_SHA256.
		if [ -n "${DB2_CLIDRIVER_URL:-}" ]; then
			cli_url=$DB2_CLIDRIVER_URL
			cli_sha=${DB2_CLIDRIVER_SHA256:?DB2_CLIDRIVER_URL is set: give DB2_CLIDRIVER_SHA256, the sha256 of that archive}
		else
			cli_url=https://raw.githubusercontent.com/ibmdb/db2drivers/357e6081de0b2f794f18b5490e6cab6b1b84340a/clidriver/linuxx64_odbc_cli.tar.gz
			cli_sha=${DB2_CLIDRIVER_SHA256:-77b754d19be2cd5c55f6feb8bd951c2b17aa6646289944855612c5a2ac555f55}
		fi
		echo "  db2: fetching IBM's CLI driver into $cli_tgz"
		curl -fsSL -C - --connect-timeout 20 --retry 5 -o "$cli_tgz.part" "$cli_url" ||
			{ echo "DB2_CLIDRIVER: could not fetch $cli_url" >&2; exit 1; }
		got=$(sha256 "$cli_tgz.part" | awk '{print $1}')
		if [ "$got" != "$cli_sha" ]; then
			rm -f "$cli_tgz.part"
			echo "DB2_CLIDRIVER: $cli_url has sha256 $got, not $cli_sha; nothing kept" >&2
			exit 1
		fi
		mv "$cli_tgz.part" "$cli_tgz"
	fi
	gzip -t "$cli_tgz" || { echo "DB2_CLIDRIVER: $cli_tgz is not a complete archive" >&2; exit 1; }
	db2_ld="$(stamp_for artio-ingest)"
	db2_cgo_ld="-L/opt/clidriver/lib -Wl,-rpath,/opt/xogta/db2/clidriver/lib"
	if [ "$(uname -s)/$(uname -m)" = Linux/x86_64 ] && command -v cc >/dev/null 2>&1; then
		rm -rf "$work/db2cli"; mkdir -p "$work/db2cli"
		tar -xzf "$cli_tgz" -C "$work/db2cli"
		( cd "$here/artio-extract" && CGO_ENABLED=1 CGO_CFLAGS="-I$work/db2cli/clidriver/include" \
			CGO_LDFLAGS="-L$work/db2cli/clidriver/lib -Wl,-rpath,/opt/xogta/db2/clidriver/lib" \
			go build -tags db2sql -trimpath -buildvcs=false -ldflags "$db2_ld" -o "$1" ./cmd/artio-extract )
	else
		command -v docker >/dev/null 2>&1 ||
			{ echo "NO_DOCKER: the Db2 build needs cgo on linux/amd64; run this on such a machine, or install Docker" >&2; exit 1; }
		rm -rf "$work/db2src"; mkdir -p "$work/db2src"
		cp "$cli_tgz" "$work/db2src/clidriver.tar.gz"
		( cd "$here/artio-extract" && go mod vendor -o "$work/db2src/vendor" )
		# shellcheck disable=SC2086 # $tarflags is empty or the fixed '--no-xattrs --no-mac-metadata' set above; one flag per word
		tar $tarflags -cf - -C "$here" artio-extract -C "$work/db2src" clidriver.tar.gz vendor |
			docker run -i --rm --platform linux/amd64 --network none \
				-v artio-estate-db2-gocache:/root/.cache \
				-e GOTOOLCHAIN=local -e GOFLAGS="-buildvcs=false -mod=vendor" \
				-e DB2_LD="$db2_ld" -e DB2_CGO_LD="$db2_cgo_ld" \
				"${ARTIO_DB2_BUILD_IMAGE:-golang:1.26-bookworm}" sh -c '
				set -e
				mkdir -p /src /out && cd /src
				tar --warning=no-unknown-keyword -xf -
				tar -xzf clidriver.tar.gz -C /opt
				mv vendor artio-extract/vendor
				cd artio-extract
				CGO_ENABLED=1 CGO_CFLAGS=-I/opt/clidriver/include CGO_LDFLAGS="$DB2_CGO_LD" \
					go build -tags db2sql -trimpath -ldflags "$DB2_LD" -o /out/artio-extract-db2 ./cmd/artio-extract >&2
				tar -C /out -cf - artio-extract-db2' | tar -C "$(dirname "$1")" -xf -
	fi
	[ -s "$1" ] || { echo "DB2_BUILD: artio-extract-db2 was not built" >&2; exit 1; }
}

echo "estate release $version -> $out/$version"
for target in $targets; do
	os=${target%/*}
	arch=${target#*/}
	for role in $roles; do
		case $role in
			keyring ) tools=$keyring_tools ;;
			custody ) tools=$custody_tools ;;
			source )  tools=$source_tools ;;
			orchestra | agent ) tools="" ;;   # images, which artio-orchestra publishes
			standby ) tools=$standby_tools ;; # beside the distribution's postgres
			target )  tools=$target_tools ;;
			* ) echo "UNKNOWN_ROLE: $role" >&2; exit 1 ;;
		esac

		name="xogta-$role-$version-$os-$arch"
		root="$work/$name"
		mkdir -p "$root/bin"

		[ -n "$tools" ] && echo "$tools" | while IFS=: read -r dir pkg tool; do
			printf '  %-14s %-8s %s\n' "$target" "$role" "$tool"
			# artio-etl stamps a different symbol; -X on a symbol a binary does
			# not have is ignored, so one flag set covers every tool.
			( cd "$estate/$dir" && CGO_ENABLED=0 GOOS=$os GOARCH=$arch \
				go build -trimpath -buildvcs=false \
				-ldflags "$(stamp_for "${dir%%/*}") -X github.com/xogtatech/artio-etl/internal/version.Version=$(version_of "${dir%%/*}")" \
				-o "$root/bin/$tool" "$pkg" )
		done

		# The benchmark generator travels with the source role. It is a single
		# stdlib program under docs/measurements with no module of its own, so
		# it is built in a throwaway one rather than given a go.mod that would
		# make it look like a shipped tool.
		if [ "$role" = source ]; then
			gen="$here/docs/measurements/100m-ebcdic/harness"
			genmod="$work/genmod"
			rm -rf "$genmod"; mkdir -p "$genmod"
			cp "$gen/gen.go" "$genmod/"
			( cd "$genmod" && go mod init xogtagen >/dev/null 2>&1 &&
				CGO_ENABLED=0 GOOS=$os GOARCH=$arch go build -trimpath -o "$root/bin/xogta-gen" . )
			printf '  %-14s %-8s %s\n' "$target" "$role" "xogta-gen"
			if [ "${ARTIO_WITH_DB2:-0}" = 1 ]; then
				build_db2_extract "$root/bin/artio-extract-db2" "$os" "$arch"
				printf '  %-14s %-8s %s\n' "$target" "$role" "artio-extract-db2 (db2sql, IBM CLI driver not included)"
			fi
		fi

		# -trimpath should leave no trace of the build machine. Checked rather
		# than trusted: a leaked path tells whoever holds the archive where the
		# source lives and whose machine built it.
		for f in "$root"/bin/*; do
			[ -f "$f" ] || continue    # a role may ship charts and no binaries
			if grep -q -F "$estate" "$f"; then
				echo "PATH_LEAK: $f contains $estate" >&2
				exit 1
			fi
		done

		# The role's own files: the systemd units, the tuned postgresql.conf
		# fragments, and the setup script estate-install.sh runs. They travel
		# in the archive so an installed host holds everything it needs to be
		# rebuilt, and so a fix to a unit file is a release rather than an ssh
		# session.
		if [ -d "$here/release/estate/roles/$role" ]; then
			cp -R "$here/release/estate/roles/$role" "$root/role"
		else
			echo "MISSING_ROLE_FILES: release/estate/roles/$role" >&2
			exit 1
		fi
		cp "$here/release/estate/lib.sh" "$root/role/lib.sh"

		# The source role carries the copybook its generator writes against, so
		# a benchmark on a fresh host needs nothing copied by hand.
		if [ "$role" = source ]; then
			cp "$here/docs/measurements/100m-ebcdic/harness/cust100.cpy" "$root/role/cust100.cpy"
			# The production environment every binary archive ships
			# (release/package.sh): run.sh loads it for every job.
			mkdir -p "$root/etc"
			cp "$here/release/etc/artio-production.env" "$root/etc/artio-production.env"
			# The reveal job runs on a source host as well as the target (estate.sh
			# reveal): the same script, reading a copy of the target's catalog.
			cp "$here/release/estate/roles/target/reveal.sh" "$root/role/reveal.sh"
			[ "${BUNDLE_KAFKA:-}" = "" ] || [ "${BUNDLE_KAFKA:-}" = 0 ] || bundle_kafka "$root/role"
		fi
		if [ "$role" = orchestra ] || [ "$role" = agent ]; then
			[ -d "$estate/artio-orchestra/deploy/helm/master" ] ||
				{ echo "MISSING_SIBLING: $estate/artio-orchestra (needed for the $role role)" >&2; exit 1; }
			# The image the master chart or the Agent runs is the one this artio-orchestra
			# checkout was released as. The chart's own default tag is a
			# placeholder no registry holds, so the role used to deploy an
			# image that could never be pulled. A tagged checkout names its
			# release; anything else must say which image it means.
			# In a platform release the image is the release's own, promoted
			# to artio-orchestra's full version, and the charts' appVersion
			# says so.
			orch_tag=${XOGTA_ORCHESTRA_IMAGE_TAG:-}
			case " ${XOGTA_COMPONENT_VERSIONS:-} " in
				*" artio-orchestra="* ) orch_tag=${orch_tag:-$(version_of artio-orchestra)} ;;
			esac
			orch_tag=${orch_tag:-$(cd "$estate/artio-orchestra" && git describe --tags --exact-match --match 'v[0-9]*' HEAD 2>/dev/null || true)}
			orch_tag=${orch_tag#v}
			if [ -z "$orch_tag" ]; then
				echo "ORCHESTRA_UNTAGGED: $estate/artio-orchestra is not at a release tag; check one out or set XOGTA_ORCHESTRA_IMAGE_TAG." >&2
				exit 1
			fi
			printf '%s\n' "$orch_tag" >"$root/role/orchestra-image-tag"
		fi
		# The artio-orchestra role carries the charts rather than binaries: the control
		# plane is deployed, not installed.
		if [ "$role" = orchestra ]; then
			mkdir -p "$root/role/charts"
			# What an Agent's role may do on the bus is artio-orchestra's to say.
			cp "$estate/artio-orchestra/deploy/postgres/bus-agent-grants.sql" "$root/role/"
			# master and its bus only. The Agents run on the source hosts, not in
			# this cluster, from the agent role rather than its chart.
			for chart in master postgres; do
				[ -d "$estate/artio-orchestra/deploy/helm/$chart" ] &&
					cp -R "$estate/artio-orchestra/deploy/helm/$chart" "$root/role/charts/$chart"
			done
			# shellcheck disable=SC2043 # one chart today; the loop is where another chart would be added
			for chart in "$root"/role/charts/master; do
				sed "s/^appVersion:.*/appVersion: \"$orch_tag\"/" "$chart/Chart.yaml" >"$chart/Chart.yaml.new" &&
					mv "$chart/Chart.yaml.new" "$chart/Chart.yaml"
			done
			# The master chart declares Airflow as a dependency, and helm refuses
			# a chart whose declared dependency is missing from charts/ even when
			# its condition turns it off. Fetched here, pinned by Chart.lock, so
			# the host installs from the archive and needs no chart repository.
			command -v helm >/dev/null 2>&1 ||
				{ echo "NO_HELM: the orchestra role vendors the master chart's dependencies; install helm." >&2; exit 1; }
			helm dependency build "$root/role/charts/master" >/dev/null ||
				{ echo "CHART_DEPS: helm dependency build failed for the master chart" >&2; exit 1; }
			# The charts are artio-orchestra's work, so its notices travel too.
			copy_notices "artio-orchestra/deploy/helm/master:-:-
artio-orchestra/deploy/helm/postgres:-:-" "$root"
		fi
		# The resolved module inventory, per binary (`go version -m`), and the
		# archive's own sums over bin/* and it; published beside the archive
		# too, so what a role ships can be read without unpacking it.
		sh "$here/release/buildinfo.sh" "$root"
		cp "$root/BUILDINFO.txt" "$stage/$name.BUILDINFO.txt"

		cp "$here/LICENSE" "$root/LICENSE"
		[ -n "$tools" ] && copy_notices "$tools" "$root"
		printf '%s\n' "$version" >"$root/VERSION"

		( cd "$work" && tar $tarflags -cf - "$name" | gzip -9 >"$stage/$name.tar.gz" )
		rm -rf "$root"
	done
done

# What an approver signs with, on their own machine and no server.
case " $roles " in *" custody "* )
	for target in ${XOGTA_APPROVER_TARGETS:-linux/amd64 linux/arm64 darwin/amd64 darwin/arm64}; do
		os=${target%/*} arch=${target#*/}
		name="xogta-approver-$version-$os-$arch"
		root="$work/$name"
		mkdir -p "$root"
		printf '  %-14s %-8s %s\n' "$target" approver tok-keys
		( cd "$estate/artio-custody/keycustody" && CGO_ENABLED=0 GOOS=$os GOARCH=$arch \
			go build -trimpath -buildvcs=false -ldflags "$(stamp_for artio-custody)" -o "$root/tok-keys" ./cmd/tok-keys )
		! grep -q -F "$estate" "$root/tok-keys" || { echo "PATH_LEAK: $name contains $estate" >&2; exit 1; }
		cp "$here/LICENSE" "$root/LICENSE"
		copy_notices "artio-custody/keycustody:./cmd/tok-keys:tok-keys" "$root"
		printf '%s\n' "$version" >"$root/VERSION"
		( cd "$work" && tar $tarflags -cf - "$name" | gzip -9 >"$stage/$name.tar.gz" )
		rm -rf "${root:?}"
	done ;;
esac

# Nothing from the Kerberos test cluster (tests/kerberos-cdp) is released.
sh "$here/ci/no-test-jars.sh" "$stage"/*.tar.gz

( cd "$stage" && sha256 *.tar.gz *.BUILDINFO.txt >SHA256SUMS )

mv "$stage" "$out/$version"
cp "$here/release/estate/install.sh" "$out/install.sh"
if [ "${XOGTA_SET_LATEST:-yes}" = yes ]; then
	printf '%s\n' "$version" >"$out/latest.txt"
fi

echo "published tree:"
( cd "$out" && find . -type f | sort | sed 's/^\./  /' )
cat "$out/$version/SHA256SUMS"
