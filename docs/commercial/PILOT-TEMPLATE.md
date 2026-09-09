# Pricing, support and the first engagement

**Every figure in this document is a decision, and none of them has been made.**

The structure is here because the shape is the part engineering can supply. The
numbers are commitments, and a commitment invented to fill a template reads
exactly like one somebody intended to keep. That distinction matters most in the
place it is least visible: a support response time nobody chose is discovered
during an incident, which is the worst possible moment to find out it was a
placeholder.

Each `DECIDE:` below marks something that needs an owner.

## Pricing

**DECIDE: the metric.** What the customer is charged for. The platform already
meters, into every run manifest:

- rows read and rows written, per run
- bytes landed
- run duration
- pipelines and destinations configured

Any of those can be a metric. Which one is a commercial question — a per-row
price scales with the customer's business, a per-pipeline price is predictable
for them and does not, and the choice says more about the relationship than
about the software.

**DECIDE: the number.**

**DECIDE: two worked examples**, one small and one large, showing what a real
workload costs. Worked examples are what makes a price legible; a rate card on
its own is not.

## Support

**DECIDE: hours.** Business hours in which time zones, or follow-the-sun.

**DECIDE: response commitments**, by severity, and what each severity means.
"Data is wrong" and "a pipeline is stopped" are different emergencies — the
runbook says so, and a severity scale should agree with it.

**DECIDE: escalation.** Who is reached, how, and what happens when they are not.

**DECIDE: exclusions.** What is not supported. The honest list starts from
`qualification/PROFILE.md`'s "outside the profile" section, which already names
Snowflake and Databricks as readers, the native-driver extractors and multi-host
orchestration.

The constraint worth holding: promise only what can be sustained by the people
who exist. An exclusion is not a weakness; an unmet commitment is.

## The first engagement

**DECIDE: scope.** Fixed, and small enough to finish.

**Prerequisites** — these are engineering facts, not decisions, and are ready:

- the estate as four sibling repositories, and a Go toolchain (`docs/INSTALL.md`)
- a cluster, a namespace, a reachable image, egress (`qualification/REQUIREMENTS.md`)
- Vault, with the secrets the contract references (same document)
- a source database, an object store and a catalog

**Deliverables — DECIDE**, though the qualification exercise is the natural
shape: a working pipeline for a real feed, plus the evidence report.

**Acceptance criteria.** The qualification exercise is close to a ready-made
answer. Seven named steps, a pass or fail each, an evidence report, and a
verdict that is INCOMPLETE rather than PASS while any step has not run. A pilot
whose acceptance criteria are "install it and run the exercise against your own
data" is unusually falsifiable, which is a good thing to be able to offer.

**DECIDE: duration and exit terms.** What happens if it fails, what the customer
keeps, and what it costs them to stop.

## What is already answerable

Two of the six buyer questions do not need a decision — see `ASSESSMENT.md`.
"What am I buying" is `OFFERING.md`; "why this instead of alternatives" is that
document's table of claims and where each is checked. "How do I deploy and
operate it" is `docs/INSTALL.md`, `qualification/REQUIREMENTS.md` and
`docs/RUNBOOK.md`, with sizing still thin.

The three above are the ones that need somebody with the authority to commit.
