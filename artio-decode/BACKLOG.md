# artio-decode — Backlog

artio-decode is a command over [mainframeconv](https://github.com/xogtatech/mainframeconv),
which owns the conversion, and [gomainframe](https://github.com/xogtatech/gomainframe),
which owns parsing, framing, code pages and field decoding. A defect or a
missing feature in either is fixed there and reaches artio-decode by updating
the pinned version in `go.mod`. This backlog holds what is artio-decode's own,
and the open items in those two that artio-decode users run into.

The earlier version of this file was the converter's backlog from before the
fold: ODO, multisegment, null detection, code pages, sharding. All of that was
built, and it is mainframeconv's and gomainframe's now.

---

## Closed

| Item | Where it was fixed |
|---|---|
| artio-decode carried a fork of mainframeconv's `config`, `convert`, `parquetw` and `index` | 2026-12-07: folded into mainframeconv; artio-decode is `cmd/artio-decode` over it |
| Duplicate column names (two FILLERs, `CUST-ID` beside `CUST_ID`) wrote a file Iceberg rejected | mainframeconv's naming rule: later columns take a numeric suffix |
| A leading-`P` PICTURE (`PIC PPP9(2)`, `SVPPP9`) panicked inside arrow-go ("scale must be … not exceed precision") on every Parquet run | mainframeconv `0106678`: precision is at least the scale, so `PPP9(2)` is `decimal(5,5)`. Trailing `P` already worked. `cmd/artio-decode/cli_test.go` checks the `pscale` fixture's values on both decode paths |
| `nest_children` silently dropped `AddColumns` and `IcebergFieldIDs` (library fields; the CLI sets neither) | mainframeconv `b3a2c0f`: both apply to nested output. Field IDs on nested columns need arrow-go v18.6.0 or later, which this module requires |
| The binary grew from 46 MB to 68 MB (unstripped) when it moved onto mainframeconv, from the S3, Azure and HDFS clients it never used | mainframeconv `9d41fb5`: backends link only when imported. artio-decode imports none: 46.6 MB unstripped, 31.0 MB stripped |
| `-codepage` help listed four pages | lists the built-in set |

## Open

- **`strict_sign_overpunch` is not applied to Parquet or Avro output.** The
  text formats and `-emit json` decode through gomainframe's `canon`, which
  honours it. mainframeconv's Parquet and Avro writers call the lenient zoned
  decoder and never read the option. A run with the option set gets strict
  checking for `-emit json` and none for the Parquet it writes. Fix in
  mainframeconv (`parquetw`, `avrow`, and the column path's zoned kernel).
- **Parquet-level conformance.** `conformance/` compares gomainframe's
  canonical decode with the oracle and never builds Parquet. The Parquet
  writers are tested in mainframeconv, and here only through the `pscale` CLI
  test. `tools/compare_oracle.py` compares a written file with the oracle, but
  it needs pyarrow and no gate runs it. A Go test that writes every fixture to
  Parquet and checks the values would close this.
- **Non-Latin and DBCS code pages.** cp875 (Greek), cp1025 (Cyrillic), cp275
  (Brazil, legacy) and the East-Asian host pages (cp930/939/933/935/937) are
  not built in. gomainframe's `tools/ucm2go.py` generates a table from the ICU
  `.ucm`. A generated table is registered in gomainframe, not here.
- **No DBCS end-to-end fixture.** The mixed SBCS/DBCS decoder is unit-tested
  in gomainframe. No fixture exercises a full host page through this command.

## Not planned

- **Remote storage in this command.** artio-decode reads local files and stdin.
  artio-extract reads and writes object storage through its own layer. The
  `mainframeconv` command takes `s3://`, `abfss://` and `hdfs://` directly.
- **Distributed parsing.** `-shards` uses the cores of one machine.
  `-byte-range` and `-index-slice` let N independent invocations split a file
  without a framework.
