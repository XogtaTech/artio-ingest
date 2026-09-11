# What building this found out about the contract

snook-hana exists to answer a question: can a real, awkward, commercially
important source be written against the published connector contract without
changing it? A contract that has only ever been implemented by its own authors,
for a tab-separated file, has not been tested.

**Short answer: yes.** The contract expressed SAP HANA without a single change
to snook-connect. That is the result worth leading with, because the failure
mode being checked for was "the interface only fits the sources it was
extracted from".

Below is what fitted, what did not, and what the port changed about this
connector rather than about the contract.

## What the contract got right

**`present[]` generalises further than it was designed to.** It was invented
for JSONL, where an object can omit a key. A relational source has no concept
of a missing column — every row has every column — so the expectation was that
HANA would set `present[i]` true throughout, as CSV does, and the slice would
be dead weight.

It is the opposite. SQL NULL and `''` are different values, and the contract
already says an absent field becomes a NULL downstream while an empty one
becomes an empty string. That is *exactly* the distinction HANA is drawing.
Mapping NULL to absent was the obvious implementation and it was right first
time. Collapsing them, which is what a two-valued contract would have forced,
turns every NULL NVARCHAR in an SAP system into an empty string with nothing
downstream able to tell which it was.

**`Options` as a free map earned itself.** This connector needs host, user,
query, schema, tls, tls_server_name and fetch_size. Under a struct of named
fields, every one of those would have been a change to the SDK — which is to
say, a new version of the platform before anybody could read a HANA table with
a non-default certificate name.

**`Credential` as a func is the right shape.** It is called once, the value
never leaves `Open`, and nothing retains it. A connector that does not need one
never causes a vault round trip.

**The conformance suite is not ceremony.** Sticky EOF, Close-twice,
Close-after-EOF and cancellation were all constraints this connector had to be
written to satisfy rather than things it satisfied by accident. Sticky EOF in
particular: without it a platform retry after a mid-stream network error would
silently re-read from the start and double a load.

## What the contract cannot express

These are real gaps. None of them blocked this connector; all of them cost it
something.

### 1. Column types are discarded at the boundary

`Columns() []string`. HANA knows every column's type, precision and scale
authoritatively — it is a typed database with a catalog, not a text file — and
the contract throws all of it away so the platform can re-infer downstream what
the source already knew.

This is not theoretical. It produced the one real defect found while writing
this connector. go-hdb returns DECIMAL as `*big.Rat`, which normalises:
`DECIMAL(10,2)` holding `1234.50` arrives as `12345/10`, and a reader that
renders from the value alone writes `"1234.5"`. Every row then disagrees with
the next about how many places the column has — from a type that exists to fix
exactly that. The fix was to read the declared scale from
`ColumnTypes().DecimalSize()`, which the connector uses internally and then
cannot pass on.

For a file source, inference is unavoidable and the contract's position is
correct. For a relational source it is a regression: the platform will infer,
from sampled text, a type the source could have stated.

**Suggested for contract v2:** an optional `Typed` interface a connector may
also satisfy, reporting a declared type per column. Optional, so no existing
connector breaks, and so the platform's inference remains the default.

### 2. Nothing can be pushed down

No predicate, no projection, no row limit. `SELECT *` against an SAP table is
not a viable default — BSEG is routinely billions of rows — so this connector
takes `options.query` and lets the contract author write SQL.

That works and is the right escape hatch, but it has a cost the platform pays:
a query is an opaque string. The platform cannot know which columns were
selected, cannot construct an incremental read generically, and lineage records
"a query" rather than a table and a predicate.

**Suggested for contract v2:** an optional interface for projection and a
bounded row count, which most sources can honour and the rest can ignore.

### 3. There is no restart point

A run that fails at row forty million restarts at zero. The contract has no
notion of a cursor a connector could resume from, and for a source where a full
read is measured in hours that is the difference between a retry and a
re-extraction.

This is the gap that will hurt first in production.

### 4. No metadata discovery

A connector cannot answer "what tables exist here". The authoring UI can offer
a file picker because the platform knows about files; it cannot offer a table
picker for HANA, so somebody types `SAPABAP1.BSEG` into a box and finds out
whether it was right when the run fails.

### 5. The contract states obligations about credentials but not about errors

`Config` documents that a connector must not log a credential, must not put it
in an error, and must not retain it. Good — but nothing in the contract or the
suite checks it, and the obligation is easy to breach without meaning to: a
DSN carries the password, and a driver that echoes what it was given turns a
typo in a hostname into a disclosure in whatever log catches it.

This connector scrubs, and has a test that fails if it stops. That should be a
conformance check rather than something each connector author remembers.

**Suggested for the suite:** a fixture whose credential is a known sentinel,
and an assertion that the sentinel appears in no error returned by `Open` or
`Next`.

## What this connector had to get right that the contract does not mention

- **A table name is not a bind parameter.** No SQL dialect has a placeholder
  for an identifier, so `Location` interpolated into a SELECT is either
  validated or it is an injection — and `Location` is a field somebody fills in
  from a form. It is validated against a HANA identifier pattern; anything else
  is refused and pointed at `options.query`.
- **Passwords contain `@` and `/`.** Routinely, in SAP estates. A DSN built by
  concatenation points at a different host when one arrives.
- **Sessions are what a HANA administrator counts.** The pool is pinned to one
  connection: a source is read by one goroutine in order, and a pool that opens
  five costs five sessions per pipeline for nothing.
- **BLOBs are hex.** A binary column pasted raw into a text pipeline is not
  recoverable and may not be valid UTF-8.

## What is not proven

The conformance suite and every test here run against a scripted
`database/sql` driver, not against HANA. That covers everything between
`database/sql` and the contract — NULL handling, value formatting, EOF, Close,
cancellation — and covers none of the wire protocol, the DSN as go-hdb parses
it, or HANA's own type names as they actually arrive.

`live_test.go` runs the same fixtures against a real instance and is skipped
unless `SNOOK_HANA_DSN` is set. Until that has been run against an actual HANA,
this connector is contract-conformant and not yet field-proven, and the README
says so.
