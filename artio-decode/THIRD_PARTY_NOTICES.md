# Third-party notices

## Direct dependencies

| Module | Version | Licence | Used for |
|---|---|---|---|
| `github.com/xogtatech/gomainframe` | v1.0.4 | Apache-2.0 | copybook parsing, EBCDIC decode, record framing |
| `github.com/apache/arrow-go/v18` | v18.6.0 | Apache-2.0 | the Arrow arrays this package produces |

Both are Apache-2.0, the same licence as this package.

## Reference data

EBCDIC code-page mappings reach this package through gomainframe and are
derived from authoritative, permissively licensed references: the
`golang.org/x/text` charmaps, the Compart character-set tables
(https://www.compart.com/en/unicode/charsets), and ICU `.ucm` mapping files
under the Unicode licence. Character mappings are factual data; no code was
taken.

## What this file is not

A transitive audit. `arrow-go` brings a substantial tree of its own —
compression codecs, flatbuffers, gRPC — all permissive at the versions pinned
in `go.mod` today. `go mod graph` is the authority on the full set.
