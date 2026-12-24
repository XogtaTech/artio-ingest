#!/bin/sh
# What run.sh runs in the client container: artio-ship against the server, one
# case at a time, each read back with rclone under its own configuration.
#
#   client.sh first     the transfers, the repeats, the corruption
#   client.sh writeonly a credential that may only write
#   client.sh outage    one transfer started while the server is down
#   client.sh atrest    after run.sh changed a delivered object on the server
set -eu

T=/t
SECRET=$(cat $T/secret)
export RCLONE_CONFIG=/tmp/rclone.conf SSL_CERT_FILE=$T/ca.pem
OUT=/tmp/out
mkdir -p "$OUT"

fail() { echo "FAIL $*" >&2; exit 1; }

# creds <file> <key-id field> <secret field>
creds() { (umask 077 && printf '{"%s":"artio","%s":"%s"}' "$2" "$3" "$SECRET" >"$1"); }

# ship <job> <flags...>: exit code in $rc, its log in $OUT/<job>.log
ship() {
	job=$1; shift
	rc=0
	$T/artio-ship --job-id "$job" --log-dir "$OUT" --retry-delay-sec 1 "$@" >"$OUT/$job.log" 2>&1 || rc=$?
}

field() { sed -n "s/^  \"$2\": \"\{0,1\}\([^\",]*\).*/\1/p" "$OUT/manifest_$1.json"; }

# verify <job> <bucket prefix>: the job finished, and what the server holds is what the manifest
# says, file by file, and the trigger object is that manifest and names its hash.
verify() {
	grep -q 'Done\.' "$OUT/$1.log" || fail "$1: $(cat "$OUT/$1.log")"
	rm -rf /tmp/back && mkdir /tmp/back
	rclone copy --ignore-checksum "v:landing/$2" /tmp/back # the check here is the manifest's
	sed -n 's/^ *"path": "\(.*\)",$/P\1/p; s/^ *"sha256": "\(.*\)",$/S\1/p' "$OUT/manifest_$1.json" |
		awk '/^P/ {p=substr($0,2)} /^S/ {print substr($0,2) "  " p}' >/tmp/sums
	n=$(wc -l </tmp/sums)
	[ "$n" -eq "$(find /tmp/back -type f | wc -l)" ] || fail "$1: $n files in the manifest, others on the server"
	(cd /tmp/back && sha256sum -c /tmp/sums >/tmp/check 2>&1) || return 1
	rclone cat "v:landing/_manifests/manifest_$1.json" | cmp -s - "$OUT/manifest_$1.json" || fail "$1: the trigger is not the manifest"
	rclone lsjson -M "v:landing/_manifests/manifest_$1.json" | grep -q "\"manifest_sha256\":\"$(field "$1" manifest_sha256)\"" ||
		fail "$1: the trigger does not carry manifest_sha256"
	[ "$(field "$1" status) $(field "$1" trigger_ready)" = "SUCCESS true" ] || fail "$1: status"
}
# outcomes <job> <sent|skipped>: how many files the manifest says that of
outcomes() { grep -c "\"outcome\": \"$2\"" "$OUT/manifest_$1.json" || true; }
no_trigger() {
	if rclone lsf v:landing/_manifests | grep -q "manifest_$1.json"; then fail "$1: a trigger was sent"; fi
}

if [ "$1" = outage ]; then
	creds /tmp/s3.json s3_access_key_id s3_secret_access_key
	export CLOUDCOPY_AUTH_FILE=/tmp/s3.json
	for b in native rclone; do
		ship "outage-$b" --provider s3compat --endpoint https://s3.test --bucket landing \
			--backend "$b" --source /tmp/src --dest-path "outage/$b" --max-retries 6 &
	done
	wait
	for b in native rclone; do
		verify "outage-$b" "outage/$b" || fail "outage-$b: $(cat /tmp/check)"
		# The server is started four seconds in; rclone waits that out itself.
		[ "$(field "outage-$b" elapsed_seconds)" -ge 2 ] || fail "outage-$b: the server was not down"
		echo "ok   $b: server down when it started: whole, on attempt $(grep -c 'Transfer attempt' "$OUT/outage-$b.log")"
	done
	exit 0
fi

if [ "$1" = writeonly ]; then
	(umask 077 && printf '{"s3_access_key_id":"writer","s3_secret_access_key":"%s"}' "$SECRET" >/tmp/writer.json)
	export CLOUDCOPY_AUTH_FILE=/tmp/writer.json
	$T/policy https://s3.test landing $T/secret
	S3="--provider s3compat --endpoint https://s3.test --bucket landing"
	for b in native rclone; do
		# An object there already, which the writer cannot see.
		rclone copyto /tmp/src/notes.tmp "v:landing/writer/$b/small.csv"
		rm -rf /tmp/gone && cp -a /tmp/src /tmp/gone
		# shellcheck disable=SC2086 # S3 is three flags
		ship "writer-$b" $S3 --backend "$b" --source /tmp/gone --dest-path "writer/$b" --delete-on-success
		verify "writer-$b" "writer/$b" || fail "writer-$b: $(cat /tmp/check)"
		[ "$(outcomes "writer-$b" sent) $(grep -c 'destination cannot be read' "$OUT/writer-$b.log")" = "7 1" ] ||
			fail "writer-$b: $(cat "$OUT/writer-$b.log")"
		[ ! -e /tmp/gone ] || fail "writer-$b left what it sent"
		echo "ok   $b: a write-only credential: 7 sent, one warning, the source deleted"
		# shellcheck disable=SC2086
		ship "writer-true-$b" $S3 --backend "$b" --source /tmp/src --dest-path "writer/$b" --overwrite true
		verify "writer-true-$b" "writer/$b" || fail "writer-true-$b"
		for mode in false ifSourceNewer; do
			# shellcheck disable=SC2086
			ship "writer-$mode-$b" $S3 --backend "$b" --source /tmp/src --dest-path "writer/$b" --overwrite $mode --delete-on-success
			[ "$rc $(grep -c 'Transfer attempt' "$OUT/writer-$mode-$b.log")" = "3 1" ] || fail "writer-$mode-$b: exit $rc: $(cat "$OUT/writer-$mode-$b.log")"
			[ -f /tmp/src/small.csv ] || fail "writer-$mode-$b deleted the source"
			no_trigger "writer-$mode-$b"
		done
		echo "ok   $b: write-only, --overwrite true: sent; false or ifSourceNewer: refused, not retried"
	done
	exit 0
fi

if [ "$1" = atrest ]; then
	export CLOUDCOPY_AUTH_FILE=/tmp/s3compat.json
	for b in native rclone; do
		if verify "again-$b" "s3compat-access_key-$b"; then fail "$b: a changed object went unseen"; fi
		grep -q '^small.csv: FAILED' /tmp/check || fail "$b: $(cat /tmp/check)"
		echo "ok   $b: an object changed on the server: the manifest's SHA-256 shows which"
		# All but that one are the source's bytes, so all but that one may go.
		rm -rf /tmp/gone && cp -a /tmp/src /tmp/gone
		ship "delete-$b" --provider s3compat --endpoint https://s3.test --bucket landing --backend "$b" \
			--source /tmp/gone --dest-path "s3compat-access_key-$b" --delete-on-success
		[ "$(cd /tmp/gone && find . -type f)" = ./small.csv ] || fail "delete-$b left: $(cd /tmp/gone && find . -type f)"
		[ "$(outcomes "delete-$b" skipped) $(grep -c '"verified": true' "$OUT/manifest_delete-$b.json")" = "7 6" ] ||
			fail "delete-$b: $(cat "$OUT/manifest_delete-$b.json")"
		echo "ok   $b: delete, all 7 there already: 6 read back and deleted, the changed one kept"

		ship "repair-$b" --provider s3compat --endpoint https://s3.test --bucket landing --backend "$b" \
			--source /tmp/src --dest-path "s3compat-access_key-$b" --overwrite true
		verify "repair-$b" "s3compat-access_key-$b" || fail "repair-$b: $(cat /tmp/check)"
		[ "$(outcomes "repair-$b" sent)" -eq 7 ] || fail "repair-$b: $(outcomes "repair-$b" sent) sent"
		echo "ok   $b: --overwrite true: all 7 sent, the changed object replaced"
	done
	exit 0
fi

cat >"$RCLONE_CONFIG" <<EOF
[v]
type = s3
provider = Other
access_key_id = artio
secret_access_key = $SECRET
endpoint = https://s3.test
force_path_style = true
EOF
rclone mkdir v:landing

# Seven files: one of three parts and one of exactly a part, a small one, an empty
# one, a nested one, and names S3 has to encode.
mkdir -p "/tmp/src/day=2026-12-24/région"
cd /tmp/src
dd if=/dev/urandom of=part-00000.parquet bs=1M count=21 2>/dev/null
dd if=/dev/urandom of=part-00001.parquet bs=1M count=8 2>/dev/null
echo 'intact' >small.csv
: >empty.csv
echo nested >"day=2026-12-24/part-00002.parquet"
echo accent >"day=2026-12-24/région/é à+b.csv"
echo scratch >notes.tmp
cd /

for b in native rclone; do
	for case in s3compat/access_key aws/access_key aws/iam_role gcs/hmac; do
		prov=${case%/*} auth=${case#*/}
		job="$prov-$auth-$b"
		set -- --provider "$prov" --auth-method "$auth" --bucket landing --backend "$b" \
			--source /tmp/src --dest-path "/$job"
		unset CLOUDCOPY_AUTH_FILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
		export CLOUDCOPY_AUTH_FILE="/tmp/$prov.json"
		case $case in
		s3compat/*) creds /tmp/s3compat.json s3_access_key_id s3_secret_access_key
			set -- "$@" --endpoint https://s3.test ;;
		aws/access_key) creds /tmp/aws.json aws_access_key_id aws_secret_access_key
			set -- "$@" --region us-east-1 ;;
		aws/iam_role) unset CLOUDCOPY_AUTH_FILE # the ambient chain, here from the environment
			export AWS_ACCESS_KEY_ID=artio AWS_SECRET_ACCESS_KEY="$SECRET"
			set -- "$@" --region us-east-1 --bypass-vault --allow-env-secrets ;;
		gcs/*) creds /tmp/gcs.json gcs_access_key_id gcs_secret_access_key ;;
		esac
		ship "$job" "$@"
		[ "$rc" -eq 0 ] || { cat "$OUT/$job.log"; fail "$job: exit $rc"; }
		verify "$job" "$job" || fail "$job: $(cat /tmp/check)"
		[ "$(field "$job" files_transferred) $(field "$job" bytes_transferred)" = "7 $(find /tmp/src -type f -exec cat {} + | wc -c)" ] ||
			fail "$job: counts $(field "$job" files_transferred) $(field "$job" bytes_transferred)"
		echo "ok   $b: provider $prov ($auth): 7 files, every SHA-256 read back, trigger last"
	done
done
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
export CLOUDCOPY_AUTH_FILE=/tmp/s3compat.json
S3="--provider s3compat --endpoint https://s3.test --bucket landing"

for b in native rclone; do
	# shellcheck disable=SC2086 # S3 is three flags
	ship "again-$b" $S3 --backend "$b" --source /tmp/src --dest-path "s3compat-access_key-$b"
	verify "again-$b" "s3compat-access_key-$b" || fail "again-$b"
	[ "$(field "again-$b" files_transferred) $(outcomes "again-$b" skipped)" = "0 7" ] || fail "again-$b: $(cat "$OUT/manifest_again-$b.json")"
	echo "ok   $b: the same transfer again: none sent, 7 skipped, and the manifest says so"

	# The other backend's uploads carry the same time, so it skips them too.
	other=rclone; [ $b = native ] || other=native
	# shellcheck disable=SC2086
	ship "cross-$b" $S3 --backend "$b" --source /tmp/src --dest-path "s3compat-access_key-$other"
	[ "$(outcomes "cross-$b" skipped)" -eq 7 ] || fail "cross-$b: $(cat "$OUT/cross-$b.log")"
	echo "ok   $b: over what $other sent: 7 skipped"

	rm -rf /tmp/edit && mkdir /tmp/edit && echo one >/tmp/edit/a.csv && echo two >/tmp/edit/b.csv
	# shellcheck disable=SC2086
	ship "edit1-$b" $S3 --backend "$b" --source /tmp/edit --dest-path "edit/$b"
	echo newer >/tmp/edit/b.csv && echo three >/tmp/edit/c.csv
	# shellcheck disable=SC2086
	ship "edit2-$b" $S3 --backend "$b" --source /tmp/edit --dest-path "edit/$b" --overwrite false
	[ "$(outcomes "edit2-$b" sent) $(rclone cat "v:landing/edit/$b/b.csv")" = "1 two" ] || fail "edit2-$b: $(cat "$OUT/edit2-$b.log")"
	echo "ok   $b: --overwrite false: the new file sent, the edited one left"
	# shellcheck disable=SC2086
	ship "edit3-$b" $S3 --backend "$b" --source /tmp/edit --dest-path "edit/$b" --overwrite ifSourceNewer
	verify "edit3-$b" "edit/$b" || fail "edit3-$b: $(cat /tmp/check)"
	[ "$(outcomes "edit3-$b" sent)" -eq 1 ] || fail "edit3-$b"
	echo "ok   $b: --overwrite ifSourceNewer: only the edited file sent"
	# shellcheck disable=SC2086
	ship "prompt-$b" $S3 --backend "$b" --source /tmp/edit --dest-path "edit/$b" --overwrite prompt
	[ "$rc" -eq 1 ] || fail "prompt-$b: exit $rc, want 1"
	echo "ok   $b: --overwrite prompt: refused at start-up"

	# shellcheck disable=SC2086
	ship "some-$b" $S3 --backend "$b" --source /tmp/src --dest-path "some/$b" \
		--include-pattern '*.csv;*.parquet' --exclude-pattern 'part-00001*' --max-retries 0
	verify "some-$b" "some/$b" || fail "some-$b"
	[ "$(wc -l </tmp/sums)" -eq 5 ] || fail "some-$b: $(cat /tmp/sums)"
	echo "ok   $b: include and exclude patterns: 5 files sent, the same 5 in the manifest"

	# shellcheck disable=SC2086
	ship "dry-$b" $S3 --backend "$b" --source /tmp/src --dest-path "dry/$b" --dry-run --delete-on-success
	[ "$(field "dry-$b" status)" = DRY_RUN ] || fail "dry-$b: status"
	[ -f /tmp/src/small.csv ] || fail "dry-$b deleted the source"
	[ -z "$(rclone lsf "v:landing/dry/$b" 2>/dev/null)" ] || fail "dry-$b sent something"
	no_trigger "dry-$b"
	echo "ok   $b: dry run: nothing sent, no trigger, the source kept"

	# One byte changed on the way: the server is offered a body that does not
	# match its checksum.
	$T/corrupt :8443 s3.test:443 $T/s3.pem $T/s3.key $T/ca.pem 2>/dev/null &
	proxy=$!
	sleep 1
	mkdir -p /tmp/one && cp /tmp/src/small.csv /tmp/one/
	ship "corrupt-$b" --provider s3compat --endpoint https://bad.s3.test:8443 --bucket landing \
		--backend "$b" --source /tmp/one --dest-path "corrupt/$b" --max-retries 0
	kill $proxy
	[ "$rc" -eq 3 ] || { cat "$OUT/corrupt-$b.log"; fail "corrupt-$b: exit $rc, want 3"; }
	[ "$(field "corrupt-$b" status)" = FAILED ] || fail "corrupt-$b: status"
	no_trigger "corrupt-$b"
	echo "ok   $b: a byte changed on the way: refused, exit 3, no trigger"

	(umask 077 && echo '{"s3_access_key_id":"artio","s3_secret_access_key":"wrong"}' >/tmp/wrong.json)
	# shellcheck disable=SC2086
	CLOUDCOPY_AUTH_FILE=/tmp/wrong.json ship "denied-$b" $S3 --backend "$b" --source /tmp/one --dest-path "denied/$b" --max-retries 0
	[ "$rc" -eq 3 ] || fail "denied-$b: exit $rc, want 3"
	grep 'ERROR' "$OUT/denied-$b.log" | grep -qi 'signature\|denied\|403' || fail "denied-$b: $(cat "$OUT/denied-$b.log")"
	no_trigger "denied-$b"
	echo "ok   $b: a wrong secret: exit 3, the server's reason in the log"
done
if grep -rlF "$SECRET" "$OUT"; then fail "a log or manifest holds the secret"; fi
echo "ok   the secret is in no log and no manifest"
