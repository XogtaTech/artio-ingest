# Commercial packaging: what is actually there

> **Record, September 2026.** The gaps it lists on the engineering side have been
> closed since: the operator's runbook is [docs/RUNBOOK.md](../RUNBOOK.md) and
> the statement of the offering is
> [docs/commercial/OFFERING.md](../commercial/OFFERING.md).

A 4/10 was quoted for packaging. It was not a fresh review of this material, and
treating it as six points of proven missing work would be wrong in both
directions — some of what it implies is missing exists and is unusually well
evidenced, and some of what is missing is not an engineering gap at all.

This is the reassessment. Each row says what exists, where, and what a buyer
still cannot get.

## The six questions

### What am I buying?

**Partly answered, in the wrong place.** The public site positions it — source-
available data infrastructure, the ETL migration to cloud as the thing blocking
AI work, cheaper to run. The repository does not say it anywhere, so the answer
lives only in marketing copy and cannot be checked against the software.

What *is* checkable, and is stronger than most vendors can offer:
`qualification/PROFILE.md` declares the deployment profile that has been
qualified, and lists at greater length what has not been. `docs/SUPPORTED.md`
states the execution envelope — operations, decimal precision, providers,
workload shapes — and is generated from the engine, so it cannot drift from it.

**Gap:** one bounded statement of the offering, in the repository, that the
profile and the envelope are the fine print of.

### Why this instead of alternatives?

**Answerable now, and was not before this week.** The claim that the Go engine
and Spark agree is no longer an assertion: `artio-etl/docs/CONFORMANCE.md`
describes a gate that runs 177 cases through both and compares exact decimals
and integers without float conversion, with the permitted tolerance stated and
applied to nothing but approximate numbers.

The workload assumptions and limitations are written down rather than implied:
`docs/SUPPORTED.md` names four hostile workload shapes and says which are
refused before memory is held and which are only measured; `qualification/
FINDINGS.md` lists fourteen things the qualification exercise found, three of
them still open.

**Gap:** none of this is written for a buyer. It is written for an engineer, and
a buyer comparison would need the same facts at a different altitude.

### How do I deploy and operate it?

**Deploy: yes. Operate: no.**

Installation is `docs/INSTALL.md` and `docs/install.sh`, and the procedure is
run in a container that has never seen the project as step 1 of the
qualification exercise — so a broken procedure fails a build rather than a
customer. `qualification/REQUIREMENTS.md` states what the platform needs from a
cluster and from Vault. Upgrade and rollback are exercised: step 5 runs the
previous release against tables the current one wrote.

Sizing is thin. The memory budget is a real, enforced ceiling, but nothing
translates a customer's data volume into a number to put in it.

Troubleshooting does not exist. `deploy/platform-demo/RUNBOOK.md` is about
running the demo inside one machine's memory, not about diagnosing a stuck
pipeline. This is also why qualification step 7 — another person resolving a
blocked batch from the runbook — has never run: there is nothing for them to
read.

**Gap:** an operator runbook, and sizing guidance.

### What does it cost?

**Nothing exists.** No pricing metric, no worked example, no cost model.

This is a business decision and not an engineering one. What engineering can
supply is the input a metric would be built on — the platform meters rows,
bytes and run duration into every manifest — and that is available whenever
somebody chooses what to charge for.

### Who supports it?

**Nothing exists.** No hours, no response commitment, no escalation path, no
exclusions.

Also a business decision, and the one where inventing something would do real
harm: a support commitment that cannot be met is worse than none, and nobody
should discover the difference during an incident.

### What is the first engagement?

**Nothing exists.** No pilot scope, prerequisites, deliverables, acceptance
criteria or exit terms.

The nearest thing is the qualification exercise itself, which is close to what a
pilot's acceptance criteria would look like: seven named steps with a pass/fail
each, an evidence report, and a verdict that is INCOMPLETE rather than PASS
while a step has not run.

## The honest summary

Three of the six are engineering questions and are now answerable, with more
evidence behind them than the average vendor has: what the limits are, why it
should be believed, and how to install it. One is half-answered — deployment
yes, operation no. Two are commercial decisions that no amount of engineering
produces.

So the reassessment is not "4/10 confirmed" and not "4/10 refuted". It is that
the score conflated two different kinds of gap. The engineering half has moved a
long way this week and can be shown. The commercial half has not moved at all,
because it was never blocked on the software.

## What is being done here, and what is not

Written as part of this task:

- `RUNBOOK.md` — the operator's runbook, which is the missing engineering
  deliverable and unblocks qualification step 7.
- `OFFERING.md` — the bounded statement of what this is, in the repository,
  with the profile and the envelope as its fine print.

**Not written**, and deliberately: pricing, support terms and pilot terms.
Those are commitments, not documentation. `PILOT-TEMPLATE.md` sets out the
structure each needs and marks every figure as a decision, so the shape is
ready and the numbers are the ones somebody with the authority to make them
puts in. Filling them in from a language model's sense of what is reasonable
would produce a document that reads like a commitment and is not one.
