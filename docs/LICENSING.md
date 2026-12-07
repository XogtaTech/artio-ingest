# How the estate is licensed

Twelve repositories, three tiers, one rule for deciding which tier something
belongs in. The tiers are enforced by `ci/oss-release-gate.sh`, which is the
reason this document is worth reading: the split is checked, not asserted.

## The rule

**Open what people build *with*. Charge for what people build *on*.**

A connector interface, a copybook decoder, a SASL transport — these are things
a customer has to understand and extend to get value out of the platform, and
every hour they spend reimplementing one is an hour they are not buying
anything. Opening them costs no revenue and removes friction.

The engine, the control plane, the key custody — these are what the platform
*is*. A competitor with those has the product.

Where a component sits is a commercial decision, so it is written down here as
data rather than left to whoever last edited a `LICENSE` file.

## Open — Apache-2.0

| Repository | What it is | Why it is open |
|---|---|---|
| `mainframego` | COBOL copybook parsing, EBCDIC and packed-decimal decode, record framing. Pure Go, one dependency. | The hardest part of mainframe ingestion, and the part every competitor already has in some form. Being the implementation people reach for is worth more than keeping it. |
| `thriftsasl` | Thrift's SASL transport with Kerberos, no cgo. | It exists because Go's Thrift runtime lacks it. Nobody buys a SASL transport; people do notice who wrote the one they use. |
| `mainframeconv` | The conversion CLI on top of `mainframego`. | The tool that makes the library obviously useful. Drives adoption of the decoder hard. |
| `artio-connect` | The `Source` contract a connector implements, and the conformance suite that decides whether it has. | The extension point. A plugin API nobody can read is not an extension point, and a connector somebody writes for us is a customer we did not have to build for. |
| `artio-decode` | The mainframe-to-Parquet command over `mainframeconv`, whose packages (records to Arrow) it used to fork and now imports. | Most connector authors need decoding before they need anything else. Open here is what makes `artio-connect` useful on day one. |

## Source-available — BUSL-1.1

`artio`, `artio-etl`, `artio-dr`, `xogtatech-site`.

Readable, runnable in production for any internal purpose at any scale. What
the Additional Use Grant forbids is offering the licensed work to third
parties as a hosted service whose primary value is the work itself — the one
thing that would take the revenue.

Each converts to Apache-2.0 four years after its release. See below; that part
is easy to get wrong.

## Closed

`keyring`, `artio-custody`, `artio-orchestra`.

Not published in any form. The first two hold key custody and tokenization —
where the security argument is the product, and where source-available buys
scrutiny we would rather arrange deliberately than receive. `artio-orchestra` is the
control plane, and it is a paid option in its own right.

## The Change Date is per release, not a constant

BUSL-1.1 converts the licensed work to Apache-2.0 on its Change Date. The
policy is **four years after release**, and expressing that as a fixed date in
a file gets it wrong the moment the file stops being edited:

| A release made on | Under a fixed Change Date of 2030-08-31 |
|---|---|
| 2026-09-01 | 4.0 years of protection |
| 2027-09-01 | 3.0 years |
| 2029-09-01 | 1.0 years |
| 2030-09-01 | **converts on release — none** |

Nothing announces that. It is a calendar event in a file nobody opens, and
after the date passes every new release ships already converted.

So `ci/stamp-change-date.sh` sets the date to four years from the release
being cut, the release commit carries it, and `ci/oss-release-gate.sh` fails
when the stamp drifts outside three-to-four years. A repository that has not
been released in a year starts failing, which is the point: the signal arrives
before the next release rather than after.

## What moving a component between tiers requires

1. Change `LICENSE`, and `NOTICE` if the copyright statement moves with it.
2. Update the tier lists at the top of `ci/oss-release-gate.sh`.
3. Run the gate. Opening something pulls in `CONTRIBUTING.md`, `SECURITY.md`,
   `THIRD_PARTY_NOTICES.md` naming every direct dependency, and no `replace`
   directives — a published module with one cannot be built by anybody.
4. Check the dependency direction. An open module may not require a closed
   one; the gate refuses it. The reverse is fine and expected.

Relicensing is not retroactive: a version already published under BUSL stays
available under BUSL, and opening a repository opens it from that commit
forward.
