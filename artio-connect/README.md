# artio-connect

The contract a source connector implements, and the conformance suite that
decides whether it has.

```sh
go get github.com/xogtatech/artio-connect@v1
```

A connector is a Go package that reads one kind of source — a file format, a
database, a queue — and hands its rows to a platform as text. The contract is
three methods:

```go
type Source interface {
    Columns() []string
    Next() (values []string, present []bool, err error)
    Close() error
}
```

The smallness is deliberate: a connector author should hold the whole contract
in their head, and a platform running somebody else's connector should have a
small surface to be suspicious of. Go 1.22 or newer; no dependencies outside
the standard library.

## A complete connector

One row per line of the location, in one column. Everything the contract asks
of a connector is in it.

```go
package lines

import (
    "context"
    "errors"
    "fmt"
    "io"
    "strings"

    connect "github.com/xogtatech/artio-connect"
)

func init() {
    connect.Register(connect.Registration{
        Kind:     "lines",
        Describe: "one row per line of the location itself",
        Open:     Open,
    })
}

func Open(ctx context.Context, cfg connect.Config) (connect.Source, error) {
    if err := ctx.Err(); err != nil {
        return nil, err
    }
    if len(cfg.Options) > 0 {
        return nil, errors.New("lines: takes no options") // refuse, don't ignore
    }
    s := &source{ctx: ctx, present: []bool{true}}
    if cfg.Location != "" {
        s.rest = strings.Split(cfg.Location, "\n")
    }
    return s, nil
}

type source struct {
    ctx     context.Context // the read's lifetime: checked on every row
    rest    []string
    err     error // the first failure; returned again on every later call
    closed  bool
    present []bool
}

func (s *source) Columns() []string { return []string{"line"} }

func (s *source) Next() ([]string, []bool, error) {
    switch {
    case s.closed:
        return nil, nil, errors.New("lines: Next after Close")
    case s.err != nil:
        return nil, nil, s.err
    case s.ctx.Err() != nil:
        s.err = fmt.Errorf("lines: %w", s.ctx.Err())
        return nil, nil, s.err
    case len(s.rest) == 0:
        return nil, nil, io.EOF // itself, unwrapped, and again on every call
    }
    line := s.rest[0]
    s.rest = s.rest[1:]
    return []string{line}, s.present, nil
}

func (s *source) Close() error { s.closed = true; return nil }
```

[`example/`](example/) is a fuller one — tab-separated files, with absent
fields — written against nothing but this package.

## Proving it

```go
func TestConformance(t *testing.T) {
    connect.VerifyRegistration(t, "lines", connect.Fixture{
        Name:   "three lines",
        Config: connect.Config{Kind: "lines", Location: "a\n\nc"},
        Want: []connect.Row{
            {Values: []string{"a"}},
            {Values: []string{""}}, // present and empty
            {Values: []string{"c"}},
        },
    })
}
```

`Verify` asserts the contract, not the data. For every fixture it checks the
rows and their width; that `Columns` is named, unique and stable; that the end
is `io.EOF` itself and stays the end; that `Close` is safe twice and `Next`
after it is an error; that a sentinel secret put in `Credential` never comes
back in an error, plain or URL-escaped; and that a nil `Credential` does not
panic. With the first fixture it reads two sources at once (run with `-race`),
and cancels a read to check that `Next` fails within five seconds and keeps
failing. `VerifyRegistration` does all of that through the registry and also
exercises `Tables` and `Keys`.

The suite takes a `TB` interface rather than `*testing.T` so it can itself be
tested: [`conformance_test.go`](conformance_test.go) hands it connectors
broken in nineteen realistic ways and asserts that each is caught, for the
stated reason.

## How a platform uses connectors

Nothing is loaded at run time. A platform imports each connector for its
side effect, which registers it, and finds it by the kind a contract names:

```go
import _ "github.com/xogtatech/artio-hana" // registers "hana"

reg, err := connect.Lookup(kind)          // error names the kinds this build has
ctx, cancel := context.WithCancel(parent) // lives until Close; cancel to stop the read
defer cancel()
src, err := reg.Open(ctx, connect.Config{
    Kind:       kind,
    Location:   "SAPABAP1.BKPF",
    Options:    map[string]string{"host": "hana:30015", "user": "READER"},
    Credential: func(ctx context.Context) (string, error) { return secrets.Get(ctx, ref) },
})
defer src.Close()
cols := src.Columns()
for {
    values, present, err := src.Next()
    if err == io.EOF {
        break
    }
    if err != nil {
        return err // final: the source will not resume
    }
    // values[i] is cols[i] as text; present[i] false means absent (NULL)
}
```

`Kinds()` and `Registered()` list what a build has, for a picker or a startup
check.

## The rules that are not obvious

**Every value is text.** Not for convenience — because the alternative is
worse. A CSV declares no types, and inferring them from a sample makes a
column of digits an integer until the day a row arrives with a leading zero
and an account number loses it. Typing belongs downstream, to a schema a
person agreed to.

**A typed value has exactly one text form**, so the same value read through
two connectors is the same string:

| type | form | example |
|---|---|---|
| integer | `-`?digits, no leading zeros or `+` | `-42` |
| decimal | plain, never an exponent; at the declared scale when there is one | `1234.50` |
| float | shortest that round-trips at the column's precision; plain, never an exponent; `NaN`, `Infinity`, `-Infinity` | `0.1`, `1000000000000000000000` |
| bool | `true` / `false` | |
| date | `YYYY-MM-DD` | `2026-09-11` |
| time | `HH:MM:SS`, fraction only when non-zero, trailing zeros removed | `14:30:05.1234567` |
| timestamp, no zone | `YYYY-MM-DDTHH:MM:SS[.f…]` — **no** `Z` | `2026-09-11T14:30:05.1234567` |
| timestamp, with zone | RFC 3339 with its offset, `Z` for UTC | `2026-09-11T14:30:05+01:00` |
| binary | lowercase hex, no prefix | `deadbeef` |

A value with no form is an error naming the column, never a best guess.

**`present[i]` false means absent, not empty.** A JSONL object that omits a
field and one that sets it to `""` say different things, and so do SQL NULL
and `''`. Downstream those are a NULL and an empty string. A source with no
concept of absence reports `present[i]` true throughout.

**Errors are final, and so is the end.** After an error other than `io.EOF`,
`Next` keeps returning an error; after `io.EOF`, it keeps returning `io.EOF`.
A platform that retries must never get the rows before a failure twice, or a
truncated read that looks whole.

**The context given to `Open` is the read's lifetime.** A platform keeps it
alive until `Close` and stops a read by cancelling it; `Next` then fails
promptly. A Source is used by one goroutine, and `Close` is never called while
`Next` is running. `Open`, `Tables` and `Keys` may be called concurrently,
each with its own `Config`.

## Discovery

`Registration.Tables` and `Registration.Keys` are optional. A connector that
offers them lets a person pick a table from a list and lets a load merge on
the source's own keys:

```go
Tables: func(ctx context.Context, cfg connect.Config, req connect.TablesRequest) ([]connect.Table, error)
Keys:   func(ctx context.Context, cfg connect.Config, req connect.KeysRequest) ([]connect.TableKeys, error)
```

`TablesRequest.Schema` narrows a listing to one schema; `KeysRequest` names a
schema and, optionally, the tables wanted. `Table.Kind` is `KindTable` or
`KindView`. Names are exactly as the source spells them, and a connector's
`Open` accepts them back.

## Credentials

`Config.Credential` is a function, so a connector that does not need a secret
never causes one to be fetched. A nil `Credential`, or one that returns
`("", nil)`, means there is none; `Config.ResolveCredential` reports both as
`ErrNoCredential`. `Options` never carry a secret. A connector must not log
the secret, put it in an error, or keep it after `Close` — and the suite
checks the error half with a sentinel.

## Versioning

The module version is the contract version. Within v1, `Source` is frozen and
every exported signature stays; new capability arrives only as optional
interfaces and optional fields. See [STABILITY.md](STABILITY.md) and
[CHANGELOG.md](CHANGELOG.md).

## Licence

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE). Security reports:
[SECURITY.md](SECURITY.md).
