# snook-decode

A pure-Go library and CLI that writes mainframe records to Apache Parquet.
Parsing, framing, EBCDIC, COBOL, and DB2 decoding come from the published
Apache-2.0 module `github.com/XogtaTech/gomainframe`; snook-decode owns the
Arrow/Parquet schema and batch-writing layer. A single static binary emits
Parquet directly: no Spark, no JVM, runs anywhere.

Part of the xogtatech open-core tooling. Apache-2.0 licensed. The module
path is `github.com/XogtaTech/snook-decode`; the pinned decoder is
`github.com/xogtatech/gomainframe` v1.0.3.

---

## Contents

- [Install](#install) · [Quick start](#quick-start)
- Guides: [CLI](#guide-the-cli) · [Go library](#guide-the-go-library) · [Cookbook](#guide-cookbook)
- Reference: [What it decodes](#gomainframe-decode-support) · [Parquet types](#parquet-type-mapping) · [Record formats](#record-formats) · [Options](#option-reference)
- [Building & releases](#building--cross-platform-releases) · [Code pages](#adding-code-pages) · [Testing](#testing--validation) · [Security](#security--file-permissions) · [Project layout](#project-layout)

---

## Install

```bash
go mod tidy                 # resolves arrow-go/v18 and gomainframe
CGO_ENABLED=0 go build -trimpath -ldflags '-s -w -X main.version=<v>' ./cmd/snook-decode
```

Requires Go 1.25 (per `go.mod`). The result is a single static binary with no
runtime dependencies. Cross-compiling: see [releases](#building--cross-platform-releases).

## Quick start

```bash
# Fixed-length EBCDIC file -> Parquet, using the default US/Canada code page (cp037):
snook-decode -copybook customer.cpy -data customer.dat -out customer.parquet

# Not sure of the record length? Print what the copybook implies:
snook-decode -copybook customer.cpy -reclen-only

# Variable-length (RDW) file in a German code page, zstd-compressed:
snook-decode -copybook cust.cpy -data cust.dat -out cust.parquet -format rdw -codepage cp273 -compression zstd
```

That covers 90% of jobs. The rest of this README is task-oriented guides.

---

## Guide: the CLI

```bash
snook-decode -copybook C -data D -out O [flags]
snook-decode -loadcard C.ctl -data D -out O [flags]      # DB2 UNLOAD, no copybook
```

| Flag | Default | Meaning |
| --- | --- | --- |
| `-copybook` | (required unless `-loadcard`) | Path to the COBOL copybook. |
| `-loadcard` | | Path to a DB2 UNLOAD LOAD control card, the schema source instead of a copybook (see [DB2](#schema-source-copybook-or-db2-unload-no-copybook)). |
| `-data` | (required for convert) | Path to the EBCDIC data file. |
| `-out` | (required for convert) | Output `.parquet` path, or a directory when using `-target-part-mb`/`-shards`. |
| `-reclen-only` | | Print the copybook's implied record length and exit (validate F/FB files). |
| `-emit` | `parquet` | `parquet` writes `-out`; `json` prints decoded rows to stdout (copybook only; honours `-byte-range` and `-limit`, refuses `-index-slice`). |
| `-limit` | `0` | With `-emit json`, stop after N records; reads only as far as those records reach. |
| `-codepage` | `cp037` | EBCDIC code page (see [code pages](#adding-code-pages)). |
| `-format` | `fixed` | `fixed` (FB) · `rdw` (V) · `bdw` (VB). |
| `-reclen` | `0` | Override the fixed record length; `0` = derive from copybook. |
| `-compression` | `snappy` | `snappy` · `zstd` · `gzip` · `none`. |
| `-trim` | `true` | Trim trailing spaces/NULs on text fields. |
| `-batch` | `8192` | Rows per Arrow record batch. |
| `-shards` | | In-process parallel shards → `-out` directory. |
| `-byte-range` | | Convert one record-aligned byte range, e.g. `0:1048576`. |
| `-index-slice` | | Convert slice `i/n` (e.g. `3/8`) for external orchestration. |
| `-target-part-mb` | | Write a directory of ~N-MB `part-*.parquet` files. |
| `-O key=value` | | Any of the ~60 ingestion options (repeatable), see [Options](#option-reference). |
| `-allow-unimplemented` | `false` | Skip recognized-but-unimplemented `-O` options with a warning instead of erroring. |
| `-version` | | Print version and exit. |

Anything not exposed as a dedicated flag is available through `-O key=value`,
e.g. `-O on_short=null -O improved_null_detection=true`. `-O` wins over the
friendly flags on conflict. `-shards`, `-target-part-mb`, `-byte-range` and
`-index-slice` are mutually exclusive and apply to the copybook path only.

## Guide: the Go library

Two option styles: a small typed `Options` for common cases, or a full
`config.Config` (built from a `-O`-style map) for everything.

```go
import "github.com/XogtaTech/snook-decode/convert"

// Simple: typed options.
opt := convert.Default()
opt.CodePage = "cp273"
opt.RecordFormat = "rdw"                       // fixed | rdw | bdw
n, err := convert.RunFiles("cust.cpy", "cust.dat", "cust.parquet", opt)

// Streaming (wire into an ingestion pipeline; no temp files):
n, err = convert.Run(copybookText, reader, writer, opt)
// Same, with a full config.Config: convert.RunWithConfig(copybookText, r, w, cfg).
// Rolling output across several writers: convert.RunShardedWithConfig / RunDB2Sharded
// take a ShardOpener and a target byte size instead of one writer.
```

For the full option surface, build a `config.Config` and use the `*WithConfig`
entry points:

```go
import "github.com/XogtaTech/snook-decode/config"

cfg, err := config.FromOptions(map[string]string{
    "ebcdic_code_page":         "cp500",
    "record_format":            "V",
    "improved_null_detection":  "true",
    "on_short":                 "null",
    "nest_children":            "true",
})
n, err := convert.RunFilesWithConfig("f.cpy", "f.dat", "f.parquet", cfg)
```

Large-file entry points (all take a `config.Config`):

```go
convert.RunFilesSharded(cpy, dat, outDir, cfg, 8)     // 8 parallel in-process shards
convert.RunFilesParted(cpy, dat, outDir, cfg, 128)    // ~128 MB part files
convert.RunFilesRange(cpy, dat, out, cfg, start, end) // one record-aligned byte range
convert.RunFilesIndexSlice(cpy, dat, out, cfg, 3, 8)  // slice 3 of 8
```

## Guide: cookbook

Task-oriented recipes. CLI shown; each maps to a `config`/`Options` field.

**Variable-length records (RDW / BDW).**
```bash
snook-decode -copybook c.cpy -data c.dat -out c.parquet -format rdw
# BDW blocked files: -format bdw. Endianness/length adjustments:
snook-decode ... -O is_rdw_big_endian=true -O rdw_adjustment=-4
```

**Pick a code page** (national, euro, or East-Asian DBCS):
```bash
snook-decode ... -codepage cp297     # France
snook-decode ... -codepage cp1147    # France, euro
snook-decode ... -codepage cp939     # Japanese (after generating the table, see below)
```

**OCCURS and OCCURS DEPENDING ON.** Fixed `OCCURS` become Parquet `LIST`
automatically. Variable `OCCURS ... DEPENDING ON` resolve the count from the
named field at decode time (single, multiple, and nested ODO all supported) —
no flags needed.

**Multisegment / multi-record-type files.** Point snook-decode at the discriminator
field; it selects the matching REDEFINES layout per record and can emit segment
and record IDs:
```bash
snook-decode ... -O segment_field=REC-TYPE \
             -O redefine_segment_id_map='{"01":"CUSTOMER","02":"ADDRESS"}' \
             -O generate_record_id=true
```

**Nested output shape.** `-O nest_children=true` emits nested data as a native
`LIST<STRUCT>` when children are homogeneous, or a `children_json` string column
when heterogeneous. Force one with `-O nest_mode=struct|json`.

**Report-edited and national fields.** `PIC ZZ,ZZ9.99`, `$**,**9.99CR`, etc. are
sized correctly and decoded to a normalized numeric string. `PIC N`/`PIC G`
(DISPLAY-1) double-byte fields decode via the active DBCS code page. Both are
automatic once the field is in the copybook.

**Tolerate short or dirty records.**
```bash
snook-decode ... -O on_short=null          # null the missing trailing fields (V-files)
snook-decode ... -O on_short=pad           # or zero-pad to layout width
snook-decode ... -O on_field_error=null    # null a field that fails to decode instead of failing the run
```

**Big files.** Any of these (mutually exclusive):
```bash
snook-decode ... -shards 8                  # parallel, in-process, -> out/ dir
snook-decode ... -target-part-mb 128        # -> dir of ~128 MB part files
snook-decode ... -byte-range 0:1073741824   # one record-aligned range (external fan-out)
snook-decode ... -index-slice 3/8           # slice 3 of 8 (external orchestration)
```

### Schema source: copybook **or** DB2 UNLOAD (no copybook)

DB2 (z/OS) UNLOAD has no copybook — its schema is the **LOAD control card** DB2
emits alongside the data. snook-decode reads it directly; the same decode + Parquet
pipeline handles it, because the card's `POSITION(start:end)` gives absolute
field offsets and the DB2 types map onto decoders snook-decode already has.

```bash
snook-decode -loadcard customer.ctl -data customer.dat -out customer.parquet
```

Handled (parser in `gomainframe/db2`): `CHAR`/`VARCHAR`, `SMALLINT`/`INTEGER`/`BIGINT`,
`DECIMAL(p,s)` packed or `EXTERNAL`/`ZONED`, `DECFLOAT` (decoded to a decimal
string), `FLOAT`/`REAL`/`DOUBLE` (HFP by default on z/OS), `DATE`/`TIME`/`TIMESTAMP`
`EXTERNAL`, `GRAPHIC`/`VARGRAPHIC` (DBCS), and nullable columns via `NULLIF(pos)=X'FF'`.
Any other type is rejected. The load-card path writes one file: the sharding,
range and slice flags do not apply to it. Library entry points:
`convert.RunDB2Files(cardPath, dataPath, outPath, cfg)`,
`convert.RunDB2(cardText, in, out, cfg)` and `convert.RunDB2Sharded`.

---

## gomainframe decode support

The following decode capabilities are supplied by gomainframe v1.0.3 and
mapped by snook-decode into Arrow/Parquet types.

| COBOL construct | Handling |
| --- | --- |
| `PIC X(n)` / `A(n)` | EBCDIC → UTF-8 string (via code-page table) |
| `PIC N(n)` / `G(n)` (DISPLAY-1) | double-byte (DBCS) → UTF-8, via the mixed code page |
| report-editing `PIC` (`Z 0 , . / B * $ + - CR DB`) | recovered to a normalized numeric string |
| `PIC 9(n)` DISPLAY | zoned decimal; sign in the trailing zone nibble |
| `PIC S9(n)` DISPLAY | signed zoned, including overpunch and `SIGN LEADING`/`SEPARATE` |
| `COMP-3` / `PACKED-DECIMAL` / `COMP-3U` | packed decimal (signed / unsigned) |
| `COMP` / `COMP-4` / `COMP-5` / `BINARY` | two's-complement integer (big- or little-endian `COMP-9`) |
| `COMP-1` / `COMP-2` | IEEE-754 **and** IBM hexadecimal floating point |
| `V` implied decimal, `P` scaling | carried as Parquet `DECIMAL(precision, scale)` |
| `OCCURS n` / `OCCURS DEPENDING ON` | Parquet `LIST` (fixed and variable, incl. nested) |
| group items | Parquet nested `STRUCT` (or JSON, see nesting) |
| `REDEFINES` | overlapping offset; record extended to cover the largest alternative |
| `SYNCHRONIZED` | COMP/COMP-1/COMP-2 aligned on their natural boundary (slack bytes) |
| multisegment / hierarchical | discriminator-driven layout selection + segment/record IDs |
| level 66/88 | ignored (no storage) |

### Parquet type mapping

- alphanumeric / DBCS / report-edited → `string`
- numeric, scale 0, ≤9 digits → `int32`; ≤18 → `int64`; wider → `decimal128`
- numeric, scale >0 → `decimal128(digits, scale)`
- `COMP-1` / `COMP-2` → `float32` / `float64`
- COBOL `NAME-LIKE-THIS` → `name_like_this` (snake_case) column names

### Record formats

- **fixed (FB)** — every record is the copybook length (auto-derived, or set `-reclen`).
- **rdw (V)** — each record prefixed by a 4-byte Record Descriptor Word (endianness/adjustment configurable).
- **bdw (VB)** — blocked: a Block Descriptor Word per block, RDW per record.
- **D / D2 / T** — ASCII/text line formats (`-O record_format=D`).
- gzip-compressed input is detected/handled transparently.

### Option reference

The full `-O key=value` surface (~60 options: trimming, null detection, ODO
mapping, segment handling, per-field code pages, framing adjustments, …) is
documented in [PARAMETERS.md](PARAMETERS.md).

---

## Building & cross-platform releases

```bash
CGO_ENABLED=0 GOOS=aix GOARCH=ppc64 go build -trimpath -ldflags '-s -w' ./cmd/snook-decode
make list-platforms              # what your Go toolchain can target
```

Binaries are pure-Go and statically linked, so cross-compiling needs no
toolchains. The release matrix in the Makefile is `linux/{amd64,arm64,ppc64le,ppc64}`,
`aix/ppc64`, `windows/{amd64,arm64}`, `darwin/{amd64,arm64}`; `make release`
packages Windows as `.zip` and everything else as `.tar.gz` with README,
LICENSE and NOTICE, plus `SHA256SUMS`. Note that the Makefile still names the
binary and package `copyparq` (`./cmd/copyparq`, which no longer exists), so
`make build`, `make release` and `make test` fail until it is updated; the `go`
commands above are what works today.

## Adding code pages

Built in: `cp037`, the Latin-1 national family (`cp273/277/278/280/284/285/297/
500/871`) and their euro variants (`cp1140–cp1149`), plus `cp1047`. Any other
CCSID — including Japanese/Korean/Chinese **DBCS** host pages and non-Latin
single-byte pages (Greek, Cyrillic) — belongs in gomainframe. Generate and
register the table there, then update the pinned gomainframe release.

```bash
python3 gomainframe/tools/ucm2go.py ibm-939_P120-1999.ucm --page cp939 --aliases cp939,ibm939,939
```

Full instructions and the common CCSIDs are in [tools/README.md](tools/README.md).

## Testing & validation

Decode correctness is tested in gomainframe against an independent,
hand-computed oracle. snook-decode's conformance suite exercises the published
decoder through the Arrow/Parquet integration.

```bash
go test ./conformance/...   # copybook and DB2 UNLOAD fixtures vs the oracle, no Parquet
go test ./...               # everything: config, convert, index, parquetw, CLI sampling
```

The bundled `examples/customer.dat` is a real CP037 EBCDIC file; decoding it
yields:

```
CUST_ID  CUST_NAME     BALANCE  TXN  STATUS
     42  ACME TOOLS    1234.56   12  A
      7  BETA CORP      -98.70  300  B
  99999  Z                0.00    0  C
```

See [HARNESS.md](HARNESS.md) for the conformance harness design.

## Security & file permissions

- Output directories are created `0750`, output files `0640` — group-readable,
  never world-readable (sensitive extracts should not be exposed to `other`).
- Record allocations are bounded before they happen: a corrupt length prefix or
  `OCCURS DEPENDING ON` counter can't force a huge allocation (256 MiB per-record
  cap unless `maximum_record_length` is set).
- Parted/streamed conversions fail closed on a read error rather than finalizing
  partial output as success.

## Project layout

```
parquetw/   copybook AST → Arrow schema, record-batch writer (flat/nest/multiseg/ODO, added columns, Iceberg field ids)
index/      one-pass record-offset index + shard planning
convert/    orchestration + options (single, sharded, ranged, parted, DB2 load card)
config/     option map → typed config, honest gating
conformance/ gomainframe-to-Parquet integration harness (copybook + DB2 fixtures)
testdata/   fixtures and oracles; testdata/db2/ for the UNLOAD card
tools/      fixture/oracle generators, compare_oracle.py, ucm2go.py
examples/   customer.cpy and customer.dat
cmd/snook-decode/  CLI
```

The parser, decoder, encoding, framing, and canonical-value packages live in
`github.com/XogtaTech/gomainframe`; they are not duplicated here.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the design and decision records,
[ROADMAP.md](ROADMAP.md) for what's next, and [BACKLOG.md](BACKLOG.md) for the
reconciled feature status.
