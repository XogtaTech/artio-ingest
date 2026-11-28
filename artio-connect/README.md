# artio-connect

The contract a source connector implements, and the suite that decides
whether it has.

```go
type Source interface {
    Columns() []string
    Next() (values []string, present []bool, err error)
    Close() error
}
```

Three methods. The smallness is deliberate: a connector author should hold the
whole contract in their head, and a platform reading somebody else's connector
should have a small surface to be suspicious of.

## The two rules that are not obvious

**Every value is text.** Not for convenience — because the alternative is
worse. A CSV declares no types, and inferring them from a sample makes a
column of digits an integer until the day a row arrives with a leading zero
and an account number loses it. Typing belongs to the contract, from a schema
a person agreed to, downstream of here.

**`present[i]` false means absent, not empty.** A JSONL object that omits a
field and one that sets it to `""` say different things, and collapsing them
destroys the only evidence a field was never provided. Downstream those are a
NULL and an empty string. A source with no concept of absence — a CSV, where
every row has every column — reports `present[i]` true throughout.

Both were true inside `artio-extract` before this package existed. Neither was
written anywhere. Publishing the interface is what forced them to be stated.

## Writing one

```go
func init() {
    connect.Register(connect.Registration{
        Kind:     "tsv",
        Contract: connect.Version,
        Describe: "tab-separated text with a header row",
        Open:     Open,
    })
}
```

`example/` is a complete connector written against nothing but this package —
which is the test of whether the contract is a contract. If a connector needs
something from inside `artio-extract`, the boundary is not real.

## Proving it

```go
func TestConformance(t *testing.T) {
    connect.Verify(t, example.Open, fixtures)
}
```

`Verify` asserts the contract, not the data. It does not know what a Parquet
file should contain; it knows that whatever a source returns has the same
width as its columns, that absence and emptiness differ, that `io.EOF` is
final, and that `Close` is safe twice.

It takes a `TB` interface rather than `*testing.T`, and that is not
gratuitous. A conformance suite that cannot itself be tested is a suite whose
strength nobody knows — it would pass a broken connector silently while
looking like review. `conformance_test.go` hands `Verify` a recorder and a
connector broken in five realistic ways, and asserts each is caught. Writing
that test found two defects in the suite: one failure aborted every later
check, and a connector that never returned EOF made the suite hang instead of
report.

## The trust boundary

A connector is not a plugin drawing a chart. It runs in the process that reads
customer data, it is handed a resolved credential, and it sees every row. If
connectors are ever accepted from outside, that has to be a boundary somebody
enforces rather than one a document describes.

What the contract already does:

- **Credentials arrive as a function, not a value.** A connector that does not
  need one never causes it to be resolved, and the platform can decline to
  supply one to a connector that should not have it.
- **`Options` are never credentials.** They come from the contract, which
  carries references; the platform resolves them.
- **The contract is versioned separately from the module**, so a bug fix here
  does not invalidate connectors that were correct, and a connector that
  never declared a version is refused rather than assumed current.

What it does **not** do yet, and should before any connector is somebody
else's code:

- Nothing stops a connector reading the filesystem, opening sockets, or
  retaining the credential past `Close`. In-process Go has no sandbox. The
  honest options are a separate process with a pipe, or WASM — and that is a
  decision to take deliberately rather than discover.
- Nothing bounds what a connector allocates. The engine has `memory.Budget`;
  connectors are outside it.

Both are listed here rather than left implicit, because "we will review
contributions carefully" is the kind of control that holds until the week
somebody is busy.
