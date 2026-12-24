# How the platform is licensed

Every repository of the platform is public, in one of two tiers. This page says which tier a
part is in and why; each repository's `LICENSE` is the authority.

## The rule

**Open what people build *with*. Charge for what people build *on*.**

A connector interface, a copybook decoder, a SASL transport: a customer has to
understand and extend these to get value out of the platform, and opening them
removes friction. The engines, the control plane and the key custody are what
the platform *is*. Their source is there to read, run and test, and larger
organisations pay to use it in production.

## Open: Apache-2.0

| Repository | What it is |
|---|---|
| `gomainframe` | COBOL copybook parsing, EBCDIC and packed-decimal decode, record framing |
| `mainframeconv` | The conversion library and command on top of `gomainframe` |
| `thriftsasl` | Thrift's SASL transport with Kerberos, no cgo |
| `artio-connect` | The `Source` contract a connector implements, and its conformance suite |
| `artio-hana`, `artio-connector-mongodb` | The SAP HANA and MongoDB connectors |
| `avroguard` | Checks around Avro decoding. It uses `avro`, the fork of hamba/avro, which keeps its upstream MIT licence |

One module of this repository is in this tier too: `artio-decode`, with its own
`LICENSE` and `NOTICE`.

## Source-available: Business Source License 1.1

`artio-ingest` (all of it but `artio-decode`), `artio-etl`, `artio-dr`,
`artio-orchestra`, `artio-custody` and `artio-keyring`.

- **Development, testing and evaluation:** anyone.
- **Production:** free for an organisation that, with its affiliates, has fewer
  than 50 employees and less than US$50 million in annual gross revenue. Any
  other production use needs a commercial licence.
- **Never under the grant:** offering the software to third parties as a hosted
  or managed service whose primary value is its functionality.

Each version converts to Apache-2.0 four years after it is first made publicly
available. The `LICENSE` states the date that way, per version, so a new
release always carries its own four years.

## What moving a component between tiers requires

1. Change `LICENSE`, and `NOTICE` if the copyright statement moves with it.
2. An open module needs `CONTRIBUTING.md`, `SECURITY.md`, a
   `THIRD_PARTY_NOTICES.md` naming every direct dependency, and no `replace`
   directives: a published module with one cannot be built by anybody.
3. Check the dependency direction. An open module may not require a
   source-available one. The reverse is fine.

Relicensing is not retroactive: a version already published under BUSL stays
under BUSL until it converts, and opening a repository opens it from that
commit forward.
