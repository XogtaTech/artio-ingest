//go:build !delta

// Package delta is stubbed out in the default build.
//
// See delta.go for why: rivian/delta-go and the Iceberg path pull two different
// Arrow modules that both register "Flight.proto", and linking both panics at
// process init. The stub keeps the API so cmd/artio-load compiles unchanged, and
// fails with an explanation rather than a panic if a Delta table is targeted.
package delta

import (
	"context"
	"errors"
)

type Handle struct {
	TableURI string
}

type SchemaField struct {
	Name     string
	Type     string
	Required bool
}

var errNotBuilt = errors.New(
	"this artio-load was built without Delta support. Delta and Iceberg cannot " +
		"currently share a binary: rivian/delta-go uses arrow/go/v14 and the " +
		"Iceberg path uses arrow-go/v18, and both register Flight.proto, which " +
		"panics at init. Rebuild with: go build -tags delta ./cmd/artio-load")

func Open(_ context.Context, _ string, _ map[string]string) (*Handle, error) {
	return nil, errNotBuilt
}

func (h *Handle) SchemaFields() ([]SchemaField, error) { return nil, errNotBuilt }

func (h *Handle) Append(_ []string, _ map[string]any) (int64, error) { return 0, errNotBuilt }
