# artio-decode

A pure-Go CLI that writes mainframe records to Apache Parquet. A single
static binary emits Parquet directly: no Spark, no JVM, runs anywhere.

It is a thin command over [mainframeconv](https://github.com/xogtatech/mainframeconv)
(Apache-2.0), which owns the conversion — the option surface, the Arrow schema,
the Parquet writers, sharding and the column-at-a-time path. Parsing, framing,
EBCDIC, COBOL and DB2 decoding come from
[gomainframe](https://github.com/xogtatech/gomainframe) (Apache-2.0) beneath it.
artio-decode used to carry its own copy of those packages; they were folded
into mainframeconv, and the Go library that used to live here is
mainframeconv's `config`, `convert`, `parquetw` and `index`.

What the command adds on top of mainframeconv's defaults, each overridable
with `-O`:

| artio-decode default | mainframeconv option | Why |
| --- | --- | --- |
| column-at-a-time decode on (`ARTIO_DECODE_FAST=off` turns it off) | `fast_path=true` | several times faster on flat fixed-width layouts; same values |
| `ARTIO_DECODE_BLOCK_ROWS` | `fast_path_block_rows` | block / row-group size of that path |
| `ARTIO_PARQUET_DICTIONARY=off\|text` | `parquet_dictionary` | dictionary encoding for high- or low-cardinality text |
| `on_record_error=skip` allowed with Parquet | `parquet_skip=true` | the bad record is taken back out and the rows around it kept |
| a failed run keeps its valid partial file | `failed_output=keep` | the rows before the failure, in a readable file |
| the fast Snappy encoder | `parquetw/fastsnappy` | standard Snappy, about twice as fast to write |

It reads local files and stdin. It does not link mainframeconv's S3, Azure and
HDFS backends, so a bucket URL is refused with an error naming the missing
backend, and the binary stays at about 31 MB stripped. [PARAMETERS.md](PARAMETERS.md)
lists its flags and how they differ from the `mainframeconv` command.

Part of the xogtatech open-core tooling. Apache-2.0 licensed. The module
path is `github.com/xogtatech/artio-ingest/artio-decode`.

---

## Contents

- [Install](#install) · [Quick start](#quick-start)
- Guides: [CLI](#guide-the-cli) · [Go library](#guide-the-go-library) · [Cookbook](#guide-cookbook)
- Reference: [What it decodes](#gomainframe-decode-support) · [Parquet types](#parquet-type-mapping) · [Record formats](#record-formats) · [Options](#option-reference)
- [Building & releases](#building--cross-platform-releases) · [Code pages](#adding-code-pages) · [Testing](#testing--validation) · [Security](#security--file-permissions) · [Project layout](#project-layout)

---

## Install

```bash
go mod tidy                 # resolves mainframeconv, gomainframe and arrow-go/v18
CGO_ENABLED=0 go build -trimpath -ldflags '-s -w -X main.version=<v>' ./cmd/artio-decode
```

Requires the Go version in `go.mod`. The result is a single static binary with no
runtime dependencies. Cross-compiling: see [releases](#building--cross-platform-releases).

## Quick start

```bash
# Fixed-length EBCDIC file -> Parquet, using the default US/Canada code page (cp037):
artio-decode -copybook customer.cpy -data customer.dat -out customer.parquet

# Not sure of the record length? Print what the copybook implies:
artio-decode -copybook customer.cpy -reclen-only

# Variable-length (RDW) file in a German code page, zstd-compressed:
artio-decode -copybook cust.cpy -data cust.dat -out cust.parquet -format rdw -codepage cp273 -compression zstd
```

That covers 90% of jobs. The rest of this README is task-oriented guides.

---

## Guide: the CLI

```bash
artio-decode -copybook C -data D -out O [flags]
artio-decode -loadcard C.ctl -data D -out O [flags]      # DB2 UNLOAD, no copybook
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

The library is mainframeconv's: import `github.com/xogtatech/mainframeconv/convert`
and `.../config`. Its README covers the entry points, including the ones
artio-extract uses — `RunShardedWithConfig` / `RunDB2Sharded` with a
`ShardOpener`, and the `Transform`, `Rename`, `Drop`, `AddColumns` and
`IcebergFieldIDs` fields of `config.Config`. To get this command's behaviour,
set the options in the table at the top of this README.

---

## Guide: cookbook

Task-oriented recipes. CLI shown; each maps to a `config`/`Options` field.

**Variable-length records (RDW / BDW).**
```bash
artio-decode -copybook c.cpy -data c.dat -out c.parquet -format rdw
# BDW blocked files: -format bdw. Endianness/length adjustments:
artio-decode ... -O is_rdw_big_endian=true -O rdw_adjustment=-4
```

**Pick a code page** (national, euro, or East-Asian DBCS):
```bash
artio-decode ... -codepage cp297     # France
artio-decode ... -codepage cp1147    # France, euro
artio-decode ... -codepage cp939     # Japanese (after generating the table, see below)
```

**OCCURS and OCCURS DEPENDING ON.** Fixed `OCCURS` become Parquet `LIST`
automatically. Variable `OCCURS ... DEPENDING ON` resolve the count from the
named field at decode time (single, multiple, and nested ODO all supported) —
no flags needed.

**Multisegment / multi-record-type files.** Point artio-decode at the discriminator
field; it selects the matching REDEFINES layout per record and can emit segment
and record IDs:
```bash
artio-decode ... -O segment_field=REC-TYPE \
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
artio-decode ... -O on_short=null          # null the missing trailing fields (V-files)
artio-decode ... -O on_short=pad           # or zero-pad to layout width
artio-decode ... -O on_field_error=null    # null a field that fails to decode instead of failing the run
```

**Big files.** Any of these (mutually exclusive):
```bash
artio-decode ... -shards 8                  # parallel, in-process, -> out/ dir
artio-decode ... -target-part-mb 128        # -> dir of ~128 MB part files
artio-decode ... -byte-range 0:1073741824   # one record-aligned range (external fan-out)
artio-decode ... -index-slice 3/8           # slice 3 of 8 (external orchestration)
```

### Schema source: copybook **or** DB2 UNLOAD (no copybook)

DB2 (z/OS) UNLOAD has no copybook — its schema is the **LOAD control card** DB2
emits alongside the data. artio-decode reads it directly; the same decode + Parquet
pipeline handles it, because the card's `POSITION(start:end)` gives absolute
field offsets and the DB2 types map onto decoders artio-decode already has.

```bash
artio-decode -loadcard customer.ctl -data customer.dat -out customer.parquet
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

The following decode capabilities are supplied by gomainframe and mapped into
Arrow/Parquet types by mainframeconv.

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
  (`strict_integral_precision=true` makes every one a decimal)
- numeric, scale >0 → `decimal128(precision, scale)`, precision the digit count
  but never less than the scale
- `P` scaling: trailing `P` widens the integer (`PIC 9(2)PPP` holds 42000, an
  `int32`); leading `P` adds to the scale (`PIC PPP9(2)` is `decimal(5,5)` and
  holds 0.00042)
- `COMP-1` / `COMP-2` → `float32` / `float64`
- COBOL `NAME-LIKE-THIS` → `name_like_this` (snake_case) column names

Column names are made distinct within each struct, because Iceberg (and most
engines reading Parquet) cannot tell two same-named columns apart, and COBOL
allows them: two `FILLER`s in a group, the same data name twice, or `CUST-ID`
beside `CUST_ID` once hyphens become underscores. The second and later take a
numeric suffix in copybook order — `cust_id`, `cust_id2`, `cust_id3` — on both
decode paths. Generated columns (`record_id`, `record_bytes`, `seg_id0`/`1`,
`*_debug`, `*_raw`, `children`) yield to copybook columns: a copybook with a
`RECORD-ID` keeps `record_id` and `generate_record_id` writes `record_id2`.
A name reused in a different group is left alone. This is mainframeconv's
rule, so the two tools always name a column the same way. Before artio-decode
used mainframeconv, such a copybook produced two `cust_id` columns, which the
Iceberg load then rejected.

### Record formats

- **fixed (FB)** — every record is the copybook length (auto-derived, or set `-reclen`).
- **rdw (V)** — each record prefixed by a 4-byte Record Descriptor Word (endianness/adjustment configurable).
- **bdw (VB)** — blocked: a Block Descriptor Word per block, RDW per record.
- **D / D2 / T** — ASCII/text line formats (`-O record_format=D`).
- gzip-compressed input is detected/handled transparently.

### Option reference

The full `-O key=value` surface (~60 options: trimming, null detection, ODO
mapping, segment handling, per-field code pages, framing adjustments, …) is
mainframeconv's, documented in
[its PARAMETERS.md](https://github.com/xogtatech/mainframeconv/blob/main/PARAMETERS.md).
What artio-decode sets on top, and its own flags, are in
[PARAMETERS.md](PARAMETERS.md).

---

## Building & cross-platform releases

```bash
CGO_ENABLED=0 GOOS=aix GOARCH=ppc64 go build -trimpath -ldflags '-s -w' ./cmd/artio-decode
make list-platforms              # what your Go toolchain can target
```

Binaries are pure-Go and statically linked, so cross-compiling needs no
toolchains. The release matrix in the Makefile is `linux/{amd64,arm64,ppc64le,ppc64}`,
`aix/ppc64`, `windows/{amd64,arm64}`, `darwin/{amd64,arm64}`; `make release`
packages Windows as `.zip` and everything else as `.tar.gz` with README,
LICENSE and NOTICE, plus `SHA256SUMS`. `make build` builds `./cmd/artio-decode`
for the host; `make test` runs the conformance suite and `make test-all`
runs every test.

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
hand-computed oracle. artio-decode runs the same fixtures against the
published decoder, through gomainframe's canonical decode, and builds the
command to check it end to end.

```bash
go test ./conformance/...   # copybook and DB2 UNLOAD fixtures vs the oracle, no Parquet
go test ./...               # that, plus the CLI: sampling, the pscale fixture to Parquet, remote refs refused
```

The Parquet writers' own tests are mainframeconv's.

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
  On Windows there are no mode bits: an output takes the ACL of the directory
  it is written to, so write into one that only the service account can read.
- Record allocations are bounded before they happen: a corrupt length prefix or
  `OCCURS DEPENDING ON` counter can't force a huge allocation (256 MiB per-record
  cap unless `maximum_record_length` is set).
- Parted/streamed conversions fail closed on a read error rather than finalizing
  partial output as success.

## Project layout

```
cmd/artio-decode/  CLI over mainframeconv (config, convert, parquetw, index live there)
conformance/ gomainframe's canonical decode vs the oracle (copybook + DB2 fixtures)
testdata/   fixtures and oracles; testdata/db2/ for the UNLOAD card
tools/      fixture/oracle generators, compare_oracle.py, ucm2go.py
examples/   customer.cpy and customer.dat
```

The parser, decoder, encoding, framing, and canonical-value packages live in
`github.com/XogtaTech/gomainframe`; they are not duplicated here.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the design and decision records,
[ROADMAP.md](ROADMAP.md) for what's next, [BACKLOG.md](BACKLOG.md) for what is
closed and open, and [GAP-ANALYSIS.md](GAP-ANALYSIS.md) for scope.
