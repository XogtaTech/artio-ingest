package main

import (
	"context"
	"database/sql"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/stdlib"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/sqlextract"
)

// openDriver is sql.Open, except that no driver builds a time in the zone of
// the machine it runs on.
//
// pgx returned Postgres's timestamptz in it, so the same row landed as
// different text from two hosts. Db2's and Sybase's columns name no zone, and
// their drivers build the value in time.Local, with no option: it landed with
// the host's offset on it, and on a day the host's clocks change it was wrong.
// Sybase's adds the time of day to local midnight, so 10:00 read as 11:00 in
// spring, which also put a window's bound an hour ahead of the rows. This is a
// single command, and nothing else in it is written in local time.
func openDriver(drv, dsn string) (*sql.DB, error) {
	switch drv {
	case "pgx":
	case "odbc":
		return openODBC(dsn)
	case "go_ibm_db", "tds":
		time.Local = time.UTC
		return sql.Open(drv, dsn)
	default:
		return sql.Open(drv, dsn)
	}
	cfg, err := pgx.ParseConfig(dsn)
	if err != nil {
		return nil, err
	}
	return stdlib.OpenDB(*cfg, stdlib.OptionAfterConnect(func(_ context.Context, c *pgx.Conn) error {
		c.TypeMap().RegisterType(&pgtype.Type{Name: "timestamptz", OID: pgtype.TimestamptzOID,
			Codec: &pgtype.TimestamptzCodec{ScanLocation: time.UTC}})
		return nil
	})), nil
}

// zonedBound is the bound for a column that holds instants (Postgres
// timestamptz, SQL Server datetimeoffset, Oracle's TIMESTAMP WITH [LOCAL] TIME
// ZONE): a literal that names its offset. ok is false when v is not a time, or
// names no offset (one an operator typed), which boundLiteral renders as the
// database's session reads it.
//
// boundLiteral drops the offset, and the database then read the bound in its
// own session's zone. On a host east of that zone the bound was hours in the
// future, and a row that arrived before it was never extracted.
//
// A watermark in sqlextract.InstantLayout is exact. Any other form was
// recorded by a version that used it without its offset as that window's upper
// bound, so what has been read is known only up to that reading, or up to the
// instant itself when that is earlier: the next window opens at the earlier
// of the two, which leaves no gap and reads nothing twice.
func zonedBound(drv, v string) (lit string, ok bool) {
	var t time.Time
	for _, layout := range []string{time.RFC3339Nano, "2006-01-02 15:04:05.999999999 -0700 MST", "2006-01-02 15:04:05.999999999 -0700 -0700"} {
		var err error
		if t, err = time.Parse(layout, v); err == nil {
			ok = true
			break
		}
	}
	if !ok {
		return "", false
	}
	const wallLayout = "2006-01-02 15:04:05.999999"
	exact := strings.Contains(v, "T") && strings.HasSuffix(v, "+00:00")
	wall, instant := t.Format(wallLayout), t.UTC().Format(wallLayout)
	switch drv {
	case "pgx":
		lit = "TIMESTAMPTZ '" + instant + "+00:00'"
		if !exact {
			lit = "LEAST(TIMESTAMPTZ '" + wall + "', " + lit + ")"
		}
	case "oracle":
		lit = "TIMESTAMP '" + instant + " +00:00'"
		if !exact {
			lit = "LEAST(FROM_TZ(TIMESTAMP '" + wall + "', SESSIONTIMEZONE), " + lit + ")"
		}
	case "sqlserver":
		// A datetimeoffset compared with text that names no offset takes it as
		// +00:00, so the old reading is known here without asking.
		if old, err := time.Parse(wallLayout, wall); !exact && err == nil && old.Before(t) {
			instant = wall
		}
		lit = "CAST('" + instant + " +00:00' AS datetimeoffset)"
	default:
		return "", false
	}
	return lit, true
}

// watermarkBound renders a window's bound for a column of kind.
func watermarkBound(drv, v string, kind sqlextract.BoundKind) (string, error) {
	if kind == sqlextract.BoundInstant {
		if lit, ok := zonedBound(drv, v); ok {
			return lit, nil
		}
	}
	return columnBound(drv, v, kind == sqlextract.BoundText)
}
