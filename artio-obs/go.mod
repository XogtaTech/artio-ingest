module github.com/xogtatech/artio-ingest/artio-obs

go 1.26.0

// Builds use a Go whose standard library has the fixes govulncheck knows of;
// the go line above is only the oldest that can compile this.
toolchain go1.26.12

require github.com/xogtatech/artio-ingest/artio-secrets v1.6.0

require golang.org/x/sys v0.50.0 // indirect
