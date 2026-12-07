# Conformance Harness

The harness pins decoding to an independent oracle: fixtures whose expected
values were computed without the Go code. It was built to make ODO,
multisegment and null handling safe to build; all three now pass against it.

## The key idea: an independent oracle

No external engine is treated as the source of truth — they carry their own bug histories.
Instead, `tools/gen_fixtures.py` emits deterministic fixtures with
**hand-computed expected values** (the oracle). The decoder is validated *against
the oracle*. Any external engine can be corroborated the same way; agreement is
corroboration, not the
definition of correct.

Also note: "byte-identical Parquet vs any engine" is **not** the bar and never can
be — arrow-go and Spark's parquet-mr differ in row-group sizing, encodings,
dictionary pages, and metadata. The bar is **value-identical**, compared
semantically (numeric equality via `Decimal`, trimmed-text equality). This makes
int-vs-decimal mapping differences invisible, which is exactly what we want
while that mapping decision is still open.

## Layout

```
tools/gen_fixtures.py            generates testdata/*.{cpy,dat,expected.json}
tools/gen_db2_fixtures.py        generates testdata/db2/ (DB2 UNLOAD + LOAD card)
testdata/                        fixtures + oracle (committed)
conformance/conformance_test.go  gomainframe's canonical decode vs the oracle (no Arrow)
conformance/db2_test.go          the same for the DB2 UNLOAD fixture
cmd/artio-decode/cli_test.go     the command end to end: the pscale fixture to Parquet
tools/compare_oracle.py          any engine's Parquet vs the oracle (semantic; needs pyarrow)
```

The canonical decode (`canon`) is gomainframe's, and the Parquet writers are
mainframeconv's. The same fixtures and generator live in gomainframe, whose
own suite runs them. They are kept here so this command can be checked
against the oracle without a gomainframe checkout.

## Running it

### 1. Decode vs oracle (offline, no Arrow)
```bash
go test ./conformance/...
```
Every fixture is decoded through `canon` (the decoders the Parquet writers use)
and compared with the oracle.

Eyeball a single case as canonical JSON:
```bash
go run ./cmd/artio-decode -copybook testdata/types.cpy -data testdata/types.dat -O record_length=41 -emit json
```

### 2. Parquet vs oracle (end to end, needs pyarrow)
```bash
go run ./cmd/artio-decode -copybook testdata/types.cpy -data testdata/types.dat -O record_length=41 -out out/types.parquet
python3 tools/compare_oracle.py types out/types.parquet
```
No gate runs this step. It is the open item in BACKLOG.md.

## Fixtures

`ascii`, `bdw_blocked`, `corruptf`, `debug`, `dispstr`, `fielderr`, `filler`,
`hier`, `keepog`, `latin1`, `multiseg`, `nest`, `nonterm`, `nulls`,
`occurs_group`, `odo`, `pscale`, `rdw_be`, `rdw_le_adj`, `rec_offsets`,
`redefines`, `redefines_big`, `rlfield`, `rlmap`, `segprefix`,
`strict_decimal`, `types`, `types3`, and `db2/customer`. Each
`<case>.expected.json` names its copybook, data file, framing and options.

A new feature lands as a fixture first: generator, expected values, then the
code that makes it pass.
