# artio-decode — Parameters

artio-decode is a command over [mainframeconv](https://github.com/xogtatech/mainframeconv).
Every `-O key=value` option is mainframeconv's and means what it means there:
the option-by-option reference, with what is implemented and what is only
recognized, is
[mainframeconv's PARAMETERS.md](https://github.com/xogtatech/mainframeconv/blob/main/PARAMETERS.md).
This page covers only what artio-decode itself adds: its defaults, its flags,
and where it differs from the `mainframeconv` command.

## Defaults artio-decode sets

They seed the option map before `-O` is applied, so `-O` overrides each of them.

| artio-decode default | mainframeconv option | mainframeconv's own default |
|---|---|---|
| column-at-a-time decode on; `ARTIO_DECODE_FAST=off` turns it off | `fast_path=true` | off |
| `ARTIO_DECODE_BLOCK_ROWS=N` sizes that path's blocks | `fast_path_block_rows` | 16384 |
| `ARTIO_PARQUET_DICTIONARY=off\|text` | `parquet_dictionary` | unset: dictionary on the record path, off on the column path |
| `on_record_error=skip` allowed with Parquet | `parquet_skip=true` | refused for Parquet |
| a failed run keeps its valid partial file | `failed_output=keep` | `delete` |
| the faster Snappy encoder is linked | `parquetw/fastsnappy` imported | standard Snappy |

## Flags

| Flag | Default | Maps to |
|---|---|---|
| `-copybook` | | the copybook (required unless `-loadcard`) |
| `-loadcard` | | a DB2 UNLOAD LOAD control card instead of a copybook |
| `-data` | | the data file; `-` reads stdin |
| `-out` | | the output file, or a directory with `-shards` / `-target-part-mb` |
| `-codepage` | `cp037` | `ebcdic_code_page` |
| `-format` | `fixed` | `record_format` (`fixed` → F, `rdw` → V, `bdw` → VB) |
| `-reclen` | `0` (derive) | `record_length` |
| `-compression` | `snappy` | `compression` (`snappy`, `zstd`, `gzip`, `none`) |
| `-trim` | `true` | `string_trimming_policy` (`right`, or `none` with `-trim=false`), as in the mainframeconv command |
| `-batch` | `8192` | `batch` |
| `-shards` | `1` | `convert.RunFilesSharded` |
| `-byte-range START:END` | | `convert.RunFilesRange`; with `-emit json`, bounds the read |
| `-index-slice I/N` | | `convert.RunFilesIndexSlice`; refused with `-emit json` |
| `-target-part-mb` | `0` | `target_part_mb` |
| `-emit` | `parquet` | `json` prints decoded rows to stdout (copybook only) |
| `-limit` | `0` | with `-emit json`, stop after N records |
| `-reclen-only` | | print the copybook's record length and exit |
| `-allow-unimplemented` | `false` | skip recognized-but-unimplemented options with a warning |
| `-O key=value` | | any mainframeconv option; repeatable |
| `-version` | | print the version |

## Where it differs from the mainframeconv command

- **Local files and stdio only.** artio-decode does not link mainframeconv's
  remote storage backends, so an `s3://`, `gs://`, `abfss://`, `az://` or
  `hdfs://` reference is refused with an error naming the backend package.
  The storage options (`s3_endpoint`, `kerberos_*`, …) are accepted and do
  nothing. That keeps the binary about 31 MB (stripped) instead of 46 MB.
- **No dedicated output-format flags.** `-O output_format=avro|csv|json|jsonl`
  and `-O csv_flatten_nested=true` work; `-output-format`,
  `-csv-flatten-nested`, `-record-name` and `-copybook-format` are
  mainframeconv flags only (their options work through `-O`).
- **No `-stats`.** The command prints the record count and nothing else.
- **`-limit`** is artio-decode's: mainframeconv has no row cap on `-emit json`.

## Output file permissions

As mainframeconv: output directories `0750`, output files `0640`, and an
existing file is tightened to `0640` on overwrite. On Windows the modes do not
apply; an output takes the ACL of the directory it is written to.
