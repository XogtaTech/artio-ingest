# Contributing to artio-legacyenv

Every commit needs a Developer Certificate of Origin 1.1 sign-off. Read
<https://developercertificate.org/>, then commit with `git commit -s`.

Run `go vet ./... && go test ./...` before opening a pull request.

This module must stay on the standard library alone: everything in this
repository requires it, including the Apache-2.0 `artio-decode`, so a
dependency added here is one added everywhere.
