#!/bin/sh
# A move that does not finish, on a host: roles/*/key-custody.sh. The vault must not
# be restarted for a KMS that will refuse it, nothing half-made may stay, and the
# next try must not need anyone to delete a key directory by hand. The same for a switch
# from one KMS to another, and its way back.
#
#   release/estate/test/key-custody-failed-move-test.sh
#
# Needs Docker, as key-custody-host-test.sh does and for the same reason, with the same
# stand-ins (key-custody-box.sh); ROLE_DIR points it at other copies of the scripts, in
# keyring/ and custody/, and lib.sh.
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
left() { find /etc/xogta \( -name 'kms' -o -name '*-kms.env*' -o -name '.[a-z]*' \) -print | tr '\n' ' '; }
lent() { [ "$(ls "/run/xogta/key-custody-$1")" = owner ] || bad "$1: what was lent stays"; }
one_of() { case $v in custody ) echo dek ;; * ) echo operational ;; esac; }
for v in keyring custody; do
	fresh; touch /f/down-one; lend one
	run $v move && bad "$v: moved to a KMS that is down" || {
		! restarted && ok "$v: refused by the KMS, and the vault was not restarted" || bad "$v: the vault was restarted for nothing"
		[ -z "$(left)" ] && ok "$v: nothing half-made stays" || bad "$v: left behind: $(left)"
	}
	lent "$v"; rm /f/down-one; touch /f/may-not-wrap-one; lend one
	run $v move && bad "$v: moved without the right to wrap" || { ! restarted && [ -z "$(left)" ] && ok "$v: a wrap that breaks off leaves nothing" || bad "$v: left behind by a wrap that broke off: $(left)"; }
	rm /f/may-not-wrap-one; echo no >/f/comes-up; lend one
	t=$(date +%s); run $v move && bad "$v: moved, though it did not come up" || {
		t=$(($(date +%s) - t)); [ $t -lt 60 ] && ok "$v: units that fail for good are not waited for" || bad "$v: went back after ${t}s"
		[ -z "$(left)" ] && ok "$v: went back, and nothing half-made stays" || bad "$v: left behind after going back: $(left)"
	}
	lent "$v"; echo yes >/f/comes-up
	run $v back && bad "$v: went back from files" || { ! restarted && ok "$v: back on files is refused without a restart" || bad "$v: back on files restarted it"; }
	# As a host that went down in a move leaves it.
	mkdir -p /etc/xogta/$v/kms/set-9/current
	case $v in custody ) echo artio-wrapped-key-v1.dek1 >/etc/xogta/$v/kms/set-9/current/dek.1 ;; * ) echo artio-wrapped-key-v1.x >/etc/xogta/$v/kms/set-9/current/operational.3 ;; esac
	lend one; if run $v move && [ ! -e /etc/xogta/$v/kms/set-9 ]; then ok "$v: the next move clears an unfinished one itself"; else bad "$v: the next move, after one that was cut"; fi
	run $v back
	mkdir -p /etc/xogta/$v/kms/set-9/current; echo artio-wrapped-key-v1.only >"/etc/xogta/$v/kms/set-9/current/$(one_of).7"
	lend one; run $v move && bad "$v: cleared a key that is nowhere else" || { [ -e /etc/xogta/$v/kms/set-9 ] && ok "$v: but not a key that is nowhere else" || bad "$v: the only form of a key is gone"; }

	# From one KMS to another.
	moved $v; lend two one
	run $v switch && bad "$v: switched while the files are there" || { ! restarted && grep -q "still be in" /f/out && ok "$v: no second KMS before forget" || bad "$v: the refusal"; }
	forgotten $v; lend two someone
	run $v switch && bad "$v: switched without its approver" || { ! restarted && [ "$(on $v)" = one ] && ok "$v: nor without the approval of the one it leaves" || bad "$v: a bad approval"; }
	lent "$v"; lend two one; echo one >/f/comes-up
	run $v switch && bad "$v: switched, though it did not come up" || { restarted && [ "$(on $v)" = one ] && [ ! -d /etc/xogta/$v/kms/active/previous ] && ok "$v: one it does not come up on: it is back on the first" || bad "$v: after a failed switch it is on $(on $v)"; }
	echo yes >/f/comes-up; lend two one
	run $v switch && [ "$(on $v)" = two ] && [ -d /etc/xogta/$v/kms/active/previous ] && ok "$v: a switch keeps the KMS it left" || bad "$v: switch"
	lend three two; run $v switch && bad "$v: a third KMS" || { [ "$(on $v)" = two ] && ok "$v: a third one is refused until that is retired" || bad "$v: a third"; }
	touch /f/down-one; lend two "" one
	run $v add "$(one_of)" && bad "$v: rotated without the previous KMS" || { grep -q "no key can be rotated" /f/out && ok "$v: no rotation while the previous one is gone, and it says why" || bad "$v: the reason"; }
	run $v back && bad "$v: back to a KMS that is down" || { ! restarted && [ "$(on $v)" = two ] && ok "$v: nor back to it: the vault was not touched" || bad "$v: back to a KMS that is down"; }
	rm /f/down-one; touch /f/down-two
	run $v back && [ "$(on $v)" = one ] && ok "$v: back needs nothing of the KMS that it leaves" || bad "$v: back"
	rm /f/down-two; lend two one; run $v switch; lend two one
	run $v retire && [ ! -d /etc/xogta/$v/kms/active/previous ] && ok "$v: retired, on the previous approver's word" || bad "$v: retire"
	run $v back && bad "$v: back to a KMS that was retired" || { grep -q "nothing to go back to" /f/out && ok "$v: and there is no way back" || bad "$v: back after retire"; }
done
exit $fails
BOX
