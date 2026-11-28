# 1. Two kinds of identity, named apart

Accepted, 2026-09-08.

## Context

The platform mints identifiers in several places and had been calling all of
them the same thing.

Three schemes named a run. artio-etl minted a UUIDv7, which its run-manifest
schema requires because both UUIDv7 and ULID sort by creation time as strings
and let an API page runs in order without a second sort. Artio Orchestra used the
schedule instance's own id. artio-run made `"artio-run-"` followed by twelve
bytes of a SHA-256 over the contract name and the start time — not a UUID, not
sortable, and not the shape anything else used. artio-run also minted a
*second* id, a UUIDv4, for OpenLineage, so one execution had two names and
neither was the one its neighbours knew it by.

Then a fourth thing appeared. The loader's replay guard was keyed on the
SHA-256 of the input manifest file, which identifies a run rather than a
batch: two extractions of one window differ in `started_at` and in the run id
inside the output path, so they hash differently, and a rerun after a lost
response loaded the same rows twice. The fix was a batch key derived from the
window — table, mode, predecessor manifest, watermark, row count — and with it
the platform had two ideas of identity in one commit without a word
distinguishing them.

## Decision

There are two kinds of identity and they are never used for each other's job.

**A run id names an execution.** It is a UUIDv7 everywhere: artio-run,
artio-etl and Artio Orchestra. It is opaque, it sorts by creation time, and a retry of
the same work has a different one. It is what a log line, a metric label, a
run manifest and an OpenLineage event carry, because those answer "which
attempt was this".

**A batch key names the work.** It is derived from the content or the window,
never from the run: the same batch extracted twice yields the same key. It is
what every idempotence guard matches on, because those answer "has this
already been done".

Neither substitutes for the other. An idempotence guard keyed on a run id
never matches a retry — that was the bug. A log line keyed on a batch key
cannot tell two attempts apart — that would be the bug in the other direction.

## Consequences

artio-run mints one UUIDv7 per run and uses it as both its native run id and
its OpenLineage run id. `${run.id}` in a contract therefore changes shape, from
`artio-run-` plus twenty-four hex characters to a thirty-six character UUID. A
contract that writes it into a column writes a longer value; nothing joins on
it and no two runs ever shared one, so nothing that was comparable stops being
comparable.

Where a batch has no natural window — a load with no watermark — there is no
batch key, and the file digest remains the only guard. That is narrower rather
than invented: it catches a retried step and not a rerun, and inmanifest says
so where it computes the key.

Artio Orchestra's `schedule_instance_id` is already a UUID and is the run id for work it
dispatches. Nothing is renamed there; what changes is that the shape is now
the same one everywhere, so an incident can be followed across the three
without a mapping table.
