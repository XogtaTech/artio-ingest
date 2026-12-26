#!/bin/sh
# A question that fails is no answer. A pipe hides that it failed, as the shell sees only how the last command
# of it ended: "$(vault_sql ... | sort)" is empty and well when the database was not there. So in lib.sh and in estate.sh
# no question to a database or a host stands before a pipe. Its answer goes into a variable or a file, is
# checked, and is worked on after that.
#
#   release/estate/test/failed-questions-test.sh [<file>...]
#
# Needs python3.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
[ $# != 0 ] || set -- "$HERE/../lib.sh" "$HERE/../estate.sh"
python3 -I - "$@" <<'PY'
import re
import sys

ASKS = "kd_q|kd_rows|kd_targets|kd_other|kd_su|kd_ask|kd_ask_vault|vault_sql|local_db|cus_db|vault_db|ask_side|side|answer|q|psql|said|promote_on|pg_facts|facts"
# What stands before a pipe all the same, and why that is no harm.
MAY = {
    'q "SHOW listen_addresses" | tr': "without an answer the setting is written that is wanted",
    "ACT=facts | grep -qx kind=standby": "without an answer nothing is turned back, and it says how to go on",
    "echo xogta-answer; cut -d' ' -f1 $(lent)/owner": "the lock is known by its checksum, which is asked for before and checked",
}
asked = re.compile(r"(?:^|[;&|({!]|\$\(|\bif|\bwhile|\buntil|\bthen|\bdo|\belse)\s*(?:" + ASKS + r")(?=\s)")


def pipes(line):
    """The commands of a line that are followed by a pipe, from where each begins."""
    start, quote, i, stack = 0, "", 0, []
    while i < len(line):
        c = line[i]
        if c == "\\":
            i += 2
            continue
        if line.startswith("$(", i) and quote != "'":
            stack.append((start, quote))
            start, quote = i + 2, ""
            i += 2
            continue
        if not quote and c == ")" and stack:
            start, quote = stack.pop()
        elif quote:
            if c == quote:
                quote = ""
        elif c in "\"'":
            quote = c
        elif line.startswith("||", i) or line.startswith("&&", i):
            start = i + 2
            i += 2
            continue
        elif c == "|":
            yield line[start:i]
            start = i + 1
        elif c in ";{(":
            start = i + 1
        i += 1


bad = 0
for name in sys.argv[1:]:
    with open(name, encoding="utf-8") as text:
        for number, line in enumerate(text, 1):
            if line.lstrip().startswith("#"):
                continue
            for command in pipes(line.rstrip("\n")):
                if asked.search(command) and not any(m in line for m in MAY):
                    print(f"FAIL {name.rsplit('/', 1)[-1]}:{number}: a question before a pipe: {command.strip()[:140]}")
                    bad += 1
if bad:
    sys.exit(1)
print("ok   no question to a database or a host stands before a pipe")
PY
