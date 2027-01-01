# Operator's runbook

What to do when a pipeline stops. Written for somebody who did not build this
and is looking at a failed run at an inconvenient hour.

`deploy/platform-demo/RUNBOOK.md` is a different document: it is about running
the demo inside one machine's memory. This one is about a pipeline that was
working and is not.

## The first three commands

    artio-run -version                       # which build is this
    ls <state>/<contract>/runs | tail -3     # the last few runs
    cat <state>/<contract>/runs/<ts>/run-state.json

`run.json` is the run manifest — the record of what happened: which steps ran, what each
held, what the DQ checks said. `run-state.json` is where the run's data,
checkpoint and evidence each stand now, with `rows_must_not_be_resent` and a
`guidance` line. A run that was refused before it began has `run-state.json`
alone. Everything below assumes you have open what is there.

## The rule that explains most of what you will see

**A run that cannot prove it is safe to continue stops instead.** Most of the
failures below are that rule firing, not the platform breaking. The pipeline is
usually correct and refusing; the question is what it is refusing about.

The corollary matters when you are under pressure: **re-running is safe**. Every
load is guarded on the batch, so offering the same batch twice does nothing the
second time. You cannot make things worse by running it again, and the guard is
tested — `TestTheRecoveryMatrix` in artio-run exercises the four points a
delivery can fail at.

**The exception is exit code 3.** It means the rows are already in the
destination and only something after them is outstanding. Do not run the
window again; finish what the message names (next section).

**So are reverse runs** (`kind: reverse`). Nothing guards a delivery out of the
lake against a second one. When such a run's `run-state.json` says `incomplete`
or `committed`, look at the destination before you run it again.

**And a mirror that no entry of `catalogs_also` reads.** Its readers see files,
and no guard stands before them. `files_may_lie_in` in `run-state.json` names it.

---

## Exit 3: `run committed: <id> — the rows are in the destination. DO NOT RESEND THEM.`

The data committed; the checkpoint, the evidence or the archive did not.
`run-state.json` says which (`checkpoint`, `evidence`, `archive_error`), the
metric `artio_run_last_data_committed` is 1, and Orchestra shows the run as
failed because the exit was not 0. Do not re-run it and do not resend its rows:
a full-load contract would append them twice.

- **evidence `failed`** — usually the evidence directory was missing,
  read-only or full. Fix that, then deliver the evidence alone:

      artio-run evidence retry <state>/<contract>/runs/<ts> -contract <contract.yaml>

  It moves no data. The contract must be the one the run executed (its digest
  is checked). `-evidence-out` writes the bundle somewhere else.
- **checkpoint `pending`** — the state directory refused the ledger entry or
  `latest`. Make it writable; the next run of the contract records the pending
  checkpoint before reading anything and continues from the committed batch.
- **archive** — `artio-run archive <contract.yaml> -to <dir>` moves the file.

## `cannot tell where <table> continues from ... the local checkpoint cannot be used`

No destination records a watermark, and the local checkpoint
(`<state>/<contract>/latest`) exists and cannot be used: it cannot be read,
it names something that is not a run, the run it names has lost its extract
manifest or the manifest was altered since the run wrote it, or it is missing
beside runs that succeeded. Reading from the
beginning would re-read rows the destination holds, so the run refuses. Fix
the cause the message names — permissions, a restored file, the pointer's
content (`runs/<ts>`, the last run that succeeded) — and run again; it
continues from that run's batch. Only a contract with no successful run at all
reads from the beginning.

## `manifest chain break recorded`

A warning, not a failure: the rows moved. The run could not link its extract
manifest to the previous run's, and `chain` in `run.json` says which run and
why, with the digest that manifest had when it is known.

- `previous_manifest_altered`, `previous_manifest_missing` — somebody or
  something changed or removed a file under `<state>/<contract>/runs`. Find
  out what. A copy whose SHA-256 is the recorded `expected_sha256` is the
  original; put it back as evidence, though the break stays on record.
- `previous_manifest_unverified` — the manifest carries no hash of its own and
  its run recorded none.
- `checkpoint_unusable` — `latest` is missing or damaged. The run has written
  a new one.
- `no_local_history` — the destination was loaded before and this state
  directory is empty: usually a container whose state directory is not on a
  volume.

`artio-extract verify -chain <state>/<contract>` checks every run and exits 1
from then on, because the chain is not whole. The part after the break is
checked by naming its manifests, oldest first, starting with the run that
recorded the break. See
[artio-run's README](../artio-run/README.md#the-manifest-chain).

---

## `MEMORY_BUDGET_EXCEEDED`

The run declared `--memory` and could not stay inside it. The message names the
shape, and the shape decides the remedy:

| Shape | What it means | What helps |
|---|---|---|
| **skew** | One join key carries most of the build side. | More memory. Partitioning cannot separate rows that share a key, so more partitions will not help. |
| **fan-out** | The result is bigger than the budget, on the resident join. | More memory, or a narrower join. The inputs may be small; the matching is what is large. A streaming join does not hold its result and is not refused for its size — what is bounded there is the working set. |
| **an oversized row** | One value exceeds the budget by itself. | More memory. Nothing divides one value. |

The run stopped before writing, so there is nothing to clean up. On the resident
path some memory was held before the refusal — the size of a result is not known
until the rows have matched — so the machine may show a spike that the refusal
then ends. If the machine
genuinely has the room and you want this run to finish over budget, that is
`--permit-over-budget`, and it is a decision to use more of the host than was
allocated rather than a way to make the message go away.

## `SCHEMA DRIFT`

The source's shape no longer matches the contract's. The message lists every
column that differs and how.

This is working as intended and is not usually an emergency: the contract said
`on_drift: fail`, and the run stopped rather than writing a table whose shape
nobody agreed to. Decide whether the change is wanted:

- **Wanted** — regenerate the schema block from a real extract with
  `artio-run scaffold -from-manifest`, review the diff, commit it.
- **Not wanted** — the source changed unexpectedly. The pipeline is telling you
  something upstream moved.

Do not edit the fingerprint by hand to make it pass. It is derived, and a
contract whose fingerprint was edited to match is no longer a check.

## `DQ <check> failed`

A data-quality rule refused the batch — a row count below the floor, a column
outside its accepted values. Nothing was delivered.

The batch is **not** a pending delivery: a rejected batch is not owed to
anybody, and the next run is free to extract the same window again. It will
fail the same check if the data is still wrong, which is correct.

Look at the extract manifest for the run: it carries the row count and every
verdict, so you can see what the check saw.

**One case to recognise before you go looking for a broken source.** On an
incremental contract carrying `row_count_min`, a window with nothing in it —
a genuinely quiet period at the source — extracts zero rows and fails that rule.
Nothing is wrong with the pipeline or the data. Check the destination's
watermark against the source's maximum:

    artio-load watermark -catalog-provider rest -catalog-uri <uri> -table <ns.table>

If they agree, the pipeline is up to date and the rule fired on an empty window.
This is a known tension in what `row_count_min` means on an incremental
contract — `qualification/FINDINGS.md` 15 — and not something you can fix from
the operator's side beyond removing the rule or accepting the noise.

## `DQ <check> could not be evaluated`

`row_count_delta_pct_max` had nothing it could compare against: the previous
run's row count was zero (`zero_baseline`), its manifest is damaged
(`baseline_damaged`), or the checkpoint naming it cannot be used
(`baseline_unreadable`). The verdict is `indeterminate`, never `pass`. With
`on_fail: fail` the run stops before delivering; with `on_fail: warn` it goes
on and records the verdict. A first run reports `not_applicable` and is not
stopped. Repair the baseline, or accept one run with `on_fail: warn`.

## `ROW_COUNT_MISMATCH`

In a flow with no extract step, the files hold another number of rows than the
manifest beside them states. Nothing was committed. Either the delivery is cut
short or the manifest belongs to another file: ask whoever sent them. Do not
edit the manifest to make the numbers agree.

## `cannot tell where <table> has got to: <uri> did not answer`

A destination could not be asked for its watermark. It may be unreachable, the
table may not exist yet, or its `artio-load` may predate the `watermark`
subcommand.

The run stopped before extracting because it could not tell which window to
read. Check the catalog is up and reachable from the host the run is on:

    artio-load watermark -catalog-provider rest -catalog-uri <uri> -table <ns.table>

Exit 0 with two lines is a healthy answer. Exit 0 with no output means the
table exists and has no watermark yet. A non-zero exit prints the reason.

## `the destinations are not at the same watermark`

A contract with mirrors, where the destinations are at different windows and
replaying the last batch did not level them. This is the state a half-finished
fan-out leaves.

The run refuses because extracting now would re-read rows a destination already
holds and append them again. Find out which is behind:

    for uri in <primary> <mirror...>; do
      artio-load watermark -catalog-provider rest -catalog-uri "$uri" -table <ns.table>
    done

Then bring them level. Usually the earlier run's batch is still in its run
directory and can be offered to the destination that missed it; the guard makes
that a no-op anywhere it already landed.

## `ingest manifest missing`

The load step exited without writing its record. If you are running a build
from before 2026-09-09 this is the known bug where an already-applied batch
exited 0 without a manifest — upgrade, and the retry that was failing will
succeed.

On a current build this means the loader died mid-step; its own output above
the failure will say why.

## `MISSING_SIBLING` when packaging a release

Only `release/package.sh` and `release/estate/package-estate.sh` say this: they
build from checkouts of the other repositories beside this one, and the message
names the one that is missing. Installing a release, or building from source
with `docs/install.sh`, needs no sibling checkout.

## The run succeeded and the numbers look wrong

Check the tool versions first:

    artio-run -version && artio-load -version && artio-extract -version

Four binaries reporting different versions is a partial upgrade, and that is a
real cause of strange behaviour: `artio-run` passes `-business-date` to
`artio-load`, and an older `artio-load` rejects it.

Then read the manifest chain. Every step records what it received and what it
produced, and each links to the one before by hash, so the point where a count
changes is findable rather than guessable.

## `WARNING: outbound HTTP(S) goes through the proxy ...`

`HTTPS_PROXY` (or `HTTP_PROXY`, or the lower-case forms) is set, and every
HTTPS client in artio-run, artio-extract, artio-ship, artio-load and
artio-secrets uses it: Artio's own links (a Vault, Custody, Keyring) and
customer systems (Databricks Unity, the cloud secret stores) alike. The line
names the proxy with any credentials replaced by `REDACTED`, and `NO_PROXY`.
It is printed once per process, and the same redacted value is recorded as
`proxy` in run.json, the extract manifest, the artio-ship manifest and the
ingest manifest (`null` when there was no proxy).

What it means: an https destination is reached through an HTTP CONNECT
tunnel, so the address actually connected to is the proxy's choice. TLS
still runs end to end inside the tunnel and the certificate is verified
against the destination's name with the CA you configured (`VAULT_CACERT`,
`ARTIO_*_CA_FILE`) or the system roots, never against the proxy. A proxy
that terminates TLS fails the handshake.

Always direct, whatever the variables say: loopback, link-local and cloud
metadata (169.254.0.0/16, fe80::/10, `metadata.google.internal`,
`fd00:ec2::254`, `fd00:ec2::23`) and the in-cluster Kubernetes API
(`KUBERNETES_SERVICE_HOST`, `kubernetes.default.svc`). Anything else that
must not go through the proxy goes in `NO_PROXY`: host names (a name matches
its subdomains too; a leading `.` or `*.` matches only subdomains), IP
addresses, CIDR ranges, a name or address with `:port` (that port only), or
`*`. The full rule, and the test vectors every Artio implementation passes,
is [PROXY.md](PROXY.md).

A value that is not usable stops the program before any connection, naming
the variable: a proxy URL with a bad port, a path or a scheme this runtime
cannot reach a proxy over (`HTTPS_PROXY is not a usable proxy URL (...)`);
a `NO_PROXY` entry that is not one of the forms above (`NO_PROXY entry 2 of
3 is not usable (...)`); or an upper-case and a lower-case spelling of one
variable set to different values. A proxy value is not echoed, as it may
carry a password. Fix or unset it.

## When to escalate

Escalate when the data is wrong rather than absent. A stopped pipeline is
recoverable and the platform is built to stop; a table with duplicated or
missing rows is neither, and the manifest chain is what an investigation will
need. Keep the state directory. `artio-extract verify -chain
<state>/<contract>` says whether its manifests are the ones the runs wrote.

## What this runbook does not cover

Named so nobody goes looking:

- Kubernetes-specific failures beyond the pipeline's own — pod scheduling,
  image pulls, RBAC. See `qualification/REQUIREMENTS.md` for what the platform
  needs from a cluster.
- Vault operation. The platform reads secrets; it does not manage them.
- The native-driver extractors (DB2, ODBC), which need a vendor C library and
  are not part of the qualified profile.
