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
		masked := sanitizeDSN(dsn)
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
		"postgres://u:a@b@c@host/db?sslmode=require",
		"mysql://u:pw@host/db",
	} {
		parsed, err := url.Parse(dsn)
		if err != nil {
			t.Fatalf("the fixture %q does not parse: %v", dsn, err)
		}
		password, ok := parsed.User.Password()
		if !ok || password == "" {
			t.Fatalf("the fixture %q carries no password", dsn)
		}
		masked := sanitizeDSN(dsn)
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
	for _, dsn := range []string{
		"tcp(127.0.0.1:3306)/db",
		"postgres://host:5432/db",
		"user@tcp(h:1)/d",
		"${PARQ_DSN}",
	} {
		if got := sanitizeDSN(dsn); got != dsn {
			t.Errorf("%q was rewritten to %q", dsn, got)
		}
	}
}
