#!/bin/sh
# roles/*/key-custody.sh on a host: that no key's old copy is destroyed unless the set has
# every one, opens and is the same at that moment, and is kept somewhere else as well. The
# vault that runs opened them when it started and its journal says so throughout; that must
# not be enough. And what a copy, a check, a rotation and the services' logins do.
#
#   release/estate/test/key-custody-host-test.sh
#
# Needs Docker: the scripts own /etc/xogta. They and lib.sh are the real ones; the rest are
# stand-ins (key-custody-box.sh). What the vaults' programs prove is tested in artio-keyring
# and artio-custody, and with a real KMS in key-custody-estate.sh.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROLES=${ROLE_DIR:-$HERE/../roles} LIB=${ROLE_DIR:-$HERE/..}/lib.sh
box=$(docker run -d ubuntu:24.04 sleep 900)
trap 'docker rm -f -v "$box" >/dev/null' EXIT
docker exec "$box" mkdir -p /src/keyring /src/custody
for r in keyring custody; do docker cp -q "$ROLES/$r/key-custody.sh" "$box:/src/$r/"; done
docker cp -q "$LIB" "$box:/src/"
docker cp -q "$HERE/key-custody-box.sh" "$box:/src/box.sh"
docker exec "$box" sh -c '(apt-get update -q && apt-get install -yq --no-install-recommends openssl jq perl) >/dev/null 2>&1' || { echo "FAIL installing jq"; exit 1; }
docker exec -i "$box" sh -s <<'BOX'
set -u
. /src/box.sh
KS=/etc/xogta/keyring/kms/active/current CS=/etc/xogta/custody/kms/active/current
hex_left() { [ -s $K/kek ] && [ -s $K/kek-restricted ] && [ -s $K/kek-prior ]; }
refuses() { # refuses <what> <words> [<digest>]
	run keyring digest; d=${3:-$(cat /f/out)}
	if run keyring forget "$d"; then bad "$1: forgot"
	elif ! hex_left; then bad "$1: refused, and a hex KEK is gone"
	elif [ -e /etc/xogta/keyring/kms/forgotten ]; then bad "$1: refused, and recorded as done"
	elif ! grep -q -- "$2" /f/out; then bad "$1"
	else ok "$1"; fi
}
moved keyring
[ "$(ls $KS | grep -c '^operational')" = 3 ] && ok "every prior KEK is in the set, the last one too" || bad "a prior KEK was lost: $(ls $KS)"
[ "$(ls /run/xogta/key-custody-keyring)" = owner ] && ok "the custodian's login is gone from the host" || bad "the login stayed"
rm $KS/operational.3; refuses "a KEK that is gone from the set" "operational.3 is not in the key set"
run keyring check && bad "a check is clean without a KEK that the vault holds" || ok "nor is a check clean then"
moved keyring; rm $KS/restricted.*; run keyring check && bad "a check is clean without a kind of key" || ok "nor without any restricted KEK"
moved keyring; echo garbage >$KS/restricted.3; refuses "one that is garbage" "does not open"
moved keyring; echo artio-wrapped-key-v1.999999aa >$KS/operational.3; refuses "one that is another key" "not the same keys"
moved keyring; rm $KS/operational.1; refuses "a prior version that is missing" "not the same keys"
moved keyring; echo artio-wrapped-key-v1.aa >$KS/operational.4; refuses "a version with no hex" "not the same keys"
moved keyring; refuses "no copy elsewhere" "copy kept elsewhere" 0000
moved keyring; run keyring digest; d=$(cat /f/out); echo artio-wrapped-key-v1.999999aa >$KS/operational.3; refuses "files changed since the copy" "copy kept elsewhere" "$d"
printf '1:111111aa' >$K/kek-prior
if run keyring back; then bad "went back without a KEK that is in the set"; else ok "back needs every version it would return to"; fi
moved keyring; run keyring back && [ ! -e $K/kms ] && [ ! -e /etc/xogta/keyring-kms.env ] && ok "back removes the set and the login" || bad "back"
forgotten keyring
[ -z "$(ls $K | grep '^kek')" ] && [ -s $KS/operational.3 ] && ! grep -q KEK /etc/xogta/keyring.env && ok "forget, when all of it is proved" || bad "forget"
run keyring left; [ "$(cat /f/out)" = none ] && ok "  and then there is nothing left for it" || bad "left after forget: $(cat /f/out)"
run keyring back && bad "went back to files that are gone" || { grep -q "nothing to go back to" /f/out && ok "and there is no way back to them" || bad "back after forget"; }

# The part of 1.0.0.103's keyring role that makes KEKs, as it stands in it.
rand_hex() { echo ab; }
old_keyring() {
	(
		SECRETS=$K ENVFILE=/etc/xogta/keyring.env
		fail() { echo "$*"; exit 1; }; say() { :; }; keyring_put() { echo "$2" >"$SECRETS/$1"; }
		if [ ! -s "$SECRETS/kek" ] || [ ! -s "$SECRETS/kek-restricted" ]; then
			[ ! -e "$SECRETS/kek" ] && [ ! -e "$SECRETS/kek-restricted" ] && [ ! -e "$ENVFILE" ] ||
				fail "a KEK is missing from $SECRETS (and $ENVFILE does not hold it). Restore it from backup; generating a new one would make every wrapped key in the database unreadable."
			keyring_put kek "$(rand_hex 32)"
			keyring_put kek-restricted "$(rand_hex 32)"
			say "generated the two KEKs in $SECRETS (back the directory up)"
		fi
	) >/f/out
}
old_keyring && bad "1.0.0.103 made KEKs after forget" || { [ -z "$(ls $K | grep '^kek')" ] && ok "an install of 1.0.0.103 makes no KEK after it, and stops" || bad "1.0.0.103 left $(ls $K)"; }

# A forget that is killed after the first file.
moved keyring; run keyring digest; d=$(cat /f/out); echo kek-restricted >/f/cut-at
run keyring left; [ "$(cat /f/out)" = some ] || bad "left before forget: $(cat /f/out)"
run keyring forget "$d"; rm /f/cut-at; run keyring left; [ "$(cat /f/out)" = some ] && ok "after one that was cut there is some left" || bad "left after a cut: $(cat /f/out)"
[ ! -e $K/kek ] && [ -s $K/kek-restricted ] && [ ! -e $K/kms/forgotten ] && ok "a forget that is cut between two files is not recorded as done" || bad "a forget that is cut: $(ls $K)"
old_keyring && bad "1.0.0.103 made KEKs after a forget that was cut" || ok "nor does 1.0.0.103 make a KEK then"
run keyring back && bad "went back with a KEK gone" || ok "there is no way back"
run keyring digest; run keyring forget "$(cat /f/out)" && [ -z "$(ls $K | grep '^kek')" ] && [ -e $K/kms/forgotten ] && [ ! -e $K/kms/forgetting ] && ok "and run again it ends" || bad "forget, run again"
moved keyring; run keyring digest; d=$(cat /f/out); echo kek-restricted >/f/cut-at; run keyring forget "$d"; rm /f/cut-at; echo 999999aa >$K/kek-restricted
run keyring forget "$d" && bad "a hex file that was not compared was destroyed" || { [ -s $K/kek-restricted ] && [ ! -e $K/kms/forgotten ] && grep -q "kek-restricted is not the file that was compared" /f/out && ok "  but a file that is another by then stays, and is named" || bad "a hex file that is another"; }
! grep -q "$(sha256sum <$K/kek-prior 2>/dev/null | cut -c1-64)" $K/kms/forgetting && ! grep -q 999999 $K/kms/forgetting && ok "  and what was written down of the files gives nothing of a key" || bad "forgetting has something of a key"
# What a move that was cut left goes only once the vault has shown that its own keys open the rows.
moved keyring; rm /etc/xogta/keyring-kms.env; touch /f/unchecked; lend one; run keyring move && bad "a key set went on names alone" || { [ -s $KS/operational.3 ] && grep -q "it may have others under the same names" /f/out && ok "a key set beside a vault that has not proved its keys stays, whatever its names" || bad "a key set beside a vault that has not proved its keys"; }
rm /f/unchecked; lend one; run keyring move && [ "$(on keyring)" = one ] && ok "  and goes when it has" || bad "a move over what an earlier one left"

moved custody; echo other >/f/kv/dek.1; run custody digest
run custody forget "$(cat /f/out)" && bad "custody: deleted a DEK that is not the one in the set" || { [ -e /f/kv/dek.1 ] && ok "custody: a DEK that is another in the KV is not deleted" || bad "custody: the DEK is gone"; }
echo newer >/f/kv/k_index.2; echo dek1 >/f/kv/dek.1; run custody digest
run custody forget "$(cat /f/out)" && bad "custody: deleted a k_index that is only in the KV" || { [ -e /f/kv/k_index.2 ] && ok "custody: nor is a version that is only there" || bad "custody: k_index.2 is gone"; }
forgotten custody
[ -z "$(ls /f/kv)" ] && [ -e /etc/xogta/custody/kms/forgotten ] && ok "custody: forget destroys both keys, and records it" || bad "custody: forget"
run custody left; [ "$(cat /f/out)" = none ] && ok "  and then there is nothing left for it" || bad "custody: left after forget: $(cat /f/out)"
# The two lines of 1.0.0.103's custody role that make keys, as they stand in it.
vault kv metadata get secret/tokenization/k_index >/dev/null 2>&1 ||
	vault kv put secret/tokenization/k_index key="$(rand_hex 32)" >/dev/null
vault kv metadata get secret/tokenization/dek >/dev/null 2>&1 ||
	vault kv put secret/tokenization/dek key="$(rand_hex 32)" >/dev/null
[ -z "$(ls /f/kv)" ] && ok "custody: an install of 1.0.0.103 makes no key after it" || bad "custody: 1.0.0.103 made $(ls /f/kv)"
! vault kv put secret/tokenization/dek key=x >/dev/null 2>&1 && ok "custody: nor would it, had its question failed" || bad "custody: a key was written over a destroyed one"
[ ! -e /run/xogta/kv-reader ] && ok "custody: the login that read both is gone" || bad "custody: the reader's login stayed"

# What goes to the operator's machine.
moved keyring
echo 555555aa >$K/.kek.new; echo 666666aa >$K/kek.bak; echo 'S=password' >$KS/identity/secret-id; echo x >$K/kms/left
run keyring copy; cp /f/out /f/c.tar; tar -tf /f/c.tar >/f/out
grep -q '/current/operational.3$' /f/out && grep -q 'kms/active$' /f/out && grep -q 'identity/name$' /f/out && grep -q '^etc/xogta/keyring-kms.env$' /f/out && ok "the copy has the set in use, whole" || bad "the copy"
tar -xOf /f/c.tar | grep -v '^artio-wrapped' | grep -q '[3-6]\{6\}aa' && bad "the copy holds a KEK in the clear" || ok "and no KEK in the clear"
grep -q 'identity/kms.env\|secret-id\|bak\|new\|left' /f/out && bad "the copy holds what logs in to the KMS, or what lay beside it" || ok "nor what logs in to the KMS, nor what lay beside it"
# What was looked at is what is copied.
printf '#!/bin/sh\ncase "$*" in *-cf* ) [ ! -e /f/at-tar ] || echo 333333aa >%s/operational.3 ;; esac\nexec /usr/bin/tar "$@"\n' "$KS" >/usr/local/bin/tar; chmod +x /usr/local/bin/tar
: >/f/at-tar; run keyring copy; cp /f/out /f/c.tar; rm /f/at-tar /usr/local/bin/tar; grep -q '^333333aa' $KS/operational.3 || bad "the test changes nothing"
tar -tf /f/c.tar | grep -q '/current/operational.3$' && ! tar -xOf /f/c.tar | grep -q '^333333aa' && [ -z "$(ls -d /run/xogta/copy.* 2>/dev/null)" ] && ok "the copy is of the files that were looked at" || bad "a copy of other files"
run keyring copy && bad "copied a KEK in the clear, under a wrapped one's name" || ok "a file that is not wrapped is not copied"

# verify asks every minute; the KMSs are asked once an hour.
moved keyring custody
: >/f/asked; for v in keyring custody; do for i in 1 2 3; do run $v asked || bad "$v asked"; done; done
[ "$(wc -l </f/asked)" -eq 0 ] && ok "a check that is asked for often goes to the KMS once in an hour, and the move was one" || bad "the KMS was asked $(wc -l </f/asked) times"
: >/f/down-one; run keyring check && bad "a KMS that is down passes a check" || ok "check asks now"
rm /f/down-one; run keyring asked && bad "a check that failed is forgotten" || { grep -q "does not open" /f/out && ok "and what came of it is said for that hour, without asking again" || bad "asked, after a failure"; }
: >/f/asked; rm -f /etc/xogta/key-custody-keyring.proved; run keyring asked && grep -q "opens all" /f/out && [ "$(wc -l </f/asked)" -eq 1 ] && ok "one that nobody asked yet is asked" || bad "the first question"
run keyring check; : >/f/asked; edit=$(($(date +%s) + 7200)); sed -i "s/^asked=.*/asked=$edit/" /etc/xogta/key-custody-keyring.proved
run keyring asked; [ "$(wc -l </f/asked)" -eq 1 ] && ok "an answer from a clock that was set back since is not believed" || bad "an answer from the future"
run keyring check; run keyring state
grep -q 'in the KMS one, last proved 2' /f/out && grep -q 'hex files as well' /f/out && ok "status says where the keys are and when that was proved" || bad "state"
touch /f/ca-ends; run keyring state two; rm /f/ca-ends
grep -q 'CA certificate ends' /f/out && grep -q 'the inventory has KMS=two' /f/out && ok "and that a CA ends, and that the inventory says another" || bad "state with warnings"

# Without the lock of the command that estate.sh runs, nothing changes.
moved keyring; LOCK=ffff run keyring back && bad "a command whose lock was cleared went on" || { grep -q "was cleared. Nothing was changed" /f/out && [ -e $K/kms/active ] && ! restarted && ok "a command whose lock was cleared does nothing" || bad "without the lock"; }
LOCK="" run keyring back && bad "a command went on without a lock" || ok "nor one that never had it"; unset LOCK
# What somebody deletes in the KV after the comparison can be brought back, so it goes too.
# One that came since then does not: nobody has shown that the key set has it.
CF=/etc/xogta/custody/kms; forgotten custody; rm $CF/forgotten; { date; echo k_index.1; echo dek.1; } >$CF/forgetting; echo later >/f/kv/dek.7; run custody digest
run custody forget "$(cat /f/out)" && bad "custody: a version that was not compared was destroyed" || { [ -s /f/kv/dek.7 ] && [ ! -e $CF/forgotten ] && grep -q "dek v7 is in the KV and was not compared" /f/out && ok "custody: a version that came after the comparison is not destroyed, and is named" || bad "custody: a version that was not compared"; }
forgotten custody; rm $CF/forgotten; { date; echo k_index.1; echo dek.1; echo dek.2; } >$CF/forgetting; echo soft >/f/kv/dek.2; touch /f/kv-soft; run custody digest
run custody forget "$(cat /f/out)" && [ -z "$(ls /f/kv)" ] && ok "custody: a version deleted since is destroyed as well" || bad "custody: a soft-deleted version"; rm -f /f/kv-soft

# A KEK that rows need and that nobody gave the vault, on hex files and in a KMS.
fresh; run keyring asked && ok "verify has nothing to say of a vault on files" || bad "asked, on files"
touch /f/missing; run keyring asked && bad "verify passes a vault that lacks a KEK" || { grep -q "13 rows are under the restricted KEK version 1" /f/out && ok "but of a KEK that its rows need and it lacks" || bad "a missing KEK, on files"; }
rm /f/missing; moved keyring; touch /f/missing; run keyring check && bad "check passes a vault that lacks a KEK" || ok "in a KMS as well"
run keyring check forget && bad "forget begins at a vault that lacks a KEK" || { grep -q "Purging those rows is NOT the way" /f/out && ok "forget is told so before anything goes" || bad "the check before forget"; }
run keyring digest; run keyring forget "$(cat /f/out)" && bad "forget goes through at a vault that lacks a KEK" || { [ -s /etc/xogta/keyring/kek ] && [ ! -e $K/kms/forgetting ] && grep -q "it can be added to the hex files now" /f/out && ok "and destroys nothing" || bad "forget, with a KEK missing"; }
fresh; lend one; run keyring move && [ -e /etc/xogta/keyring-kms.env ] && grep -q "LACKS A KEK that rows need" /f/out && grep -q "13 rows are under the restricted" /f/out && ok "a move goes on, with the loss named" || bad "a move, with a KEK missing"; rm /f/missing

# One that came after the start, which only the metric knows, and a check that ran out of time.
fresh; echo 'artio_keyring_missing_kek_versions{kind="restricted"} 0' >>/f/ready; run keyring asked && ok "a metric that says none" || bad "a metric of none"
fresh; echo 'artio_keyring_missing_kek_versions{kind="restricted"} 1' >>/f/ready; run keyring asked && bad "verify does not ask the metric" || { grep -q "MISSING: rows are under a KEK" /f/out && ok "a KEK that went missing since the start" || bad "the metric"; }
# Metrics that do not answer say nothing: verify goes on to the service, and no key is made or destroyed.
moved keyring; run keyring digest; d=$(cat /f/out); touch /f/no-metrics; run keyring asked && grep -q "it is not known whether rows need a KEK" /f/out && ok "metrics that do not answer: verify says so" || bad "asked, without metrics"
run keyring check && bad "check passes without metrics" || ok "  check does not pass"
run keyring forget "$d" && bad "forget goes through without metrics" || { [ -s /etc/xogta/keyring/kek ] && [ ! -e $K/kms/forgetting ] && ok "  and forget destroys nothing" || bad "forget, without metrics"; }; rm /f/no-metrics
moved keyring; touch /f/unchecked; run keyring asked; grep -q "start it again when the database is less busy" /f/out && ok "a check that ran out of time says what to do" || bad "NOT CHECKED, asked"
run keyring check && bad "check passes what was not checked" || { grep -q "neither check nor forget goes through" /f/out && ok "and that check does not pass until then" || bad "NOT CHECKED, check"; }; rm /f/unchecked

# The services' logins.
moved keyring custody
lend one; touch /f/down-one; run keyring identity && bad "a login that opens nothing was taken" || ok "a login that does not open the keys is not taken"
rm /f/down-one; lend one; echo 'NEW=1' >>/run/xogta/key-custody-keyring/to/identity/kms.env
run keyring identity && grep -q NEW $KS/identity/kms.env && [ "$(on keyring)" = one ] && ok "a renewed one is" || bad "a renewed login"
# As an earlier release left the key sets, with a KMS in one login, or in both, that the operator does not know: an install stops at it, and the login that is given once
# more has to do without what that install would have set right.
as_before() { chown -R keyvault:keyvault $K/kms; for i in "$@"; do echo 'OTHER=1' >>$K/kms/active/$i/identity/kms.env; done; : >/etc/xogta/kms-known; }
as_before current; run keyring rights && bad "a login to another KMS is made root's" || ok "a login to another KMS, in key sets as an earlier release left them: an install stops"
lend one; run keyring identity && ! grep -q OTHER $KS/identity/kms.env && [ "$(stat -c %U $K/kms/active/ $KS $KS/operational.3 $KS/identity/kms.env | sort -u)" = root ] && run keyring rights && ok "  and goes on once the login was given again" || bad "the login once more, in key sets of an earlier release"
forgotten keyring; lend two one; run keyring switch || bad "to a second KMS"; as_before current previous
lend two; run keyring identity && bad "one login is taken while the other is not known" || { grep -q "Give the login of that one first" /f/out && grep -q /previous/ /f/out && grep -q OTHER $KS/identity/kms.env && ok "  both: the one in use does not change first" || bad "the first of two"; }
lend one; run keyring identity previous && bad "a login is taken while the one in use is not known" || { grep -q "Now give the login of the one in use" /f/out && grep -q /current/ /f/out && ok "  the previous one's file is put back, and the one in use is asked for" || bad "the previous of two"; }
lend two; run keyring identity && lend one && run keyring identity previous && run keyring rights && [ "$(on keyring)" = two ] && ! grep -rq OTHER $K/kms && ok "  and both are in order, one after the other" || bad "the second of two"
# What is compared is the copy that is installed.
moved keyring; chown keyvault:keyvault $KS/identity/kms.env; sha256sum <$KS/identity/kms.env | cut -d' ' -f1 >/etc/xogta/kms-known
sed 's/^\tfind "$KEYS" -type d -exec chown "root:$ACCOUNT"/\techo OTHER=1 >>"$KEYS\/active\/current\/identity\/kms.env"\n&/' /src/lib.sh >/opt/xogta/keyring/current/role/lib.sh; cmp -s /src/lib.sh /opt/xogta/keyring/current/role/lib.sh && bad "the test changes nothing"
run keyring rights && bad "a file that is not the one that was compared is installed" || { grep -q "is not as it is in the directory of your KMSs" /f/out && [ "$(stat -c %U $KS/identity/kms.env)" = keyvault ] && [ -z "$(ls -d /etc/xogta/.key-set-copy-keyring.* 2>/dev/null)" ] && ok "the installer compares the copy that it installs" || bad "the copy that is installed"; }
cp /src/lib.sh /opt/xogta/keyring/current/role/
moved keyring; chown keyvault:keyvault $KS/identity/kms.env; sha256sum <$KS/identity/kms.env | cut -d' ' -f1 >/etc/xogta/kms-known; was=$(cat $KS/identity/kms.env)
exec 7>$KS/identity/kms.env.new; run keyring rights && echo OTHER=1 >&7; exec 7>&-
[ "$(cat $KS/identity/kms.env)" = "$was" ] && [ "$(stat -c %U $KS/identity/kms.env)" = root ] && ok "  which is a file of its own" || bad "the copy went into a file that was there"
mkdir /etc/xogta/.key-set-copy-keyring.left /etc/xogta/.key-set-copy-custody.other; run keyring rights && [ -z "$(ls -d /etc/xogta/.key-set-copy-keyring.* 2>/dev/null)" ] && rmdir /etc/xogta/.key-set-copy-custody.other && ok "  and what a cut left of one goes, and nothing of the other vault" || bad "a copy stays"
# A set that a cut left beside the one in use.
cp -R $K/kms/$(readlink $K/kms/active) $K/kms/set-left; echo OTHER=1 >>$K/kms/set-left/current/identity/kms.env; chown -R keyvault:keyvault $K/kms/set-left
lend one; for w in rights identity; do run keyring $w && bad "$w goes on with a set that is not in use" || { grep -q "^$K/kms/set-left$" /f/out && ok "a set that is not in use is named, to be removed ($w)" || bad "a set that is not in use ($w)"; }; done
rm -r $K/kms/set-left $KS/identity/kms.env.new 2>/dev/null; lend one; run keyring identity && ok "  and then it goes on" || bad "after a set that was not in use"
moved keyring
# What an earlier change left: it goes, or it is said why it stays, and with whose login.
earlier() { cp -R $K/kms/$(readlink $K/kms/active) $K/kms/set-0123456789abcdef; : >$K/kms/set-0123456789abcdef/used; echo old >$K/kms/set-0123456789abcdef/current/identity/name; }
moved keyring; earlier; quiet() { rm -rf /run/xogta/key-custody-keyring; sh /opt/xogta/keyring/current/role/key-custody.sh "$@" >/f/out 2>&1; }; quiet asked && grep -q "an earlier key set of keyring stays in $K/kms/set-0123456789abcdef, with a login to the KMS old" /f/out && ok "verify names an earlier key set, and the KMS that it logs in to" || bad "verify and an earlier key set"
quiet state; grep -q "tidy --kms-lost=set-0123456789abcdef" /f/out && ok "  and so does status, with what to do" || bad "status and an earlier key set"
touch $K/kms/set-0123456789abcdef/cannot-compare; run keyring tidy; [ -d $K/kms/set-0123456789abcdef ] && grep -q "an earlier key set stays dir:set-0123456789abcdef, why: its KMS did not answer" /f/out && ok "tidy: one that cannot be compared stays, with the reason" || bad "tidy, one that cannot be compared"
touch /f/down-one; run keyring tidy set-0123456789abcdef && bad "tidy went on with a set in use that does not open" || { [ -d $K/kms/set-0123456789abcdef ] && grep -q "the one in use does not open now" /f/out && ok "  while the set in use does not open nothing goes, whatever a person says" || bad "tidy, the set in use does not open"; }; rm /f/down-one
run keyring tidy 'set-0/../../..' && bad "tidy took a path" || ok "  a path is no name of one"
run keyring tidy set-0123456789abcdef && [ ! -e $K/kms/set-0123456789abcdef ] && [ -d $KS ] && grep -q "no earlier key set is on this host" /f/out && ok "  and it goes by a person's word that its KMS is lost" || bad "tidy by a person's word"
lend one; earlier; mkdir -p /run/xogta/key-custody-keyring; run keyring asked; ! grep -q "earlier key set" /f/out && ok "  while a command is at work nobody speaks of it" || bad "an earlier key set while a command is at work"; rm -r /run/xogta/key-custody-keyring
rm -r $K/kms/set-0123456789abcdef
# Google's file, by its kind, in a login as an earlier release left it: root goes by one for a federation, and a service account's stays a login.
google() { # google <kind>: who it belongs to after the rights are set
	printf '{"type": "%s", "credential_source": {"file": "/run/token"}}\n' "$1" >$KS/identity/g.json; echo 'GOOGLE_APPLICATION_CREDENTIALS=@g.json' >>$KS/identity/kms.env
	chown keyvault:keyvault $KS/identity/g.json $KS/identity/kms.env; chmod 0400 $KS/identity/g.json; { sha256sum <$KS/identity/kms.env; [ "$1" = service_account ] || [ -n "${2:-}" ] || sha256sum <$KS/identity/g.json; } | cut -d' ' -f1 >/etc/xogta/kms-known
	run keyring rights; g_rc=$?; stat -c '%U:%G %a' $KS/identity/g.json; sed -i '/GOOGLE/d' $KS/identity/kms.env; rm $KS/identity/g.json; return $g_rc
}
[ "$(google external_account)" = "root:keyvault 440" ] && ok "Google's file for a federation becomes root's, for the vault to read" || bad "a federation's file"
[ "$(google service_account)" = "keyvault:keyvault 400" ] && ok "  a service account's, which holds a key, stays the vault's" || bad "a service account's file"
google external_account other >/dev/null && bad "a federation's file that is another than the operator's was taken" || { grep -q "g.json" /f/out && ok "  and one that is not as the operator has it is not taken" || bad "a federation's file that is another"; }
rm -f /etc/xogta/kms-known

# A rotation of the DEK that had begun when the keys move: new cards stay under the new one,
# though none has been sealed yet, and the old one comes along.
fresh; echo dek2 >/f/kv/dek.2; sed -i 's/^x /x -dek-versions 1,2 /' /etc/systemd/system/xogta-tok-vaultsvc.service; lend one
run custody move && grep -q -- '-current-dek 2' /etc/xogta/custody-kms.env && [ -s $CS/dek.1 ] && [ -s $CS/dek.2 ] && ok "a DEK rotation under way goes on after the move" || bad "a rotation under way"
fresh; echo dek2 >/f/kv/dek.2; sed -i 's/^x /x -dek-versions 1,2 -current-dek 1 /' /etc/systemd/system/xogta-tok-vaultsvc.service; lend one
run custody move && grep -q -- '-current-dek 1' /etc/xogta/custody-kms.env && ok "and the DEK that the unit names stays" || bad "the DEK that the unit names"

# A rotation.
forgotten keyring custody
lend one; run custody asked; : >/f/asked; run custody add dek && ! restarted && [ -s $CS/dek.2 ] && grep -q -- '-current-dek 1' /etc/xogta/custody-kms.env && ok "a new DEK is made, and not used before there is a copy" || bad "add dek"
run custody asked; [ "$(wc -l </f/asked)" -gt 0 ] && ok "a changed key set is asked about again" || bad "an answer of the set before"
run custody use && restarted && grep -q -- '-current-dek 2' /etc/xogta/custody-kms.env && ok "then it is" || bad "use"
run custody remove dek.2 && bad "removed the DEK that new cards get" || ok "the DEK that new cards get is not removed"
echo dek.1 >/f/needed; : >/f/sql; run custody remove dek.1 && bad "removed a DEK that rows need" || { [ -s $CS/dek.1 ] && ok "nor one that rows need" || bad "dek.1 is gone"; }
grep -q 'tok_keys LOGIN' /f/sql && tail -n 1 /f/sql | grep -q 'NOLOGIN PASSWORD NULL' && [ ! -e /run/xogta/database-login ] && ok "the login that may retire one is there for the command alone" || bad "tok_keys: $(cat /f/sql)"
rm /f/needed; run custody remove dek.1 && [ ! -e $CS/dek.1 ] && restarted && ok "one that no row needs is" || bad "remove"
run custody rotate verify -k2-version 2 && grep -q 'verify -k2-version 2 -key-set .* -dsn-file /run/xogta/database-login' /f/rotated && ok "a phase of the rotation gets the key set and that login" || bad "rotate"
echo 'artio_keyring_missing_kek_versions{kind="operational"} 1' >>/f/ready; lend one; run keyring add operational && bad "a KEK beside one that is missing" || { grep -q "could get the number of that one" /f/out && [ ! -e $KS/operational.4 ] && ok "no new KEK while rows need one that is not here" || bad "a KEK beside one that is missing"; }
sed -i '/missing_kek_versions/d' /f/ready
lend one; run keyring add operational && [ -s $KS/operational.4 ] && run keyring use && restarted && ok "a new KEK" || bad "add operational"
exit $fails
BOX
