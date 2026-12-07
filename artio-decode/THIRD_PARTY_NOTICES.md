# Third-party notices

## Direct dependencies

| Module | Version | Licence | Used for |
|---|---|---|---|
| `github.com/xogtatech/mainframeconv` | pseudo-version in `go.mod` | Apache-2.0 | the conversion: options, Arrow schema, Parquet writers, sharding |
| `github.com/xogtatech/gomainframe` | v1.1.0 | Apache-2.0 | copybook parsing, EBCDIC decode, record framing (`-emit json`) |
| `github.com/xogtatech/artio-ingest/artio-legacyenv` | pseudo-version in `go.mod` | Apache-2.0 | honours the old `SNOOK_*` environment names |

All are Apache-2.0, the same licence as this package.

mainframeconv brings Apache Arrow for Go (`github.com/apache/arrow-go/v18`,
Apache-2.0, held at v18.6.0 here), goavro (Apache-2.0), klauspost/compress
(BSD-3-Clause), and the clients its storage layer reads and writes remote
inputs and outputs with: the AWS SDK for Go v2 (Apache-2.0), the Azure SDK
for Go and MSAL (MIT), colinmarc/hdfs (MIT) and gokrb5 (Apache-2.0).

## Reference data

EBCDIC code-page mappings reach this package through gomainframe and are
derived from authoritative, permissively licensed references: the
`golang.org/x/text` charmaps, the Compart character-set tables
(https://www.compart.com/en/unicode/charsets), and ICU `.ucm` mapping files
under the Unicode licence. Character mappings are factual data; no code was
taken.

## What this file is not

A transitive audit. `arrow-go` and the storage SDKs bring substantial trees
of their own — compression codecs, flatbuffers, gRPC, JWT — all permissive at
the versions pinned in `go.mod` today. `go mod graph` is the authority on the full set.
