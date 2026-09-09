package main

import (
	"net/url"
	"strings"
	"testing"

	"github.com/go-sql-driver/mysql"
)

// A password may contain an at-sign, and both parsers this has to agree with
// say so.
//
// The masking stopped at the first at-sign, so a password containing one was
// published from that point on: "audit:synthetic@TAIL_SECRET@tcp(…)" went into
// the manifest as "audit:***@TAIL_SECRET@tcp(…)". A password with its head cut
// off and its tail in a file that gets copied around is not a masked password.
//
// The cases below are checked against the drivers rather than against an
// opinion about them: what the MySQL driver calls the password, and what
// net/url calls it, must not survive sanitising.
func TestNoPasswordSurvivesHoweverItIsSpelled(t *testing.T) {
	for _, dsn := range []string{
		"audit:synthetic@TAIL_SECRET@tcp(127.0.0.1:3306)/db",
		"audit:simple@tcp(127.0.0.1:3306)/db",
		"user:pa@ss:word@tcp(h:1)/d",
		"user:@@@@tcp(h:1)/d",
		"user:p@/ss@tcp(h:1)/d",
	} {
		cfg, err := mysql.ParseDSN(dsn)
		if err != nil {
			t.Fatalf("the fixture %q is not a DSN the driver accepts: %v", dsn, err)
		}
		if cfg.Passwd == "" {
			t.Fatalf("the fixture %q carries no password; it proves nothing", dsn)
		}
		masked := sanitizeDSN("mysql", dsn)
		if strings.Contains(masked, cfg.Passwd) {
			t.Errorf("%q masked as %q, which still contains the password the driver reads (%q)",
				dsn, masked, cfg.Passwd)
		}
		if !strings.Contains(masked, cfg.User) {
			t.Errorf("%q masked as %q, which lost the user — a record has to stay useful",
				dsn, masked)
		}
	}
}

func TestNoURLPasswordSurvives(t *testing.T) {
	for _, dsn := range []string{
		"postgres://u:p@ss@host:5432/db",
		"postgres://u:secret@host:5432/db",
		"postgres://u:a-b-c@host/db?sslmode=require",
		"postgres://u:TAIL@SECRET@host:5432/db",
		"oracle://u:secret@host:1521/service",
	} {
		parsed, err := url.Parse(dsn)
		if err != nil {
			t.Fatalf("the fixture %q does not parse: %v", dsn, err)
		}
		password, ok := parsed.User.Password()
		if !ok || password == "" {
			t.Fatalf("the fixture %q carries no password", dsn)
		}
		masked := sanitizeDSN("postgres", dsn)
		if strings.Contains(masked, password) {
			t.Errorf("%q masked as %q, which still contains %q", dsn, masked, password)
		}
		if !strings.Contains(masked, parsed.Hostname()) {
			t.Errorf("%q masked as %q, which lost the host", dsn, masked)
		}
	}
}

// A DSN with no password is left alone: masking what is not a credential
// makes a record less useful for nothing.
func TestADSNWithoutAPasswordIsUnchanged(t *testing.T) {
	for _, tc := range []struct{ driver, dsn string }{
		{"mysql", "tcp(127.0.0.1:3306)/db"},
		{"postgres", "postgres://host:5432/db"},
		{"mysql", "user@tcp(h:1)/d"},
		{"mysql", "${PARQ_DSN}"},
		{"postgres", "${PARQ_DSN}"},
		{"db2", "HOSTNAME=h;DATABASE=d;UID=u"},
	} {
		if got := sanitizeDSN(tc.driver, tc.dsn); got != tc.dsn {
			t.Errorf("%q was rewritten to %q", tc.dsn, got)
		}
	}
}

// The format is the driver's, not the password's.
//
// A password may contain "://". Deciding from that substring that the DSN is a
// URL puts the apparent scheme delimiter in the middle of the credentials, so
// no "user:password" pair is found and nothing is masked at all — the DSN goes
// into the manifest complete. The reviewer's case is the first one below: the
// MySQL driver reads its password as "proto://TAIL_SECRET", and it used to
// survive sanitising whole.
func TestTheFormatComesFromTheDriverNotThePassword(t *testing.T) {
	for _, dsn := range []string{
		"audit:proto://TAIL_SECRET@tcp(127.0.0.1:3306)/db",
		"u:https://x@tcp(h:1)/d",
		"u:mysql://a:b@c@tcp(h:1)/d",
	} {
		cfg, err := mysql.ParseDSN(dsn)
		if err != nil {
			t.Fatalf("the fixture %q is not a DSN the driver accepts: %v", dsn, err)
		}
		masked := sanitizeDSN("mysql", dsn)
		if strings.Contains(masked, cfg.Passwd) {
			t.Errorf("%q masked as %q, which still contains the password the driver reads (%q)",
				dsn, masked, cfg.Passwd)
		}
	}
}

// A DSN whose password cannot be located is not published in part.
//
// Partial redaction is the failure that matters here: it reads as a masked
// record, so nobody looks again, and the tail of the credential is in it. When
// the driver's own parser will not take the string, there is no boundary to
// mask at, and the record says so instead.
func TestAnUnparseableDSNIsWithheldRatherThanGuessedAt(t *testing.T) {
	for _, tc := range []struct{ driver, dsn string }{
		// Not the native form the MySQL driver reads: no "/" for the database.
		{"mysql", "u:TAIL_SECRET@tcp(127.0.0.1:3306)"},
		{"mysql", "mysql://u:TAIL_SECRET@host/db"},
		// Not a URL: no scheme, so there is no authority to find a userinfo
		// in, and the at-signs could be anywhere in the credentials.
		{"postgres", "u:TAIL@SECRET@host:5432/db"},
	} {
		masked := sanitizeDSN(tc.driver, tc.dsn)
		if strings.Contains(masked, "TAIL") {
			t.Errorf("%q masked as %q, which still carries part of the password", tc.dsn, masked)
		}
		if !strings.Contains(masked, "redacted") {
			t.Errorf("%q masked as %q, which does not say the DSN was withheld", tc.dsn, masked)
		}
	}
}
