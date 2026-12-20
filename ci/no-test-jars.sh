#!/bin/sh
# No release archive carries the Kerberos test cluster's libraries.
#
#   ci/no-test-jars.sh ARCHIVE...     each a .tar.gz, .tgz, .jar or .zip
#   ci/no-test-jars.sh --self-test    proves the check refuses and passes
#
# tests/kerberos-cdp builds a cluster at the Cloudera 7.3.1 SP3 floor (a
# KDC, a KMS, MiniDFS and Hive 3.1.3's metastore on an embedded database).
# Its libraries are there to emulate a customer's cluster, some at the
# floor's own old releases, and must never reach anything published.
# release/package.sh and release/estate/package-estate.sh run this on every
# archive they build, before its checksum is written; CI runs the self-test.
#
# Refused: a JAR of a library only the fixture uses (the embedded database,
# Bouncy Castle, MiniKdc, the minicluster, the KMS server, the standalone
# metastore, HCatalog, Mockito, the fixture's own modules); a Hadoop or Hive
# JAR at the release the fixture pins (its POM properties), or its
# libthrift or protobuf-java; and the classes of any of these, by package.
set -eu
# Patterns and archive entries are split on newlines and never globbed.
set -f
nl='
'
# nosemgrep: bash.lang.security.ifs-tampering.ifs-tampering -- CI check: IFS is set to newline on purpose so lists split only on newlines
IFS=$nl

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
fixture=$root/tests/kerberos-cdp

prop() { sed -n "s:.*<$1>\(.*\)</$1>.*:\1:p" "$2" | sed -n 1p; }

forbidden_jars() {
	hadoop=$(prop hadoop.version "$fixture/cluster/pom.xml")
	hive=$(prop hive.version "$fixture/hms/pom.xml")
	if [ -z "$hadoop" ] || [ -z "$hive" ]; then
		echo "no-test-jars: no hadoop.version or hive.version in $fixture" >&2
		exit 2
	fi
	cat <<EOF
derby-*.jar
derbyclient-*.jar
derbytools-*.jar
bcprov-*.jar
bcpkix-*.jar
mockito-*.jar
hadoop-minikdc-*.jar
hadoop-minicluster-*.jar
hadoop-kms-*.jar
hive-standalone-metastore-*.jar
hive-hcatalog-*.jar
kerberos-cdp-*.jar
hadoop-*-$hadoop.jar
hadoop-*-$hadoop-tests.jar
hive-*-$hive.jar
libthrift-0.9.3.jar
protobuf-java-2.5.0.jar
EOF
}

forbidden_classes='org/apache/derby/
org/bouncycastle/
org/apache/hadoop/minikdc/
org/apache/hadoop/hdfs/MiniDFSCluster
org/apache/hadoop/crypto/key/kms/server/
org/apache/hive/hcatalog/
org/apache/hadoop/hive/metastore/HiveMetaStore.class
org/mockito/
com/xogtatech/artio/kerberos/'

check() {
	archive=$1
	case $archive in
	*.tar.gz | *.tgz) entries=$(gzip -dc "$archive" | tar -tf -) ;;
	*.jar | *.zip) entries=$(unzip -Z1 "$archive") ;;
	*) echo "no-test-jars: $archive: not a .tar.gz, .tgz, .jar or .zip" >&2; return 2 ;;
	esac
	bad=0
	patterns=$(forbidden_jars)
	for entry in $entries; do
		case $entry in
		*.jar)
			base=${entry##*/}
			for p in $patterns; do
				# shellcheck disable=SC2254 # the pattern is the point
				case $base in $p)
					echo "no-test-jars: $archive: $entry is a test-cluster library ($p)" >&2
					bad=$((bad + 1)) ;;
				esac
			done ;;
		*.class)
			for c in $forbidden_classes; do
				case /$entry in */"$c"*)
					echo "no-test-jars: $archive: $entry is a test-cluster class ($c)" >&2
					bad=$((bad + 1)) ;;
				esac
			done ;;
		esac
	done
	[ "$bad" -eq 0 ]
}

self_test() {
	t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
	mkdir -p "$t/clean/artio-1.0.0/bin" "$t/clean/artio-1.0.0/lib"
	echo bin > "$t/clean/artio-1.0.0/bin/artio-run"
	echo jar > "$t/clean/artio-1.0.0/lib/kafka-clients-4.3.2.jar"
	echo jar > "$t/clean/artio-1.0.0/lib/hadoop-common-3.4.2.jar"
	(cd "$t/clean" && tar -cf - artio-1.0.0 | gzip > "$t/clean.tar.gz")
	check "$t/clean.tar.gz" || { echo "self-test: a clean archive was refused" >&2; exit 1; }
	n=0
	for lib in lib/derby-10.14.2.0.jar lib/bcprov-jdk18on-1.87.jar lib/hadoop-common-3.1.4.jar \
		lib/hive-standalone-metastore-3.1.3.jar lib/libthrift-0.9.3.jar \
		classes/org/apache/derby/jdbc/EmbeddedDriver.class classes/com/xogtatech/artio/kerberos/SecureCdpCluster.class; do
		n=$((n + 1))
		rm -rf "$t/dirty"; cp -R "$t/clean" "$t/dirty"
		mkdir -p "$t/dirty/artio-1.0.0/$(dirname "$lib")"; echo x > "$t/dirty/artio-1.0.0/$lib"
		(cd "$t/dirty" && tar -cf - artio-1.0.0 | gzip > "$t/dirty-$n.tar.gz")
		if check "$t/dirty-$n.tar.gz" 2>/dev/null; then
			echo "self-test: an archive with $lib passed" >&2; exit 1
		fi
	done
	for script in release/package.sh release/estate/package-estate.sh; do
		grep -F 'ci/no-test-jars.sh' "$root/$script" >/dev/null ||
			{ echo "self-test: $script does not run ci/no-test-jars.sh on what it builds" >&2; exit 1; }
	done
	echo "no-test-jars: self-test passed ($n refusals, one clean archive, both packagers call it)"
}

case ${1:-} in
--self-test) self_test ;;
"") echo "usage: ci/no-test-jars.sh ARCHIVE... | --self-test" >&2; exit 2 ;;
*)
	failed=0
	for a in "$@"; do check "$a" || failed=1; done
	[ "$failed" -eq 0 ] || { echo "no-test-jars: refused; the Kerberos test cluster's libraries are not released" >&2; exit 1; }
	;;
esac
