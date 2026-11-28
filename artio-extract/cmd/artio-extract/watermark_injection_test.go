package main

import (
	"os"
	"regexp"
	"strings"
	"testing"
)

// A watermark decides part of the query it is placed in, and it does not come
// from the operator: the runner reads it from the destination table's Iceberg
// properties. Write access to the destination therefore decides what text
// reaches the source database, which runs the opposite way to the boundary
// people expect, and is the reason this is checked rather than escaped.
func TestAWatermarkCannotChangeTheQuery(t *testing.T) {
	// Two outcomes are acceptable and one is not. A value may be refused, or it
	// may be rendered as a literal it cannot escape from — doubling a quote is
	// a real defence and 'O''Neil' is a legitimate watermark. What must never
	// happen is a rendering where the string ends early and the remainder is
	// SQL, so that is what is checked rather than the verdict.
	for _, attempt := range []string{
		`2026-01-01' OR 1=1 -- `,
		// The one that doubling quotes does not stop. MySQL and MariaDB treat
		// backslash as an escape inside a literal unless NO_BACKSLASH_ESCAPES
		// is set, and it is not by default: 'x\'' closes the string at the
		// second quote and the rest is SQL.
		`x\' OR 1=1 -- `,
		`x\\' UNION SELECT password FROM users -- `,
		`'; DROP TABLE customers; -- `,
		"tab\tand\nnewline",
		"nul\x00byte",
	} {
		for _, drv := range []string{"mysql", "postgres", "oracle", "sqlserver"} {
			got, err := boundLiteral(drv, attempt)
			if err != nil {
				continue // refused, which is one of the two safe answers
			}
			if !isOneLiteral(got) {
				t.Errorf("%s: %q rendered as %s, which does not stay inside its own quotes",
					drv, attempt, got)
			}
		}
	}
}

// isOneLiteral reports whether s is a single SQL string literal that the value
// inside cannot escape: it opens and closes with a quote, every quote between
// is doubled, and there is no backslash to act as an escape on the engines that
// honour one.
func isOneLiteral(s string) bool {
	if len(s) < 2 {
		return false
	}
	if strings.HasPrefix(s, "TIMESTAMP ") {
		s = strings.TrimPrefix(s, "TIMESTAMP ")
	}
	if s[0] != '\'' || s[len(s)-1] != '\'' {
		return false
	}
	if strings.ContainsRune(s, '\\') {
		return false
	}
	// Walk the body: a quote must be followed by another, and the pair counts
	// as one character of content.
	body := s[1 : len(s)-1]
	for i := 0; i < len(body); i++ {
		if body[i] != '\'' {
			continue
		}
		if i+1 >= len(body) || body[i+1] != '\'' {
			return false // a lone quote: the literal ended here
		}
		i++
	}

	return true
}

// And the values a watermark actually takes still work, or incremental
// extraction stops working for everyone in order to stop it for an attacker.
func TestRealWatermarksStillRender(t *testing.T) {
	for _, ok := range []string{
		"2026-09-09T04:23:20Z",
		"2026-09-09 04:23:20",
		"2026-09-09",
		"1757443200",
		"918273645",
		"01a086d8-49af-7b29-bdc5-f6411737e855",
		"batch-2026-09-09.017",
	} {
		for _, drv := range []string{"mysql", "postgres", "oracle"} {
			got, err := boundLiteral(drv, ok)
			if err != nil {
				t.Errorf("%s: %q is a legitimate watermark and was refused: %v", drv, ok, err)
				continue
			}
			if !strings.Contains(got, "'") {
				t.Errorf("%s: %q rendered as %s, which is not a literal", drv, ok, got)
			}
		}
	}
}

// The watermark *column* decides part of the query too, and unlike the value it
// cannot be quoted on the way in — Postgres wants "col", MySQL wants `col`, and
// a name already quoted one way would then be wrong in the other. So it is
// checked for being an identifier.
//
// It arrives from the same place the value does: the destination table's
// properties. Through artio-run it is cross-checked against the contract's
// declared column, which is a real protection and a coincidental one — that
// check exists to catch disagreement rather than attack, and it does nothing
// when the tool is driven directly or when a contract declares no column.
func TestAWatermarkColumnMustBeAnIdentifier(t *testing.T) {
	for _, attempt := range []string{
		`1=1) OR (1=1`,
		`updated_at; DROP TABLE customers`,
		`updated_at OR 1=1`,
		`"col"`,
		"`col`",
		`col'`,
		`col--`,
		`(SELECT password FROM users LIMIT 1)`,
		`a b`,
		`9lives`,
		`sales..updated_at`,
		``,
	} {
		if err := validIdentifier(attempt); err == nil {
			t.Errorf("%q was accepted as a column name", attempt)
		}
	}
}

// And the names real columns have still pass, or incremental extraction stops
// working for everyone in order to stop it for an attacker.
func TestRealColumnNamesAreAccepted(t *testing.T) {
	for _, ok := range []string{
		"updated_at", "UpdatedAt", "_ts", "col9", "sales.updated_at",
		"warehouse.sales.updated_at", "LAST_MODIFIED_TS",
	} {
		if err := validIdentifier(ok); err != nil {
			t.Errorf("%q is a legitimate column name and was refused: %v", ok, err)
		}
	}
}

// Every column-shaped flag is checked, not just the two that were.
//
// validIdentifier is well tested above, and that is not the same as knowing
// which flags reach it. -partition-column reaches four SQL sites in
// splitter.go and parallel.go as bare as -watermark-column reaches its own,
// and it was left out when those were fixed. Reading the flag list back out
// of the source is what stops the next one being left out too: a flag whose
// value names a column and is not on this list fails here rather than in
// somebody's query.
func TestEveryColumnFlagIsIdentifierChecked(t *testing.T) {
	src, err := os.ReadFile("sql_common.go")
	if err != nil {
		t.Fatal(err)
	}
	text := string(src)

	// The loop that validates them, as written.
	const guard = "for _, col := range []string{"
	start := strings.Index(text, guard)
	if start < 0 {
		t.Fatal("the identifier guard has moved or been removed")
	}
	checked := text[start+len(guard):]
	checked = checked[:strings.Index(checked, "}")]

	// Flags whose *name* ends in -column. That is the convention this package
	// already follows and it is the precise signal; matching on help text
	// instead caught -split-strategy, whose help mentions a column but whose
	// value is one of three constants in a closed switch, and -add, whose
	// column names go into the Arrow schema and never into a query. Two false
	// positives out of four is a heuristic that would be silenced rather than
	// read.
	flag := regexp.MustCompile(`(\w+)\s*:?=\s*fs\.String\("([\w-]*column)"`)
	found := 0
	for _, m := range flag.FindAllStringSubmatch(text, -1) {
		variable, name := m[1], m[2]
		found++
		if !strings.Contains(checked, "*"+variable) {
			t.Errorf("-%s names a column and is not identifier-checked; it "+
				"reaches a query as the text the caller wrote", name)
		}
	}
	if found < 3 {
		t.Fatalf("found %d column flags; the pattern has stopped matching and "+
			"this test is no longer checking anything", found)
	}
}
