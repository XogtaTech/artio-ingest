//go:build !odbcsql

package main

import (
	"database/sql"
	"errors"
)

// Default builds stay pure-Go static. -driver odbc needs CGO + system
// ODBC; rebuild with: go build -tags odbcsql ./cmd/artio-extract
const odbcAvailable = false

func openODBC(string) (*sql.DB, error) { return nil, errors.New("built without ODBC support") }
