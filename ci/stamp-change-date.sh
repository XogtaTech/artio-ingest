#!/bin/sh
# Set every BUSL repository's Change Date to four years from a release date.
#
#   ci/stamp-change-date.sh [YYYY-MM-DD]     default: today
#
# BUSL-1.1 converts the Licensed Work to its Change License on its Change
# Date. The intent here is four years from release — but a Change Date is a
# constant in a file, and a constant does not move with the releases it is
# supposed to be four years ahead of. Left alone it decays: code released a
# year from now would carry three years of protection, code released in 2030
# would carry none, and after the date passes every new release ships already
# converted. Nothing announces that; it is a calendar event in a file nobody
# opens.
#
# So the date is stamped at release time by this script, and checked by
# ci/oss-release-gate.sh, which starts failing when the stamp goes stale.
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
from=${1:-$(date +%F)}

# Four years, by calendar rather than by 1461 days, so a leap year does not
# move the day of the month.
change=$(python3 -c "
import sys
from datetime import date
y, m, d = map(int, sys.argv[1].split('-'))
# 29 February plus four years is 29 February; every other day is itself.
try:
    print(date(y + 4, m, d))
except ValueError:
    print(date(y + 4, m, d - 1))
" "$from")

echo "release $from -> Change Date $change"

for r in artio-ingest artio-etl artio-dr xogtatech-site artio-keyring artio-custody artio-orchestra; do
	f="$root/$r/LICENSE"
	[ -f "$f" ] || { echo "  skip  $r (no LICENSE)"; continue; }
	grep -q '^Change Date:' "$f" || { echo "  skip  $r (not BUSL)"; continue; }
	was=$(grep -m1 '^Change Date:' "$f" | sed 's/^Change Date: *//')
	# The column the value sits in is part of the licence's layout, so it is
	# rebuilt rather than substituted into.
	tmp=$(mktemp)
	sed "s|^Change Date:.*|Change Date:          $change|" "$f" > "$tmp" && mv "$tmp" "$f"
	if [ "$was" = "$change" ]; then
		echo "  ok    $r already $change"
	else
		echo "  set   $r $was -> $change"
	fi
done

echo
echo "Commit these with the release. A Change Date that is not in the commit"
echo "the tag points at is not the date that version was published under."
