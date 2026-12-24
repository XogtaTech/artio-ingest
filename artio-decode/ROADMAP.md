# artio-decode — Roadmap

artio-decode is a thin command. The converter it runs is
[mainframeconv](https://github.com/xogtatech/mainframeconv) and the decoder
beneath that is [gomainframe](https://github.com/xogtatech/gomainframe).
Their roadmaps are where decode and conversion features are planned.

## How it got here

The builds this file used to track were the converter's: the core decoders
and Parquet writer, the ~60-name option surface, variable-length records and
ODO, multisegment and hierarchical output, then scale (gzip input,
corrupt-record policy, sharding, byte ranges, index slices, size-bounded
parts). All of them shipped. On 2026-12-07 artio-decode's copy of the
converter was folded into mainframeconv, and artio-decode became
`cmd/artio-decode` over it. The command line kept its flags and defaults.

## What is next for artio-decode itself

1. **Parquet-level conformance in Go.** Write every fixture in `testdata/` to
   Parquet through the command and compare the values with the oracle, so the
   writers are gated here and not only in mainframeconv (see BACKLOG).
2. **Follow mainframeconv.** Each fix there reaches this command when the
   `go.mod` pin is updated. The open one that matters here: DBCS host
   pages generated from ICU tables in gomainframe.
3. **Keep the binary small.** It links no remote storage backend. A feature
   that would add a heavy dependency here belongs in mainframeconv's own
   command or in artio-extract instead.

4. **Export files other than Db2 UNLOAD:** Db2 IXF and Teradata
   FastExport/TPT. No date; the decoders belong in gomainframe.

## Not on this roadmap

Tokenization at ingest, Iceberg/Delta tables and object-store I/O are
platform features. artio-extract tokenizes during decode through
mainframeconv's `Transform` hook and writes through its own storage layer.
artio-decode stays a faithful, governance-free converter.
