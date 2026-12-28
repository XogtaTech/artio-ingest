#!/bin/sh
# The inside of key-custody-host-test.sh and key-custody-failed-move-test.sh: a host with a
# keyring and a custody on files, the real key-custody.sh and lib.sh in /src, and stand-ins
# for what they call. The vaults' programs are one, which keeps key sets on disk as the real
# ones do and "wraps" by writing the key down. What it answers is in /f:
#
#   down-<kms>           that KMS answers nobody
#   may-not-wrap-<kms>   nor wraps for the custodian
#   comes-up             yes, or the only KMS that the services come up on
#   kv/<key>.<n>         custody's keys in the KV
#   needed               keys that rows need
#   restarts             the log of them
# shellcheck disable=SC2016,SC2034 # what is written here expands where it runs; its functions are for the two
S=/usr/local/bin
mkdir -p /f/kv /etc/systemd/system /etc/xogta/keyring /etc/xogta/custody /run/xogta
for r in keyring custody; do
	mkdir -p /opt/xogta/$r/current/bin /opt/xogta/$r/current/role
	cp /src/lib.sh "/src/$r/key-custody.sh" /opt/xogta/$r/current/role/
done
useradd -r keyvault; useradd -r tok
echo 'THIS_BIND_IP=127.0.0.1' >/etc/xogta/estate.conf
cat >$S/systemctl <<'X'
#!/bin/sh
case "$*" in
	restart* ) echo "$*" >>/f/restarts; /f/starts >/f/ready ;;
	*NRestarts* ) if curl | grep -q 200; then echo 0; else echo 9; fi ;;
	*ExecMainStart* ) echo x ;;
esac
X
printf '#!/bin/sh\ncase $* in */metrics* ) [ ! -e /f/no-metrics ] || exit 7 ;; esac\ncat /f/ready\n' >$S/curl
# What a start comes to: ready on files, or on a KMS that lets the vault up and answers.
cat >/f/starts <<'X'
#!/bin/sh
for v in keyring custody; do
	[ -e /etc/xogta/$v-kms.env ] || continue
	on=$(cat /etc/xogta/$v/kms/active/current/identity/name)
	case $(cat /f/comes-up) in yes | "$on" ) [ ! -e "/f/down-$on" ] || { echo 000; exit; } ;; * ) echo 000; exit ;; esac
done
echo 200
X
cat >$S/psql <<'X'
#!/bin/sh
case " $* " in *" -c "* | *"qtAc "* | *"c SELECT"* ) in="" ;; * ) in=$(cat) ;; esac
case "$in $*" in
	*"FROM key_version"* ) cat /f/dek-in-use 2>/dev/null || echo 0 ;;
	*pg_stat_replication* ) echo "standby1: streaming, sync IN SYNC" ;;
	*vault_id* ) echo 11111111-1111-1111-1111-111111111111 ;;
	* ) printf '%s\n' "$in" >>/f/sql ;;
esac
X
printf '#!/bin/sh\nexec psql\n' >$S/su
cat >$S/journalctl <<'X'
#!/bin/sh
case "$*" in
	*keyringd* ) [ ! -e /f/unchecked ] || echo '{"level":"WARN","msg":"kek check: NOT CHECKED, whether a row is under a KEK that is not here could not be read in time","service":"keyvault","kind":"restricted"}'
		[ ! -e /f/missing ] || echo '{"level":"ERROR","msg":"kek check: MISSING, rows are recorded under a KEK that this vault was not given: x","service":"keyvault","kind":"restricted","version":1,"rows":13}'
		echo '{"level":"INFO","msg":"kek check: opens rows recorded under this version","kind":"operational","version":3,"rows_tried":5,"rows_opened":5}' ;;
	*vaultsvc* ) echo '{"msg":"key check: opens rows recorded under this version","kind":"dek","version":1,"rows_tried":5,"rows_opened":5}' ;;
	* ) echo '{"msg":"key check: k_index","kind":"k_index","version":1,"index":"pan_index","result":"matches"}' ;;
esac
X
# Who runs what is seen on real hosts (key-custody-estate.sh). Here all of it is root.
printf '#!/bin/sh\nwhile [ "$1" != -- ]; do shift; done; shift\nexec "$@"\n' >$S/setpriv
# One that can be killed between two files.
cat >$S/shred <<'X'
#!/bin/sh
case $2 in *"$(cat /f/cut-at 2>/dev/null || echo none)" ) kill -9 $PPID; exit 1 ;; esac
rm "$2"
X
cat >$S/vault <<'X'
#!/bin/sh
for a in "$@"; do last=$a; done
key=${last##*/}
case "$*" in
	*"metadata get"* )
		[ -e "/f/kv-gone/$key" ] || ls /f/kv/"$key".* >/dev/null 2>&1 || { echo "No value found at $last" >&2; exit 2; }
		{ (cd /f/kv && ls | grep "^$key\.") | sed 's/.*\.\(.*\)/\1 false/'; cat "/f/kv-gone/$key" 2>/dev/null; } |
			jq -Rs --arg soft "$([ ! -e /f/kv-soft ] || echo 2026-01-01T00:00:00Z)" '{data: {versions: (split("\n") | map(select(. != "") | split(" ") | {(.[0]): {deletion_time: $soft, destroyed: (.[1] == "true")}}) | add)}}' ;;
	*"metadata put"* ) mkdir -p /f/kv-gone; touch "/f/kv-gone/$key" ;;
	*"kv destroy"* )
		for a in "$@"; do case $a in -versions=* ) for n in $(printf %s "${a#*=}" | tr , ' '); do rm "/f/kv/${key:?}.${n:?}"; echo "$n true" >>"/f/kv-gone/$key"; done ;; esac; done ;;
	*"kv put"* ) for a in "$@"; do case $a in secret/* ) key=${a##*/} ;; esac; done
		[ ! -e "/f/kv-gone/$key" ] || { echo "check-and-set parameter required for this call" >&2; exit 2; }
		echo new >"/f/kv/$key.1" ;;
	* ) [ -t 0 ] || cat >/dev/null 2>&1; echo t ;;
esac
X
cat >/f/program <<'X'
#!/bin/sh
die() { echo "{\"level\":\"ERROR\",\"msg\":\"failed\",\"error\":\"$*\"}" >&2; exit 1; }
P=artio-wrapped-key-v1.
lost="" base="" id="" cust="" pcust="" kind="" key="" prepared="" approval="" of=current from="" kv=1 set_=""
c=$1; case $c in key-set | set ) c=$2 ;; esac
[ "$c" != rotate ] || { echo "$*" >>/f/rotated; exit; }
while [ $# -gt 0 ]; do
	case $1 in
		-base ) base=$2 ;; -identity ) id=$2 ;; -custodian ) cust=$2 ;; -previous-custodian ) pcust=$2 ;; -kind ) kind=$2 ;; -key ) key=$2 ;;
		-prepared ) prepared=$2 ;; -approval ) approval=$2 ;; -previous ) of=previous ;; -from ) from="$from $2" ;; -kek-version ) kv=$2 ;;
		-key-set | -kek-set ) set_=$2 ;; -match-hex-keks ) c=match ;; -kms-lost ) lost=$2 ;; -approver ) [ -n "$2" ] || die no approver ;; -dsn-file ) [ -s "$2" ] || die no dsn ;;
	esac
	shift
done
who() { cat "$1/kms.env" "$1/dek/kms.env" 2>/dev/null | sed -n 's/^WHO=//p' | head -n 1; }
up() { u=$(who "$1"); [ -n "$u" ] || die "no identity in $1"; [ ! -e "/f/down-$u" ] || die "the KMS did not answer: $u"; }
wrap() { # wrap <dir> <custodian>: name:key lines
	up "$2"; [ ! -e "/f/may-not-wrap-$(who "$2")" ] || die "permission denied"
	while IFS=: read -r n k; do [ -z "$n" ] || echo "$P$k" >"$1/$n"; done
}
names() { ls "$1" | grep '\.[0-9]*$'; }
opens() { up "$1/identity"; for n in $(names "$1"); do grep -q "^$P" "$1/$n" || die "$n does not open"; done; }
keys() { for n in $(names "$1"); do echo "$n:$(sed "s/^$P//" "$1/$n")"; done; }
plain() {
	if [ -n "$from" ]; then for n in $from; do echo "$n:$(cat "/f/kv/$n")"; done; return; fi
	for k in KEK:operational KEK_RESTRICTED:restricted; do
		eval "f=\${ARTIO_KEYRING_${k%:*}_FILE:-} p=\${ARTIO_KEYRING_${k%:*}_PRIOR_FILE:-}"
		[ -z "$f" ] || echo "${k#*:}.$kv:$(cat "$f")"
		[ -z "$p" ] || { cat "$p"; echo; } | tr ',' '\n' | sed -n "s/^\([0-9]*\):/${k#*:}.\1:/p"
	done
}
# As the real one: root works in no key set that the service can change, but for what logs in.
theirs=$([ ! -d "$base" ] || find "$base" ! -user root ! -type l \( ! -path '*/identity/*' -o -name kms.env -o -type d \) | head -n 1)
[ -z "$theirs" ] || die "root does not work in a key directory that another account can change: $theirs"
d=$base/set-$$ now=$base/active/current was=$base/active/previous
new() { mkdir -p "$d/current"; echo x >"$d/current/set.json"; cp -R "$1" "$d/current/identity"; } # new <identity>
from() { mkdir "$d"; cp -R "$1" "$d/current"; } # from <set>
keep() { [ ! -d "$was" ] || cp -R "$was" "$d/previous"; }
case $c in
match )
	opens "$set_"
	[ "$(keys "$set_" | sort)" = "$(plain | sort)" ] || die "not the same keys as in the files"
	echo matched
	[ ! -e /f/missing ] || { echo "the KEKs that are here match, and one that rows need is not here" >&2; exit 3; } ;;
init )
	[ ! -e "$base/active" ] || die "there is a set"
	new "$id"; plain | wrap "$d/current" "$cust" || exit 1
	opens "$d/current"; echo "$d" ;;
switch )
	[ -e "$base/forgotten" ] || die "the keys may still be in the files"
	[ ! -d "$was" ] || die "a third one is refused"
	[ "$(cat "$approval")" = "signed by $(who "$now/identity")" ] || die "the approval is not good"
	opens "$now"; new "$id"; keys "$now" | wrap "$d/current" "$cust" || exit 1
	opens "$d/current"; cp -R "$now" "$d/previous"; echo "$d" ;;
back ) [ -d "$was" ] || die "there is no previous set"; opens "$was"; from "$was"; echo "$d" ;;
retire )
	[ "$(cat "$approval")" = "signed by $(who "$was/identity")" ] || die "the approval is not good"
	opens "$now"; from "$now"; echo "$d" ;;
request-switch | request-retire ) opens "$now"; echo "MOVE the vault" >&2; echo '{"request"}' ;;
identity )
	from "$now"; keep
	rm -r "${d:?}/${of:?}/identity"; cp -R "$id" "$d/$of/identity"
	opens "$d/$of"; echo "$d" ;;
add | rewrap | remove )
	opens "$now"; [ ! -d "$was" ] || (opens "$was") || die "no key can be rotated while the previous KMS is gone"
	from "$now"; keep
	case $c in
	add )
		n=$kind.$(($(names "$now" | sed -n "s/^$kind\.//p" | sort -n | tail -n 1) + 1))
		echo "$n:new-$n" | wrap "$d/current" "$cust" || exit 1
		[ ! -d "$was" ] || echo "$n:new-$n" | wrap "$d/previous" "$pcust" || exit 1 ;;
	remove )
		! grep -qx "$key" /f/needed 2>/dev/null || die "rows of the vault still need $key"
		rm "${d:?}/current/${key:?}"; [ ! -d "$was" ] || rm "${d:?}/previous/${key:?}" ;;
	esac
	echo "$d" ;;
activate ) ln -sfn "$(basename "$prepared")" "$base/active" ;;
tidy )
	# One that cannot be compared stays, and is said, unless a person says that its KMS is lost.
	for o in "${base:?}"/set-*; do
		n=$(basename "$o"); [ "$n" != "$(readlink "$base/active")" ] || continue
		if [ -e "$o/cannot-compare" ] && [ "$lost" != "$n" ]; then echo "{\"level\":\"WARN\",\"msg\":\"an earlier key set stays\",\"dir\":\"$n\",\"why\":\"its KMS did not answer\"}" >&2; else rm -r "${o:?}"; fi
	done ;;
check )
	echo check >>/f/asked
	opens "$now"; echo "current: vault-transit opens ${kind:-all}"
	if [ ! -d "$was" ]; then echo "previous: none"
	elif (opens "$was") 2>/dev/null; then echo "previous: opens the same keys"
	else echo "previous: WARNING, not retired and it does not open the vault's keys"; fi ;;
status ) echo "vault 1 on vault-transit"; [ ! -e /f/ca-ends ] || echo "current: WARNING, the last CA certificate ends" ;;
forgotten ) date >"$base/forgotten" ;;
* ) die "what is $c" ;;
esac
X
for p in keyring/current/bin/artio-keyringd custody/current/bin/tok-keys; do cp /f/program "/opt/xogta/$p"; done
printf '#!/bin/sh\nexec /f/program rotate "$@"\n' >/opt/xogta/custody/current/bin/tok-rotate
chmod +x /f/program /f/starts $S/* /opt/xogta/*/current/bin/*

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; sed 's/^/     /' /f/out | tail -n 8; fails=1; }
# lend <kms> [<approver>] [<previous kms>]: what estate.sh puts in the host's memory.
lend() {
	for l_v in keyring custody; do lend_to "$l_v" "$@"; done
}
lend_to() {
	L=/run/xogta/key-custody-$1; shift
	rm -rf "${L:?}"; mkdir -p "$L"; echo "0a1b test@here now" >"$L/owner"; mkdir -p $L/to/identity/k_index $L/to/identity/dek $L/to/custodian
	printf 'KMS=vault-transit\nNAME=%s\nKEY_OPERATIONAL=o\nKEY_RESTRICTED=r\nKEY_K_INDEX=i\nKEY_DEK=d\n' "$1" >$L/to/kms.conf
	echo "approver-of-$1" >$L/to/approver.pub
	for l in identity identity/k_index identity/dek custodian; do echo "WHO=$1" >$L/to/$l/kms.env; done
	echo "signed by ${2:-}" >$L/to/approval
	[ -z "${3:-}" ] || { mkdir -p $L/previous/custodian; echo "WHO=$3" >$L/previous/custodian/kms.env; }
}
run() { # run <vault> <command>...
	v=$1; shift; : >/f/restarts
	[ -d "/run/xogta/key-custody-$v" ] || { mkdir -p "/run/xogta/key-custody-$v"; echo "0a1b test@here now" >"/run/xogta/key-custody-$v/owner"; }
	printf 'role\nsecret\n' | KEY_CUSTODY_LOCK=${LOCK-0a1b} sh "/opt/xogta/$v/current/role/key-custody.sh" "$@" >/f/out 2>&1
}
on() { sh "/opt/xogta/$1/current/role/key-custody.sh" kms current; }
restarted() { [ -s /f/restarts ]; }
fresh() { # both vaults on files
	rm -rf /etc/xogta/keyring/kms /etc/xogta/custody/kms
	rm -f /etc/xogta/keyring-kms.env* /etc/xogta/custody-kms.env* /etc/xogta/key-custody-* /f/down-* /f/may-not-wrap-* /f/needed /f/dek-in-use /f/kv/*; rm -rf /f/kv-gone
	echo yes >/f/comes-up; echo 200 >/f/ready
	echo index1 >/f/kv/k_index.1; echo dek1 >/f/kv/dek.1
	K=/etc/xogta/keyring
	echo 333333aa >$K/kek; echo 444444aa >$K/kek-restricted; printf '1:111111aa,2:222222aa' >$K/kek-prior # no newline
	echo 'postgres://u:p@localhost:1/keyring?x' >$K/dsn
	printf "ARTIO_KEYRING_KEK_FILE='$K/kek'\nARTIO_KEYRING_KEK_RESTRICTED_FILE='$K/kek-restricted'\nARTIO_KEYRING_KEK_PRIOR_FILE='$K/kek-prior'\n" >/etc/xogta/keyring.env
	echo 'postgres://u:p@localhost:1/tokenization?x' >/etc/xogta/custody/vaultsvc-dsn
	echo s >/etc/xogta/custody/hmac-secret-id; echo s >/etc/xogta/custody/vaultsvc-secret-id
	printf "VAULT_ADDR='https://127.0.0.1:8200'\nVAULT_CACERT='/x'\nHMAC_RID='h'\nVAULT_RID='v'\n" >/etc/xogta/custody-runtime.env
	echo 'x -kek-version 3 $KEYRING_CUSTODY_ARGS' >/etc/systemd/system/xogta-artio-keyringd.service
	printf 'After=vault.service xogta-vault-unseal.service\nRequires=xogta-vault-unseal.service\nx -key-version 1 $HMAC_CUSTODY_ARGS\n' >/etc/systemd/system/xogta-tok-hmacsvc.service
	printf 'After=xogta-vault-unseal.service\nRequires=xogta-vault-unseal.service\nx $VAULT_CUSTODY_ARGS\n' >/etc/systemd/system/xogta-tok-vaultsvc.service
}
moved() { fresh; for v_ in "$@"; do lend one; run "$v_" move || { bad "moving $v_"; exit 1; }; done; }
forgotten() { moved "$@"; for v_ in "$@"; do run "$v_" digest; run "$v_" forget "$(cat /f/out)" || { bad "forgetting $v_"; exit 1; }; done; }
