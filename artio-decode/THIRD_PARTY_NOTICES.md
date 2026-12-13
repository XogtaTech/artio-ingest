# Third-party notices

## Direct dependencies

| Module | Version | Licence | Used for |
|---|---|---|---|
| `github.com/xogtatech/mainframeconv` | pseudo-version in `go.mod` | Apache-2.0 | the conversion: options, Arrow schema, Parquet writers, sharding |
| `github.com/xogtatech/gomainframe` | v1.3.0 | Apache-2.0 | copybook parsing, EBCDIC decode, record framing (`-emit json`) |
| `github.com/xogtatech/artio-ingest/artio-legacyenv` | pseudo-version in `go.mod` | Apache-2.0 | honours the old `SNOOK_*` environment names |

All are Apache-2.0, the same licence as this package.

mainframeconv brings Apache Arrow for Go (`github.com/apache/arrow-go/v18`,
Apache-2.0, held at v18.9.0 here), goavro (Apache-2.0) and klauspost/compress
(BSD-3-Clause). Its remote storage backends (the AWS and Azure SDKs, HDFS and
gokrb5) are separate packages that this command does not import, so they are
not linked into the binary.

## Reference data

EBCDIC code-page mappings reach this package through gomainframe. The control
range (0x00-0x3F), cp037, cp1047 and cp1140 come from `golang.org/x/text`'s
charmaps (BSD-3-Clause). The printable range (0x40-0xFF) of cp273, cp277,
cp278, cp280, cp284, cp285, cp297, cp500, cp871 and cp1141-cp1149 is generated
from ICU's `.ucm` mapping files (IBM's CDRA mappings, ICU release-79.1), which
carry "Copyright (C) 2016 and later: Unicode, Inc. and others" and "Copyright
(C) 1995-2002, International Business Machines Corporation and others. All
Rights Reserved." and are used under the Unicode License v3. gomainframe's
NOTICE reproduces the licence text; so does the repository's top-level
`THIRD_PARTY_NOTICES.md`.

## What this file is not

A transitive audit. `arrow-go` brings a substantial tree
of its own — compression codecs (brotli, lz4, snappy, zstd) and flatbuffers — all permissive at
the versions pinned in `go.mod` today. `go mod graph` is the authority on the full set.
