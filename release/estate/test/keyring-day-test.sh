#!/bin/sh
# The keyring's day, 65 times and more in some minutes: its clean-up, its dump, the 30 days at two
# targets, and the day that the vault states for each erasure.
#
#   release/estate/test/keyring-day-test.sh <artio-keyringd for linux> [<plan>...]
#
# Needs Docker. In one container a real pair of Postgres, the keyring's own program and schema, and
# two targets, each a real sshd. The clock of each is a file. Every day a person is erased before the
# dump and one after it; then keyring-day-look.py opens every dump that is kept, looks for the people's
# wrapped keys in it, and compares. DAYS=<n> for another number of days.
#
#   normal    65 days without trouble: what the 30 days promise, to the day
#   wrong     85 days on many of which something goes wrong: on the way, at a target, with the hosts and
#             the clocks, and with somebody who has the login
#   restore   a restore on day 20 from the dump of day 15
#   fork      a restore on day 7 from the dump of day 3. The dumps of the days between are at one target
#             alone, and that one is away on the day of the restore
#   behind    the newer dumps are at a target that is in no inventory any more, and a failover
#   late      the same, and a restore to a time before the vault knew that target
#   strange   what is no number, time or target in the vault's tables, and links in the place of Postgres's files
#
# BREAK, BREAK_TARGET and BREAK_ESTATE are for sed, on the day's program, the target's and lib.sh: with
# a guard taken out the test has to fail.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
bin=${1:?usage: keyring-day-test.sh <artio-keyringd for linux> [<plan>...]}; shift; [ $# != 0 ] || set -- normal wrong restore fork behind late strange
rc=0
for plan in "$@"; do
	box=$(docker run -d --init --shm-size=1g --cap-add IPC_LOCK --ulimit memlock=-1 ubuntu:24.04 sleep 7200); trap 'docker rm -f -v "$box" >/dev/null' EXIT
	docker cp -q "$HERE/.." "$box:/estate"; docker cp -q "$HERE" "$box:/test"; docker cp -q "$bin" "$box:/artio-keyringd"; docker cp -q "$HERE/../../../docs/ESTATE.md" "$box:/ESTATE.md"
	case $plan in normal ) n=65 ;; wrong ) n=85 ;; restore ) n=55 ;; fork | behind | late ) n=45 ;; strange ) n=3 ;; * ) echo "there is no plan $plan"; exit 1 ;; esac
	docker exec -e PLAN="$plan" -e DAYS="${DAYS:-$n}" -e BREAK="${BREAK:-}" -e BREAK_TARGET="${BREAK_TARGET:-}" -e BREAK_ESTATE="${BREAK_ESTATE:-}" "$box" sh /test/keyring-day-box.sh || rc=1
	docker rm -f -v "$box" >/dev/null; trap - EXIT
done
exit $rc
