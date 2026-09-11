# Contributing to snook-connect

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

This package is an interface other people implement, which makes every
change to it a change to somebody else's code. Adding a method to `Source` is
a breaking change for every connector in existence, so the bar is: can this be
done by adding an optional interface a connector may also satisfy, instead?
Usually it can.

The conformance suite is the other half of the contract. A rule that is
written in the README and not checked by `Verify` is a rule connector authors
will break without ever being told.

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
