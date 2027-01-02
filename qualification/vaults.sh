#!/usr/bin/env bash
# The qualification's vault part: card numbers in Artio Custody, people under
# keys of their own in Artio Keyring, and everything that is done to the two
# of them in a year, one after the other on one set of data.
#
#   vaults.sh <directory for the evidence>
#
#   10  a mainframe card file and a customer table are loaded, and read back
#   11  a vault that stops, before a load and in the middle of one
#   12  both vaults lost, and restored from a backup alone
#   13  a person erased; the backup from before it restored, and the erasure done again
#   14  both vaults' keys changed, and the vaults lost and restored once more after it
#
# Each step writes a line to steps.tsv there, as qualify.sh's own do; it calls
# this script, which also runs by itself. A step that could not run says so
# and is no pass, and a step after one that failed does not run.
#
# The services, the lake and the data are those of the nightly scale test
# (deploy/scale/ci/run.sh), at a smaller size. It needs what that needs:
#   CUSTODY_SRC, KEYRING_SRC   checkouts at their release tags
#   ARTIO_BIN                  the tools under test (default: where artio-run is)
#   SCALE_CI_WORK              where everything is written (default: <evidence>/vaults)
#   SCALE_CI_CUSTOMERS, SCALE_CI_TXN   the size (default 100000 and 200000)
# and Python with deploy/scale/ci/requirements.txt.
#
# The backups are dumps of the two databases and copies of the keys, which is
# what docs/ESTATE.md says to keep. What is not shown here: the installer's
# own way of restoring on new hosts, and a failover between two hosts.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:?vaults.sh: where does the evidence go}
mkdir -p "$out"; out=$(cd "$out" && pwd)
log="$out/vaults.log"; : > "$log"
run="$root/deploy/scale/ci/run.sh"
titles=(
	"protect and read back: cards in the vault, people under their own keys"
	"a vault stops, before a load and in the middle of one"
	"both vaults lost, and restored from a backup alone"
	"a person erased, and erased again after an older backup was restored"
	"both vaults' keys changed, and both restored after it"
)

record() { # record <id> <verdict> <detail>
	printf '%s\t%s\t%s\t%s\n' "$1" "$2" "${titles[$1 - 10]}" "$3" >> "$out/steps.tsv"
	printf '  %-7s %s\n' "$2" "${titles[$1 - 10]}"
}
not_run() { for id in 10 11 12 13 14; do record "$id" "NOT RUN" "$1"; done; exit 0; }

[ -d "${CUSTODY_SRC:-}/deploy/testenv" ] && [ -f "${KEYRING_SRC:-}/deploy/Dockerfile" ] ||
	not_run "set CUSTODY_SRC and KEYRING_SRC to checkouts of artio-custody and artio-keyring at their release tags"
for c in docker go python3 curl openssl; do command -v $c > /dev/null || not_run "$c is not here"; done
python3 -c 'import pyarrow, fastavro' 2> /dev/null || not_run "python3 lacks pyarrow or fastavro: deploy/scale/ci/requirements.txt"
ARTIO_BIN=${ARTIO_BIN:-$(dirname "$(command -v artio-run || echo /nonexistent/x)")}
[ -x "$ARTIO_BIN/artio-run" ] || not_run "artio-run is not here; set ARTIO_BIN"
# Custody's test environment removes every container of its names before it
# starts. If there are any, they are somebody's, with cards in them.
[ -z "$(docker ps -aq --filter name=^tok- --filter name=^scale-ci-)" ] ||
	not_run "containers called tok-* or scale-ci-* are here already, and this exercise would replace them"

CUSTODY_SRC=$(cd "$CUSTODY_SRC" && pwd); KEYRING_SRC=$(cd "$KEYRING_SRC" && pwd)
export CUSTODY_SRC KEYRING_SRC ARTIO_BIN
export SCALE_CI_WORK=${SCALE_CI_WORK:-$out/vaults} SCALE_CI_SIZE=qualification
export SCALE_CI_CUSTOMERS=${SCALE_CI_CUSTOMERS:-100000} SCALE_CI_TXN=${SCALE_CI_TXN:-200000}
W=$SCALE_CI_WORK; mkdir -p "$W"
S="$W/secrets/keyring"
people=$SCALE_CI_CUSTOMERS payments=$SCALE_CI_TXN

# What a step says when it fails is the check that failed. The command stands on
# a line of its own, here and where the steps are called: bash ignores "set -e"
# in everything that runs before an && or an ||, or after an "if".
must() { # must <what> <command...>
	local what=$1 rc; shift
	printf '\n### %s\n' "$what" >> "$log"
	"$@" >> "$log" 2>&1
	rc=$?
	[ $rc -eq 0 ] || { printf '%s' "$what" > "$W/why"; exit 1; }
}
refused() { ! "$@"; }
in_dir() { local d=$1; shift; (cd "$d" && "$@"); }
ask() { python3 "$root/qualification/vaults.py" "$@"; }
a_days_file() { # the card file of another day: the same payments under that day's name, with its control file
	local f="$W/landing/card_txn_${1//-/}" first="$W/landing/card_txn_20260901"
	[ -e "$f.ctl" ] || { ln -f "$first.dat" "$f.dat" && sed "s/20260901/${1//-/}/g; s/2026-09-01/$1/g" "$first.ctl" > "$f.ctl"; }
}
load() { # load <contract> <business date>: artio-run's own exit code
	local args=()
	[ "$1" != card-txn ] || { a_days_file "$2" && args=(-marker "landing/card_txn_${2//-/}.ctl") || return; }
	# shellcheck source=/dev/null # written by run.sh
	(cd "$W" && . ./tools.env && "$ARTIO_BIN/artio-run" run "$root/deploy/scale/ci/contracts/$1.yaml" \
		-state "$W/state" -bin-dir "$ARTIO_BIN" -business-date "$2" ${args[@]+"${args[@]}"})
}
both() { load card-txn "$1" && load customer-profile "$1"; }
up_again() { # up_again <url> [what the answer has in it]
	for _ in $(seq 1 60); do ! curl -sf -m 3 "$1" | grep -q "${2:-}" || return 0; sleep 1; done
	return 1
}
keyring_ready() { up_again http://127.0.0.1:18090/readyz '"ready":true'; }
custody_ready() { up_again http://127.0.0.1:18081/health && up_again http://127.0.0.1:18500/health; }
keyring() { # the operator's own command, with its two credentials from files
	ARTIO_KEYRING_URI=http://127.0.0.1:18090 ARTIO_ALLOW_LOOPBACK_HTTP=1 ARTIO_KEYRING_API_TOKEN_FILE="$S/api-token" \
		ARTIO_KEYRING_RESTRICTED_CAPABILITY_FILE="$S/capability" "$W/artio-keyring" "$@"
}

# ------------------------------------------------------------------ backups --
backup() { # backup <name>: databases first, then the keys
	local b="$W/backup-$1"
	(
		set -e; umask 077; rm -rf "$b"; mkdir "$b"
		docker exec scale-ci-keyring-primary pg_dump -U postgres -Fc artio_keyring > "$b/keyring.dump"
		docker exec tok-pg pg_dump -U postgres -Fc tokenization > "$b/custody.dump"
		cp -Rp "$S" "$b/keyring-keys"
		cp -p "$CUSTODY_SRC/.testenv/keys.env" "$b/custody-keys.env"
	)
}
lose() { # both databases, the standbys' copies, every key and every index: nothing is left but the backup and the lake
	docker rm -f -v scale-ci-custody-batch scale-ci-keyringd scale-ci-keyring-standby scale-ci-keyring-primary &&
		docker volume rm -f scale-ci-keyring-standby-data && rm -f "$S"/kek* &&
		(cd "$CUSTODY_SRC" && bash deploy/testenv/down.sh)
}
# A dump's tables are new ones to PostgreSQL, so Custody wants it proved that
# its card index was built with the key that is here, and gives no token before
# that (artio-custody, docs/implementation-guide.md, "After a dump and
# restore"). With the wrong key every known card would quietly get a second one.
prove_card_index() (
	set -e; cd "$CUSTODY_SRC"
	for f in .testenv/approle.env deploy/testenv/tls.sh deploy/testenv/secrets.sh; do
		# shellcheck source=/dev/null # Custody's own
		. "$f"
	done
	n=qualification-prove rc=0; docker rm -f $n > /dev/null 2>&1 || true
	# shellcheck disable=SC2154 # CA_MOUNT, VAULT_LINK and ROTATE_RID come from the files above
	docker create --name $n "${CA_MOUNT[@]}" --network tok-data --cap-add IPC_LOCK --ulimit memlock=-1 \
		-v tok-run:/run/tok -v tok-cred-rotate:/run/secrets:ro "${ROTATE_SECRETS[@]}" xogtatech/artio-custody-rotate \
		prove -hmac-socket /run/tok/hmac.sock "${VAULT_LINK[@]}" -vault-role-id "$ROTATE_RID" -partitions "$PARTITIONS"
	docker network connect tok-secrets $n
	docker start -a $n || rc=$?
	docker rm -f $n > /dev/null
	exit $rc
)
custody_with() { # custody_with <file with its keys>: its Vault emptied, as one in memory is when it stops, and given these
	docker stop tok-gateway tok-tokenize tok-vaultsvc tok-hmac tok-vault && cp -p "$1" "$CUSTODY_SRC/.testenv/keys.env" &&
		in_dir "$CUSTODY_SRC" bash deploy/testenv/reseed.sh
}
restore() { # restore <name>
	local b="$W/backup-$1"
	(
		set -e
		cp -p "$b/keyring-keys"/* "$S/"
		SCALE_CI_KEYRING_DUMP="$b/keyring.dump" "$run" up-keyring
		# A new and empty vault with keys of its own first, as on a new host; then the old database and the old keys in their place.
		"$run" up-custody
		docker stop tok-gateway tok-tokenize tok-vaultsvc
		docker exec tok-pg psql -U postgres -v ON_ERROR_STOP=1 -c "drop database tokenization with (force)" -c "create database tokenization"
		docker exec -i tok-pg pg_restore -U postgres -d tokenization --no-owner --exit-on-error < "$b/custody.dump"
		# First with an index key that is not its own: it has to be noticed.
		(umask 077; sed '/^K_INDEX_KEYS=/d' "$b/custody-keys.env"; echo "K_INDEX_KEY=$(openssl rand -hex 32)") > "$W/another-key.env"
		custody_with "$W/another-key.env"
		rc=0; prove_card_index > "$W/proof" 2>&1 || rc=$?
		cat "$W/proof"
		[ $rc -ne 0 ] || { echo "another index key passed for the right one"; exit 1; }
		grep -q 'not the k_index the index was built with' "$W/proof" || { echo "another index key was not refused for what it is"; exit 1; }
		[ "$(docker inspect -f '{{.State.Running}}' tok-tokenize)" = false ] || { echo "Custody gives tokens under another index key"; exit 1; }
		custody_with "$b/custody-keys.env"
		prove_card_index
		docker start tok-tokenize
		keyring_ready
		custody_ready
	)
}
database_opens() { # database_opens <its-own|another>: with the KEKs that were restored, or with new ones in their place
	local d="$W/another-key"
	(umask 077; rm -rf "$d"; cp -R "$S" "$d"
		[ "$1" = its-own ] || { openssl rand -hex 32 > "$d/kek"; openssl rand -hex 32 > "$d/kek-restricted"; })
	docker run --rm -i --network scale-ci-keyring --user 0:0 --cap-add IPC_LOCK --ulimit memlock=-1:-1 -v "$d:/run/secrets:ro" \
		-e ARTIO_KEYRING_DSN_FILE=/run/secrets/dsn -e ARTIO_KEYRING_KEK_FILE=/run/secrets/kek \
		-e ARTIO_KEYRING_KEK_RESTRICTED_FILE=/run/secrets/kek-restricted \
		-e ARTIO_KEYRING_RESTRICTED_CAPABILITY_FILE=/run/secrets/capability -e ARTIO_KEYRING_API_TOKEN_FILE=/run/secrets/api-token \
		scale-ci/artio-keyringd -check-keks -kek-version "$(cat "$S/kek-version" 2> /dev/null || echo 1)"
}

# -------------------------------------------------------------------- steps --
step_10() {
	must "the services come up" "$run" up
	must "the data is made" "$run" data
	must "the operator's command is built" in_dir "$KEYRING_SRC" go build -o "$W/artio-keyring" ./custodian/cmd/artio-keyring
	must "both loads succeed" "$run" ingest
	must "the lake, the tokens and the ciphertexts are right (deploy/scale/ci/check.py)" "$run" check
	must "nothing protected is in the lake in the clear" ask nothing-in-clear
	must "a sample is kept" ask remember
	must "and reads back" ask readback
	echo "$payments card payments and $people people loaded; 60 cards and 60 people read back to the source's values through both vaults; no protected value in any file of the lake" > "$W/passed"
}

cut_in_the_middle() { # <contract> <date> <container>: 0 when the load was at work when its vault was killed, and then failed
	local pid rc=0 before
	before=$(find "$W/state" -mindepth 3 -maxdepth 3 -path '*/runs/*' | wc -l)
	load "$1" "$2" & pid=$!
	for _ in $(seq 1 200); do
		[ "$(find "$W/state" -mindepth 3 -maxdepth 3 -path '*/runs/*' | wc -l)" = "$before" ] || break
		sleep 0.05
	done
	sleep "${ARTIO_QUAL_CUT_AFTER:-0.7}"
	kill -0 $pid 2> /dev/null || { echo "the load had ended before its vault was stopped"; return 1; }
	docker kill "$3"
	wait $pid || rc=$?
	echo "the load ended with $rc"
	[ $rc -ne 0 ]
}
step_11() {
	must "the keyring is stopped" docker stop scale-ci-keyringd
	must "a load that needs the keyring fails while it is down" refused load customer-profile 2026-09-02
	must "the keyring is back" docker start scale-ci-keyringd
	must "the keyring is ready" keyring_ready
	must "the keyring is killed in the middle of a load, and the load fails" cut_in_the_middle customer-profile 2026-09-02 scale-ci-keyringd
	must "the keyring is back after the kill" docker start scale-ci-keyringd
	must "the keyring is ready after the kill" keyring_ready
	must "Custody is stopped" docker stop tok-tokenize
	must "a load that needs Custody fails while it is down" refused load card-txn 2026-09-02
	must "Custody is back" docker start tok-tokenize
	must "Custody is ready" custody_ready
	must "Custody is killed in the middle of a load, and the load fails" cut_in_the_middle card-txn 2026-09-02 tok-tokenize
	must "Custody is back after the kill" docker start tok-tokenize
	must "Custody is ready after the kill" custody_ready
	must "no table changed" ask unchanged
	must "none of the four failed loads left anything in the clear" ask nothing-in-clear
	must "the same loads go through once the vaults are back" both 2026-09-02
	must "every row is there once, and every card has the token it had" ask day 2026-09-02 "$payments" "$people"
	echo "four loads met a vault that was stopped or killed: each failed, no table changed, nothing was left in the clear; the same loads then went through, every row once" > "$W/passed"
}

step_12() {
	must "a backup is made" backup before-erasure
	must "both vaults are lost" lose
	must "both are restored from the backup" restore before-erasure
	must "the keyring's database opens with its own keys" database_opens its-own
	must "and with no other" refused database_opens another
	must "the sample reads back" ask readback
	must "loads go on" both 2026-09-03
	must "every card that was known has the token it had" ask day 2026-09-03 "$payments" "$people"
	echo "databases, standbys, keys and index destroyed; restored from two dumps and the keys: 60 cards and 60 people read back, and the next day's $payments payments have the same tokens as before. Another key opens nobody in the one, and is noticed and refused in the other" > "$W/passed"
}

erase() { # erase <person> <which time>
	mkdir -p "$out/erasure" && keyring erase -subject "customer:$1" -reason "qualification: erasure request, $2" \
		-requested "$(date -u +%Y-%m-%d)" -evidence-dir "$out/erasure"
}
a_person() { python3 -c 'import json,sys; print(sorted(json.load(open(sys.argv[1]))["people"])[0])' "$W/kept.json"; }
step_13() {
	local who; who=$(a_person)
	must "a person is erased" erase "$who" first
	must "their values are refused, everybody else's read back" ask readback --gone "$who"
	must "a load that still carries them is refused" refused load customer-profile 2026-09-04
	must "the source no longer has them" docker exec scale-ci-source psql -U scaleci -d source -v ON_ERROR_STOP=1 -c "delete from customer_profile where customer_id = $who"
	must "the load then goes through" load customer-profile 2026-09-04
	must "the payments of that day too" load card-txn 2026-09-04
	must "without that person" ask day 2026-09-04 "$payments" $((people - 1))
	must "both vaults are lost" lose
	must "the backup from before the erasure is restored" restore before-erasure
	must "it brings the person back, so the erasure is to be done again" ask readback
	must "the erasure is done again" erase "$who" "again after a restore"
	must "their values are refused again" ask readback --gone "$who"
	echo "one person's key destroyed: their values are refused as gone, 59 others read back, and a load that still carries them is refused. A backup from before it brings them back, as docs/ESTATE.md says; erased again, they are gone again" > "$W/passed"
}

change_kek() {
	local c now; c=$(openssl rand -hex 20); now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	(
		set -e; umask 077
		printf '1:%s' "$(cat "$S/kek")" > "$S/kek-prior"; openssl rand -hex 32 > "$S/kek.new"; mv "$S/kek.new" "$S/kek"; echo 2 > "$S/kek-version"
		"$run" start-keyring
		# The approval of a change of keys: in a deployment a merged pull request with two reviewers. This one is made up, and its names say so.
		cat > "$out/kek-approval.example.json" <<-JSON
			{"Request": {"Vault": "", "From": 1, "To": 2}, "Repository": "example/key-ceremonies", "PullRequest": 2,
			 "Requester": "qualification", "Merged": true, "MergeCommit": "$c",
			 "Approvals": [{"Reviewer": "example-a", "Commit": "$c", "At": "$now"}, {"Reviewer": "example-b", "Commit": "$c", "At": "$now"}]}
		JSON
		keyring rotate -from 1 -authorization "$out/kek-approval.example.json"
		rm "$S/kek-prior"
		"$run" start-keyring
		keyring rotation
	)
}
step_14() {
	local who; who=$(a_person)
	must "the keyring's KEK is changed, and the old one taken away" change_kek
	must "the key that seals Custody's cards is changed, and the old one taken away" in_dir "$CUSTODY_SRC" env ROTATE_OPERATOR=qualification bash deploy/testenv/rotate-dek.sh
	must "Custody is ready" custody_ready
	must "everything reads back under the new keys, and the erased person does not" ask readback --gone "$who"
	must "a backup is made under the new keys" backup new-keys
	must "both vaults are lost" lose
	must "both are restored from that backup" restore new-keys
	must "everything reads back after it, and the erased person does not" ask readback --gone "$who"
	must "loads go on" both 2026-09-05
	must "every card that was known has the token it had" ask day 2026-09-05 "$payments" $((people - 1))
	must "nothing protected is in the lake in the clear" ask nothing-in-clear
	echo "the KEK and the card key changed and the old ones retired: 60 cards and 59 people read back. Both vaults lost again and restored from a backup made under the new keys: the same; the erased person stays erased without doing it again" > "$W/passed"
}

trap '"$run" down >> "$log" 2>&1; rm -rf "$W/secrets" "$W"/another-key* "$W"/backup-* "$W/kept.json"' EXIT
failed=""
for id in 10 11 12 13 14; do
	if [ -n "$failed" ]; then record "$id" "NOT RUN" "step $failed failed"; continue; fi
	rm -f "$W/passed" "$W/why"; began=$(date +%s)
	printf '\n\n==== step %s: %s\n' "$id" "${titles[$id - 10]}" >> "$log"
	("step_$id")
	rc=$?
	if [ $rc -eq 0 ] && [ -s "$W/passed" ]; then
		record "$id" PASS "$(cat "$W/passed") ($(($(date +%s) - began)) s)"
	else
		failed=$id
		# What the services themselves said: they are gone when this ends.
		for c in $(docker ps -a --filter name=^tok- --filter name=^scale-ci- --format '{{.Names}}'); do
			printf '\n--- %s: %s\n' "$c" "$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$c")"; docker logs --tail 25 "$c" 2>&1
		done >> "$log"
		record "$id" FAIL "not so: $(cat "$W/why" 2> /dev/null || echo "the step ended without a word"). See $log"
	fi
done
[ -z "$failed" ]
