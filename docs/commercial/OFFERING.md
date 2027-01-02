# What this is

One statement, in the repository, so that the answer can be checked against the
software rather than only read in marketing copy.

## The offering

**Contract-driven ingestion and transformation into Apache Iceberg, with a
chain of custody over every batch.**

A pipeline is a contract: where the data comes from, what shape it must be,
what protection its columns need, which tables it lands in and what guarantees
those tables must hold. The platform reads the contract, does the work, and
writes a record of what it did that can be checked afterwards.

## Who it is for

An organisation moving batch data — daily feeds, mainframe unloads, database
extracts — into a lake, that has to be able to say afterwards what happened to
a particular row. Regulated industries have that requirement written down;
others discover it during an incident.

## What is distinctive, and how each claim can be checked

Not adjectives. Each of these is a property with something behind it.

| Claim | Where it is checked |
|---|---|
| Money arithmetic is exact, not floating point | `artio-etl/internal/decimal`, and a cross-engine gate that compares decimals without float conversion |
| The Go engine and Spark agree | `artio-etl/docs/CONFORMANCE.md` — 177 cases through both, tolerances stated, mismatches fail the build |
| A declared memory ceiling is enforced, not reported | `docs/SUPPORTED.md`, which states it precisely: which shapes are refused, which are only measured, and that a refusal on the resident path arrives after some memory has been held. The streaming path bounds its working set and lets the result stream past, because it never holds one |
| A rerun does not duplicate rows | The batch guard, and `TestTheRecoveryMatrix` across four failure points |
| The limits are written down | `docs/SUPPORTED.md`, generated from the engine so it cannot drift |
| It has been qualified, and the result is public | `qualification/` — the exercise, the evidence, and eighteen findings including three still open. The current verdict is **INCOMPLETE**: twelve steps pass, none fails, and two have not run on this release: one needs a second person with the runbook, the other a SAP HANA. A qualification that has not finished is not a qualification that has passed |

## What it is not

- **Not a streaming platform.** Bounded batches with a beginning and an end.
- **Not a query engine.** It lands tables; something else reads them.
- **Not a replacement for Spark** at every scale. The conformance gate exists
  because both are expected to be present.
- **Not qualified everywhere.** `qualification/PROFILE.md` states the profile
  that has been, and lists at greater length what has not.

## The fine print, and where it lives

- `docs/SUPPORTED.md` — the execution envelope: operations, decimal precision,
  providers, workload shapes, and which boundaries are enforced rather than
  observed.
- `qualification/PROFILE.md` — the deployment profile that has been qualified.
- `qualification/REQUIREMENTS.md` — what the platform needs from a cluster and
  from Vault.
- `qualification/FINDINGS.md` — what qualification found, including what is
  still open.

A buyer who reads those four knows more about this software's limits than most
vendors will tell them, which is the point of writing them down.
