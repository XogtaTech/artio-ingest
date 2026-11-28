package sqlextract

import "testing"

// A name already in the dialect's own case goes in bare, exactly as it did
// before quoting existed: every watermark and partition column that worked
// against Oracle and Postgres keeps the query it had.
func TestANameInTheDialectsCaseIsNotQuoted(t *testing.T) {
	for _, c := range []struct{ dialect, name string }{
		{"pgx", "customer_id"},
		{"postgres", "updated_ts"},
		{"sqlite", "rowid"},
		{"oracle", "CUSTOMER_ID"},
		{"go_ibm_db", "UPDATED_TS"},
		{"mysql", "CustomerId"}, // folds nothing: bare means what it says
		{"sqlserver", "CustomerId"},
	} {
		if got := QuoteIdent(c.dialect, c.name); got != c.name {
			t.Fatalf("%s/%s was rewritten as %s", c.dialect, c.name, got)
		}
	}
}

// A name the dialect would fold away is quoted, which is the case that could
// not be addressed at all before: a Postgres column created as "CUSTOMER_ID"
// is not customer_id, and the bare form asks for a column that does not exist.
func TestANameTheDialectWouldFoldIsQuoted(t *testing.T) {
	for _, c := range []struct{ dialect, name, want string }{
		{"pgx", "CUSTOMER_ID", `"CUSTOMER_ID"`},
		{"postgres", "CustomerId", `"CustomerId"`},
		{"sqlite", "MixedCase", `"MixedCase"`},
		{"oracle", "customer_id", `"customer_id"`},
		{"go_ibm_db", "lower", `"lower"`},
	} {
		if got := QuoteIdent(c.dialect, c.name); got != c.want {
			t.Fatalf("%s/%s became %s, want %s", c.dialect, c.name, got, c.want)
		}
	}
}

// A qualified name is quoted part by part, so the dot still separates.
func TestAQualifiedNameIsQuotedPartByPart(t *testing.T) {
	if got := QuoteIdent("pgx", "KYC.CUSTOMER_ID"); got != `"KYC"."CUSTOMER_ID"` {
		t.Fatalf("qualified name became %s", got)
	}
	if got := QuoteIdent("pgx", "kyc.CUSTOMER_ID"); got != `kyc."CUSTOMER_ID"` {
		t.Fatalf("half-folded qualified name became %s", got)
	}
}

// Quoting is not escaping, and this pins that rather than leaving it to a
// comment.
//
// A name carrying a quote character cannot reach here: validIdentifier admits
// only letters, digits, underscores and the qualifying dot, and it runs first
// at every call site. If it ever stopped running, neither rendering below
// would save the query — the lower-case name passes through untouched and the
// upper-case one ends its own quoting early. The guard is the check, not this
// function, and these assertions fail loudly if someone starts believing
// otherwise.
func TestQuotingDoesNotPretendToEscape(t *testing.T) {
	if got := QuoteIdent("pgx", `a"b`); got != `a"b` {
		t.Fatalf("a lower-case name was rewritten as %s", got)
	}
	if got := QuoteIdent("pgx", `A"B`); got != `"A"B"` {
		t.Fatalf("an upper-case name became %s", got)
	}
}

func TestAnEmptyNameIsLeftAlone(t *testing.T) {
	if got := QuoteIdent("pgx", ""); got != "" {
		t.Fatalf("empty name became %q", got)
	}
}
