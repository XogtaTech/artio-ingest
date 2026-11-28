package sqlextract

import "strings"

// QuoteIdent renders a column name for a dialect, quoting it only where the
// dialect would otherwise fold it away.
//
// A watermark or partition column reaches the query as an identifier rather
// than as a parameter, and it used to go in bare. That is correct for the
// names these sources usually have — an Oracle table's columns are upper case
// and unquoted, a Postgres table's are lower case — because an unquoted name
// is folded to the dialect's own case and lands on the column the operator
// meant.
//
// It is wrong for a column whose name was quoted when the table was created.
// `CREATE TABLE ... ("CUSTOMER_ID" bigint)` in Postgres makes a column that
// only "CUSTOMER_ID" addresses; the bare form folds to customer_id and the
// server answers `column "customer_id" does not exist`. That is not a corner
// case: it is every table a tool generates from an upper-case source schema,
// and it made `-parallel` and `-watermark-column` unusable against them.
//
// So: quote when the name is not already in the case the dialect folds to,
// and leave it exactly as it was otherwise. Every name that worked before
// still goes in bare, and the names that could not be addressed at all now
// can be. A dialect that folds nothing keeps the bare form, because there the
// unquoted name already means what it says.
//
// Injection is not a new concern here. The caller has already run this through
// validIdentifier, which admits only letters, digits, underscores and the
// qualifying dot — so there is no quote character to escape and no way to end
// the identifier early. The quoting is about case, not about safety, and it is
// still applied to a name that has been checked rather than to whatever
// arrived.
func QuoteIdent(dialect, name string) string {
	if name == "" {
		return name
	}
	fold, quote := folding(dialect)
	if fold == foldNone {
		return name
	}
	parts := strings.Split(name, ".")
	for i, part := range parts {
		switch fold {
		case foldLower:
			if part != strings.ToLower(part) {
				parts[i] = quote + part + quote
			}
		case foldUpper:
			if part != strings.ToUpper(part) {
				parts[i] = quote + part + quote
			}
		}
	}
	return strings.Join(parts, ".")
}

type foldCase int

const (
	foldNone foldCase = iota
	foldLower
	foldUpper
)

// folding is what a dialect does to an unquoted identifier, and what it quotes
// with. MySQL and MariaDB fold nothing — a name means what it says, and
// whether it is case-sensitive is a property of the filesystem the tables sit
// on — and SQL Server compares identifiers under the database's collation
// rather than folding them. Both keep the bare form they have always had.
func folding(dialect string) (foldCase, string) {
	switch strings.ToLower(dialect) {
	case "postgres", "postgresql", "pgx", "cockroach", "sqlite", "sqlite3":
		return foldLower, `"`
	// go_ibm_db is the name database/sql knows DB2 by, which is what reaches
	// here — driverMap turns "db2" into it before anything sees the dialect.
	case "oracle", "godror", "db2", "go_ibm_db":
		return foldUpper, `"`
	default:
		return foldNone, ""
	}
}
