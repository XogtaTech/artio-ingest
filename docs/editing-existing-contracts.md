# Editing an existing contract

A plan, not a change. Nothing here is implemented.

Today's role split gave settings to an administrator and left everything else
to an author. That is the right first cut, but it leaves the single most
consequential thing an author does almost unguarded: **editing a contract that
is already running in production.**

## What is actually true today

Three findings, checked against the source.

**Drafts have no owner.** `contracts.Draft` carries a name, a description, a
schema and the authoring detail — and no author, no last-editor, no history.
Any authenticated author may `PUT /v1/drafts/{name}` over anybody else's work.
Nothing records who did.

**Publish overwrites without comparing.** `remotes.publish` fetches the
existing file and puts its SHA in the request:

    if status == 200 and isinstance(existing, dict) and existing.get("sha"):
        body["sha"] = existing["sha"]

That is git's optimistic-concurrency check. It prevents a *lost update* — two
people editing the same contract, one silently losing. It does not look at
**what** changed. Nothing compares the new contract's guarantees against the
ones the live version made.

**The publisher chooses whether their change is reviewed.** `publish` takes
`mode` from the request body — `"push"` commits straight to the configured
branch, `"pr"` opens a pull request. The person making the change decides which.
So "contract changes are reviewed" is, at present, a convention that the
reviewer's subject can opt out of.

Put together: an author opens a live contract, deletes its `tokenization`
block — which `contract.go:544` documents as optional, "a contract may protect
nothing" — publishes with `mode: "push"`, and the next scheduled run writes
raw PII into the lake. No administrator is involved, no review happens, and the
only trace is a git commit that looks like any other.

## Why "make it admin-only" is the wrong fix

The obvious answer is to require an administrator to edit an existing contract.
It should be rejected, for two reasons.

**It stops the normal work.** Editing existing pipelines *is* the job. Sources
add columns, thresholds need tuning, a destination table gets renamed. Routing
all of that through an administrator makes them a queue, and a queue that
receives twenty routine diffs a week approves the twenty-first without reading
it. A gate that manufactures the appearance of review is worse than no gate,
because people rely on it.

**It guards the wrong thing.** The risk is not that a contract changed. It is
that a change *weakened a guarantee*. Adding a column, tightening a DQ rule,
correcting a description — none of those can hurt. Removing masking from a
classified column can. The interesting axis is the content of the diff, not the
identity of the file.

So: **classify the change, not the changer.**

## The proposal

### 1. A guarantee lattice

Name, in one place, every property of a contract that can be weakened, and the
order that makes "weaker" meaningful.

| Property | Ordered strongest → weakest |
|---|---|
| Column protection | `encrypt` / `fpe` → `vault-token` → `pseudonymize` → `mask` → absent |
| Drift policy | `on_drift: fail` → `warn` → absent |
| DQ gate | present and blocking → present and advisory → absent |
| Destination | unchanged catalog and table → changed |
| Tokenization block | present → absent |

A diff is then mechanically classifiable:

- **Tier A — no weakening.** Anything the lattice says is equal or stronger,
  plus description and comment changes. Publishes as it does today.
- **Tier B — behavioural change, no weakening.** New destination table, changed
  watermark column, a new unclassified column. Allowed, but the server forces
  `mode: "pr"` — the caller no longer chooses.
- **Tier C — a weakening.** Anything that moves down the lattice. Refused
  unless explicitly acknowledged, and the acknowledgement needs a role the
  author does not hold.

### 2. Reuse the acknowledgement flow that already exists

`POST /v1/drafts/{name}/acknowledge-downgrade` and the
`downgraded_from` / `downgrade_reason` fields in `licence.py` already implement
exactly this shape, for a different cause: a PCI column that had to be
downgraded because no vault is licensed. It records what it was, why it moved,
and refuses to proceed until both are present.

Tier C is the same interaction with a different trigger — "you chose this"
rather than "the licence forced this". Extend the machinery rather than
inventing a second one: same fields, same refusal, plus the requirement that
the acknowledgement is made by an administrator (or a second author — see
options below).

### 3. Give drafts an owner and an editor trail

Add `created_by`, `updated_by` and `updated_at` to `Draft`, populated from
`request.state.user`. Not an access control — co-editing is normal and should
stay possible — but "who last changed this" is the first question after an
incident and there is currently no answer. It also makes a two-person rule
implementable later without another migration.

### 4. Make it a property of the run, not of the publish path

This is the important one, and the reason to do the rest.

A publish-time gate is a procedure: it holds for contracts that arrive through
the API and not for contracts that arrive any other way. Somebody with commit
access to the contracts repository bypasses it entirely, and so does a restored
backup, a merge, or a hand-edited file. The estate has spent this whole cycle
converting exactly this pattern — a stated rule with no mechanism — into
enforced behaviour, and the same reasoning applies here.

So `artio-run` should refuse a run whose contract weakens the protection posture
of the last successful run of that contract, unless the weakening is
acknowledged in the contract itself. The state directory already holds the
previous run's manifest, so the comparison needs no new storage. The refusal
belongs beside the existing ones (`SCHEMA DRIFT`, `MEMORY_BUDGET_EXCEEDED`),
with a `RUNBOOK.md` entry, and the override — like `--permit-over-budget` —
should be a decision that is recorded in the manifest rather than a flag that
makes a message go away.

With that in place, the API-side gate becomes a courtesy that catches the
mistake early and gives a good error, exactly as the UI's role-awareness is a
courtesy over the server's enforcement. The guarantee lives in the runner.

## Open decisions

Three things I do not think should be decided without you.

**Who may acknowledge a Tier C change?** An administrator is the simplest and
matches today's split. A two-person rule — any author other than the one who
made the change — is stronger against a compromised or malicious account and
does not create the queue that pure admin-approval creates, but it needs the
draft ownership from §3 first. My inclination is the two-person rule for
protection weakening, an administrator for destination changes, on the grounds
that where the data *goes* is a settings-shaped decision and how it is
*protected* is an authoring-shaped one.

**Does an unclassified new column count as Tier B or Tier C?** A column that
the classifier did not flag is not necessarily safe — it may be free text
carrying anything. Treating every new column as a weakening would make routine
schema evolution painful. Treating none of them as one leaves the obvious
evasion: add `notes_2`, copy the PAN into it upstream. I lean towards Tier B
with the classifier's own confidence recorded in the manifest, so an auditor can
find the columns nobody looked at.

**Does this apply per environment?** A contract edited in dev and promoted to
prod is the normal shape, and a weakening that is fine in dev is not fine in
prod. The lattice check probably belongs to the promotion rather than the edit,
which argues for the runtime check in §4 being environment-aware.

## Effort

| Piece | Estimate |
|---|---|
| §1 lattice and diff classifier, with tests | 1 day |
| §2 extend the acknowledgement flow to chosen weakenings | half a day |
| §3 draft ownership and editor trail | 2 hours |
| §4 runtime posture comparison in artio-run | 1–2 days |
| Forcing `mode: "pr"` server-side for Tier B | 2 hours |

§3 and the forced PR mode are worth doing regardless of what is decided about
the rest; they are small, and neither depends on the open questions.

## Related

- `docs/AUTHORIZATION.md` — the role split this sits on top of.
- `docs/preprod-pentest-2026-09-09.md` §15 — the same underlying point from the
  other direction: an author is not a low-privilege user, because a pipeline is
  arbitrary SQL. Contract editing is the second half of that observation.
