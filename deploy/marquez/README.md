# Marquez — seeing the column lineage

Every `artio-run` run emits OpenLineage events carrying a **column-level lineage
facet**: for each output column, which input column it came from and whether it
was masked on the way. This directory stands up [Marquez](https://marquezproject.ai)
so you can look at it.

```
./deploy/marquez/marquez.sh up          # also: status, down
./deploy/marquez/replay.sh deploy/marquez/example-bundle.json
open http://localhost:3000
```

`marquez.sh` uses plain `docker run` — the Compose plugin is not installed on the
development machine, and the vault repository already builds its Postgres and DR
topologies the same way. `docker-compose.yml` is kept for environments that do
have the plugin, but **`marquez.sh` is the path that has actually been run**.

The Marquez images are **linux/amd64 only**. Where Docker is of another kind, as
on a Mac with Apple silicon, `marquez.sh` puts the programs in them on a Java and
a Node of that kind (`native.Dockerfile`), so it needs no emulation.

`example-bundle.json` is a worked example. It is a copy of
`artio-run/internal/governance/testdata/example-bundle.json`, which
`TestWriteExampleBundle` regenerates and fails on when stale, so the emitted
shape cannot drift from it; when that file changes, copy it here again.
`marquez.sh` pins the image version with `MARQUEZ_VERSION` (default 0.51.1,
the same as the compose file).

## Why column lineage is load-bearing here

For most ingestion tools, column lineage is an analyst convenience. For this
platform it is **the evidence**.

The claim is that specific columns were tokenized, in a specific mode, before any
byte left the premises. A per-run artifact naming exactly which output column came
from which input column, and whether it was masked, is that claim in a form a
machine can check and an assessor can read. "card_number is protected" is a
sentence; a lineage edge carrying `masking: true` is evidence.

The facet already has the vocabulary, so nothing bespoke is needed:

| Column mode | `subtype` | `masking` |
|---|---|---|
| `passthrough` | `IDENTITY` | `false` |
| `classified-clear` | `IDENTITY` | `false` |
| `generated` | `TRANSFORMATION` | `false` |
| `vault-token` | `TRANSFORMATION` | **`true`** |
| `fpe` | `TRANSFORMATION` | **`true`** |
| `encrypt` | `TRANSFORMATION` | **`true`** |

The three protected modes mask, for different reasons: a vault token is
irreversible without artio-custody, an FPE ciphertext is irreversible without
the key, a Keyring-encrypted value is ciphertext until that person's key is
destroyed, and none of those is downstream. The `description` says which,
because the distinction matters to an assessor even though the flag is the
same. `classified-clear` is deliberately not masking: the value is readable,
and the mode exists so a classified column is not confused with one nobody
looked at. `generated` has no source column at all. The modes and their
descriptions are in `internal/governance/columnlineage.go`.

A stock Marquez renders this without knowing anything about tokenization.

## Lineage is contract-derived, not measured per run

Worth being clear about, because it changes how to read the facet.

Column lineage here comes from the **contract**, not from the data. Which columns
are tokenized and in which mode is a property of the job definition, so between
contract changes the facet is byte-identical run after run. Source schema drift
does not quietly alter it either: drift on a tokenized column aborts the run for
contract review rather than re-deriving anything.

So it is not rediscovered every run. It is computed from the contract and pinned
by that contract's fingerprint. What every run carries is a **binding** — the
`artioLineage` run facet:

```json
{
  "contractFingerprint": "…",
  "columnLineageDigest": "9ac6198c…",
  "maskedColumns": ["card_number", "sin"],
  "derivedFrom": "contract"
}
```

That is a stronger claim than repetition. Emitting the same facet a thousand times
records a thousand times that the *configuration* said to tokenize; a digest says
**this run used exactly this lineage, and here is the number that proves it**. Two
runs of an unmodified contract share a digest. A run that produced different
lineage cannot hide it, and a digest that disagrees with its contract is a finding
— which repeating the facet verbatim would never have surfaced.

Two tests hold the ends down: the digest must not move on a producer version bump
(or every release would look like a contract change), and it must move when a
column's mode changes (or a silent downgrade from `vault-token` to `fpe` would
pass unnoticed).

The full facet is still emitted on the dataset each run, because that is what
Marquez renders from and it costs almost nothing. The digest is what makes it
*checkable*.

## Pipeline status, in the same UI

The events always carried `eventType`, so Marquez could show that a run finished
or failed. It could not show anything useful about it — a failed run was a red
badge with no reason, sending the reader to the logs, which is precisely what a
status view exists to avoid. Run and job facets were empty.

They are now populated with stock OpenLineage facets, so no second UI is needed:

| Facet | What it gives the status view |
|---|---|
| `nominalTime` | The run's window, shown in the run list |
| `errorMessage` | Which step failed and with what exit code — on `FAIL` only |
| `parent` | The Airflow or Artio Orchestra run that triggered this one, so a failure links back to its schedule |
| `documentation` | A one-line description beside the job |
| `artioLineage` | Masked columns and the lineage binding, readable off the run without walking the dataset graph |

Set `Run.Parent` and `Run.JobDescription` to populate the last two.

## What this is not

**Not the system of record.** Artio Orchestra holds that, with project-scoped OpenLineage
storage and the tamper-evident hash chain. Marquez here answers a narrower
question quickly: did this run emit the lineage it should have, and does the graph
look right?

**Not for a CDE.** The facets carry column *names* and *modes*, never values,
never samples — enforced by construction, since nothing in
`internal/governance/columnlineage.go` has access to a row. But this stack is
unauthenticated. Run it on a laptop or a dev network.

## The failure worth knowing about

Marquez silently drops column lineage whose `inputFields` entries carry no
`transformations` array. The run looks fine, the events post with 201, and the UI
shows nothing — the worst shape of failure, because everything reports success.

`transformations` is therefore always emitted, and a test
(`TestTransformationsAlwaysPresent`) fails if it ever becomes empty. `replay.sh`
also prints which columns the *bundle* says are masked, so you can compare
against what the UI shows rather than trusting one of them.

## Ports

5000 collides with AirPlay Receiver on macOS, so the API is published on **5051**
and the admin port on **5052**; the web UI is on **3000**.

    MARQUEZ_API_PORT=5061 MARQUEZ_WEB_PORT=3001 docker compose -f deploy/marquez/docker-compose.yml up -d
    MARQUEZ_WEB_PORT=3001 ./deploy/marquez/marquez.sh up      # the same variables, plus MARQUEZ_ADMIN_PORT

`replay.sh` reads `MARQUEZ_API_PORT` too, or set `MARQUEZ_URL` outright; it
needs `jq` and `curl`. The platform demo runs the UI on 3001 because Grafana
holds 3000.

## Verified end to end

The stack was brought up and the example bundle replayed. Both events returned
201, and every claim below was read back out of Marquez rather than asserted:

**The 1-1 source-to-target mapping resolved**, from
`/api/v1/column-lineage`:

```
PROD.CARDS:CARD_NUM  ->  warehouse.cards:card_number
PROD.CARDS:SIN       ->  warehouse.cards:sin
PROD.CARDS:BRANCH    ->  warehouse.cards:branch
```

**The masking flag survived the round trip**, from
`/api/v1/namespaces/…/datasets/warehouse.cards`:

```json
{ "type": "DIRECT", "subtype": "TRANSFORMATION", "masking": true,
  "description": "tokenized by artio-custody: replaced with a random 8-byte token, …" }
```

**Run status and the lineage binding are both present**, from the runs endpoint:
state `COMPLETED`, facets `nominalTime` and `artioLineage`, with
`maskedColumns: ["card_number","sin"]`, `derivedFrom: "contract"`, and the digest
`9ac6198c…`.

### One thing worth knowing before you go looking

**`masking` is not on the column-lineage graph endpoint.** `/api/v1/column-lineage`
returns edges as bare `origin`/`destination` pairs with no transformation detail.
The flag and its description live on the **dataset** facet —
`/api/v1/namespaces/{ns}/datasets/{name}` → `.facets.columnLineage`.

So for evidence, read the dataset facet or the governance bundle. The graph
endpoint answers "what connects to what", not "what was done to it", and a
verifier written against the graph endpoint alone would silently find no masking
anywhere.
