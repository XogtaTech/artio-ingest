//go:build odbcsql

package main

import (
	"database/sql"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/odbcread"
)

// Generic ODBC support (CGO + system ODBC + the engine's ODBC driver).
// The escape hatch for engines without viable pure-Go drivers — Teradata
// foremost. Build with:
//
//	go build -tags odbcsql ./cmd/artio-extract
const odbcAvailable = true

func openODBC(dsn string) (*sql.DB, error) { return odbcread.Open(dsn), nil }
