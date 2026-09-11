# snook-hana

Reads SAP HANA tables and queries through the published connector contract.

```go
import _ "github.com/XogtaTech/snook-hana"   // registers itself as "hana"
```

```yaml
source:
  kind: hana
  location: SAPABAP1.BKPF
  options:
    host: hana.example.com:30015
    user: SNOOK_READER
  credential: vault:secret/data/hana#password
```

Or a query, for the delta reads that are most of what anyone wants from HANA:

```yaml
source:
  kind: hana
  options:
    host: hana.example.com:30015
    user: SNOOK_READER
    query: SELECT BUKRS, BELNR, WRBTR, BUDAT FROM SAPABAP1.BKPF WHERE CPUDT >= '20260901'
  credential: vault:secret/data/hana#password
```

## Options

| | |
|---|---|
| `host` | `host:port` of the index server. Required. |
| `user` | Database user. Required. |
| `query` | A SELECT to run instead of reading a table whole. |
| `schema` | Default schema for an unqualified query. |
| `tls` | `off` to disable verification. Anything else, including unset, keeps TLS. |
| `tls_server_name` | When the certificate names something other than the host dialled. |
| `fetch_size` | Rows per round trip. go-hdb's default otherwise. |

The password arrives as a credential reference the platform resolves. This
connector never sees the reference, never logs the value, and does not retain
it past `Open`.

## How values arrive

Every value is text — the contract's rule, and the right one: typing belongs
to a schema a person agreed to, not to whatever a sample of rows suggested.

| HANA | as text |
|---|---|
| `NULL` | absent (`present[i]` false), which becomes a NULL downstream |
| `''` | present, empty — a *different* thing from NULL, and kept different |
| `DECIMAL(p,s)` | the digits, at the scale the column declares: `1234.50`, not `1234.5` |
| `DATE`, `DAYDATE` | `2026-09-11` |
| `TIME`, `SECONDTIME` | `14:30:05` |
| `TIMESTAMP`, `SECONDDATE`, `LONGDATE` | RFC 3339 with nanoseconds |
| `BLOB`, `VARBINARY`, `ST_GEOMETRY` | uppercase hex |
| `NCLOB`, `NVARCHAR`, `VARCHAR` | as they are |

## A table name is validated; a query is not

`location` is interpolated into `SELECT * FROM …`, and no SQL dialect has a
placeholder for an identifier — so it is either validated or it is an
injection, and it is the field somebody fills in from a form. It must match a
plain HANA identifier, optionally schema-qualified. Anything else is refused
and pointed at `options.query`.

`options.query` is taken as written. Whoever authored the contract is trusted
with SQL; refusing would make the connector useless for the reads that matter.

## Status

**Contract-conformant. Not yet field-proven.**

The conformance suite and every unit test run against a scripted
`database/sql` driver, which covers everything between `database/sql` and the
contract and none of the wire protocol. `live_test.go` runs the same fixtures
against a real instance and is skipped unless `SNOOK_HANA_HOST`,
`SNOOK_HANA_USER` and `SNOOK_HANA_PASSWORD` are set. Run it before trusting
this with anything.

```
go test ./...                       # contract conformance, no server needed
SNOOK_HANA_HOST=... SNOOK_HANA_USER=... SNOOK_HANA_PASSWORD=... \
  go test -run TestLive ./...       # against a real HANA
```

## Why this exists twice over

It reads HANA, and it is the test of whether the connector contract is a
contract. A contract only ever implemented by its own authors, for a
tab-separated file, has not been tested. SAP HANA is proprietary, typed,
credentialed, enormous and awkward — which makes it the useful thing to try.

It fitted without changing snook-connect. What it could not express is written
down in [FINDINGS.md](FINDINGS.md), which is the more useful half of this
repository if you are working on the contract rather than on HANA.

## Licence

Apache-2.0. The driver is [SAP's own go-hdb][go-hdb] — pure Go, Apache-2.0,
speaking the HANA SQL Command Network Protocol directly, so there is no cgo
and no proprietary SAP client anywhere in the build.

[go-hdb]: https://github.com/SAP/go-hdb
