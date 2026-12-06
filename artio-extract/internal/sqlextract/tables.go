package sqlextract

import (
	"context"
	"database/sql"
	"fmt"
	"sort"
	"strings"
)

// Listing what a database holds, so a pipeline can be pointed at a table
// without someone having to already know its name.
//
// This lives in the engine for the same reason the schema does: the moment two
// components each work out what a source contains, they disagree, and this
// platform has already shipped that bug three times. The authoring API asks
// artio-extract rather than opening its own connection.

// Table is one relation a pipeline could read.
type Table struct {
	Schema string `json:"schema"`
	Name   string `json:"name"`
	Kind   string `json:"kind"` // table | view
}

// Qualified is the name to put in a contract: schema-qualified where the engine
// needs it, bare where a schema would be noise.
func (t Table) Qualified() string {
	if t.Schema == "" {
		return t.Name
	}
	return t.Schema + "." + t.Name
}

// listQueries are per dialect because the portable answer is not portable.
// information_schema exists nearly everywhere and disagrees everywhere: Oracle
// does not have it, DB2 spells it SYSCAT, SQLite keeps its own table.
//
// Each excludes the engine's own catalogs. Someone choosing a source table does
// not want to scroll past four hundred system relations to reach theirs, and a
// list nobody can find anything in is not much better than no list.
func listQuery(dialect string) string {
	switch dialect {
	case "oracle":
		// USER_ views are the current schema's own objects, which is what the
		// DSN's user can actually read.
		return `SELECT USER AS table_schema, table_name, 'table' AS kind FROM user_tables
		        UNION ALL
		        SELECT USER, view_name, 'view' FROM user_views`
	case "db2":
		return `SELECT TRIM(tabschema), TRIM(tabname),
		               CASE type WHEN 'V' THEN 'view' ELSE 'table' END
		        FROM syscat.tables
		        WHERE type IN ('T','V') AND tabschema NOT LIKE 'SYS%'`
	case "sqlite":
		return `SELECT '' AS table_schema, name, type FROM sqlite_master
		        WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%'`
	case "sqlserver":
		return `SELECT s.name, t.name, 'table' FROM sys.tables t
		          JOIN sys.schemas s ON s.schema_id = t.schema_id
		        UNION ALL
		        SELECT s.name, v.name, 'view' FROM sys.views v
		          JOIN sys.schemas s ON s.schema_id = v.schema_id`
	case "mysql":
		return `SELECT table_schema, table_name,
		               CASE table_type WHEN 'VIEW' THEN 'view' ELSE 'table' END
		        FROM information_schema.tables
		        WHERE table_schema NOT IN
		              ('mysql','information_schema','performance_schema','sys')`
	case "sybase":
		// Adaptive Server has no information_schema: the current database's
		// own user tables and views, by owner.
		return `SELECT user_name(uid), name,
		               CASE type WHEN 'V' THEN 'view' ELSE 'table' END
		        FROM sysobjects
		        WHERE type = 'U' OR (type = 'V' AND name NOT LIKE 'sys%')`
	default: // postgres and anything else with a usable information_schema
		return `SELECT table_schema, table_name,
		               CASE table_type WHEN 'VIEW' THEN 'view' ELSE 'table' END
		        FROM information_schema.tables
		        WHERE table_schema NOT IN ('pg_catalog','information_schema')`
	}
}

// Tables lists the relations the connection's user can read.
//
// A failure here is not a failure of the pipeline: plenty of production accounts
// can read a table without being allowed to enumerate the catalog. Callers are
// expected to let someone type a name instead rather than treat this as fatal.
func Tables(ctx context.Context, db *sql.DB) ([]Table, error) {
	dialect := dialectOf(db)
	rows, err := db.QueryContext(ctx, listQuery(dialect))
	if err != nil {
		return nil, fmt.Errorf("list tables (%s): %w", dialect, err)
	}
	defer rows.Close()

	var out []Table
	for rows.Next() {
		var schema, name, kind sql.NullString
		if err := rows.Scan(&schema, &name, &kind); err != nil {
			return nil, fmt.Errorf("list tables (%s): %w", dialect, err)
		}
		k := strings.ToLower(kind.String)
		if k != "view" {
			k = "table"
		}
		out = append(out, Table{
			Schema: strings.TrimSpace(schema.String),
			Name:   strings.TrimSpace(name.String),
			Kind:   k,
		})
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("list tables (%s): %w", dialect, err)
	}

	// Sorted so the list is the same on every call. An order that shifts
	// between refreshes makes a long list unusable.
	sort.Slice(out, func(i, j int) bool {
		if out[i].Schema != out[j].Schema {
			return out[i].Schema < out[j].Schema
		}
		return out[i].Name < out[j].Name
	})
	return out, nil
}
