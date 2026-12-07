# artio-decode — Capability & Scope

artio-decode is a command over [mainframeconv](https://github.com/xogtatech/mainframeconv)
and [gomainframe](https://github.com/xogtatech/gomainframe). What it can decode
and which options it honours is theirs:

- the option-by-option status, implemented or only recognized:
  [mainframeconv's PARAMETERS.md](https://github.com/xogtatech/mainframeconv/blob/main/PARAMETERS.md);
- the COBOL constructs, framings and code pages: gomainframe, summarised in
  this directory's [README](README.md#gomainframe-decode-support);
- what artio-decode sets and adds on top: [PARAMETERS.md](PARAMETERS.md);
- open items: [BACKLOG.md](BACKLOG.md).

The capability tables that used to be here described artio-decode's own
converter before it was folded into mainframeconv. Most rows they marked
missing (ODO, multisegment, null detection, FILLER handling, ASCII formats,
offsets, gzip input, HFP floats, `P` scaling) have been implemented since, so
the tables are gone rather than kept as a second, drifting copy.

## Gaps that are artio-decode's own

| Gap | Note |
|---|---|
| Remote inputs and outputs | Not linked, by choice (see PARAMETERS.md). The `mainframeconv` command and artio-extract cover object storage. |
| `-output-format`, `-record-name`, `-copybook-format`, `-csv-flatten-nested`, `-stats` flags | mainframeconv flags only. The options behind the first four work through `-O`. |
| Parquet values checked against the oracle in CI | Only the canonical decode is (`conformance/`), plus the `pscale` CLI test. See BACKLOG. |

## Scope: what artio-decode deliberately is not

- **Not a cluster engine.** Distributed sparse indexes, preferred-location
  parsing and a Spark DataFrame source solve a problem a single binary that
  writes Parquet does not have. `-shards` uses one machine's cores.
  `-byte-range` and `-index-slice` let independent invocations split a file
  with no framework.
- **Parquet is the product.** The output is the file, not a DataFrame to be
  written later. The downstream engine (Databricks, Trino, DuckDB, Spark)
  does the compute.
- **No governance in the converter.** Masking, tokenization and crypto-shred
  belong to the stage that consumes the decode. In this platform that is
  artio-extract, through mainframeconv's `Transform` hook. artio-decode lands
  faithful, typed records.
- **No JVM.** A static Go binary that runs on an edge node, in a container or
  on AIX.
