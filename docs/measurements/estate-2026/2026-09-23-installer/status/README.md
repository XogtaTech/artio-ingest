# Agent status

One TSV per agent, appended to, never rewritten:

    phase<TAB>state<TAB>utc<TAB>note

`state` is `started`, `done` or `failed`. A failed line carries the reason and
the agent stops there — a box that half-installed is evidence; a box that has
been poked at afterwards is not.

    printf 'P1\tdone\t%s\t%s\n' "$(date -u +%FT%TZ)" "keyring pair synchronous" >> estate-status/A1.tsv
