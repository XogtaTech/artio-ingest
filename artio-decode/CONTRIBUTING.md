# Contributing to artio-decode

## Sign-off

Every commit needs a Developer Certificate of Origin 1.1 sign-off. Read
<https://developercertificate.org/>, then commit with `git commit -s` so the
`Signed-off-by:` trailer is there. A commit without one cannot be merged —
not as a formality, but because it is the only record that the person who
wrote the code had the right to contribute it.

## Before you open a pull request

Run the gate:

```
go test ./...
```

## What a good change looks like here

This directory is the `artio-decode` command and its tests. The decoding is
gomainframe's and the conversion to Arrow and Parquet is mainframeconv's: a
change to either belongs in that repository, and reaches this command when the
pin in `go.mod` is updated.

The command turns bytes that came off a mainframe into files that something
downstream will trust. The defect that matters most is a wrong value
delivered without an error: a packed-decimal sign read backwards is a credit
where there was a debit, and nothing after this point can detect it. Changes
to numeric decoding want a fixture with the expected bytes written down, not
an assertion that the round trip agrees with itself.

- **One thing per pull request.** A fix and a refactor in the same diff means
  the fix cannot be reverted without the refactor.
- **A test that fails without the change.** If you cannot write one, say so in
  the description and explain why; that is a conversation, not a refusal.
- **Say why in the commit message, not what.** The diff already says what.

## Reporting a vulnerability

Privately, to `security@xogtatech.com`. Please do not open a public issue for
anything exploitable — see SECURITY.md.

## Licence

Contributions are accepted under the Apache License 2.0, the licence this
project is released under. You keep the copyright in what you wrote.
