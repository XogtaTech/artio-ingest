package hana

// The same connector, against a real HANA.
//
// Skipped unless SNOOK_HANA_DSN names one, because a test that needs a server
// nobody has is a test that gets deleted. What it adds over the scripted
// driver is the half that cannot be stubbed: the wire protocol, the DSN as
// go-hdb parses it, and HANA's own type names as they actually arrive.
//
//	SNOOK_HANA_HOST=hana.example:30015 \
//	SNOOK_HANA_USER=SNOOK SNOOK_HANA_PASSWORD=... \
//	go test -run TestLive ./...

import (
	"context"
	"os"
	"strings"
	"testing"

	connect "github.com/XogtaTech/snook-connect"
)

func liveConfig(t *testing.T, query string) connect.Config {
	t.Helper()
	host := os.Getenv("SNOOK_HANA_HOST")
	user := os.Getenv("SNOOK_HANA_USER")
	password := os.Getenv("SNOOK_HANA_PASSWORD")
	if host == "" || user == "" || password == "" {
		t.Skip("set SNOOK_HANA_HOST, SNOOK_HANA_USER and SNOOK_HANA_PASSWORD to run this")
	}
	// The stub driver is registered by the test binary; a live run has to go
	// back to go-hdb.
	driverName = "hdb"

	return connect.Config{
		Kind: "hana",
		Options: map[string]string{
			"host": host, "user": user, "query": query,
			"tls": os.Getenv("SNOOK_HANA_TLS"),
		},
		Credential: func() (string, error) { return password, nil },
	}
}

// HANA's own literals, read back as text. This is the assertion the stub
// cannot make: that a DECIMAL, a DATE and a NULL arrive as this connector
// expects when they come off the wire rather than out of a script.
func TestLiveTypesArriveAsExpected(t *testing.T) {
	const q = `SELECT
		CAST('1234.50' AS DECIMAL(10,2)) AS AMOUNT,
		CAST('2026-09-11' AS DATE)       AS BOOKED,
		CAST(NULL AS NVARCHAR(10))       AS MISSING,
		CAST('' AS NVARCHAR(10))         AS EMPTY,
		CAST('text' AS NVARCHAR(10))     AS PLAIN
		FROM DUMMY`
	s, err := Open(context.Background(), liveConfig(t, q))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	if got := s.Columns(); len(got) != 5 {
		t.Fatalf("columns: %v", got)
	}
	values, present, err := s.Next()
	if err != nil {
		t.Fatal(err)
	}
	for i, want := range []struct {
		value   string
		present bool
	}{
		{"1234.50", true}, // the trailing zero the column declares
		{"2026-09-11", true},
		{"", false}, // NULL is absent
		{"", true},  // empty string is present
		{"text", true},
	} {
		if values[i] != want.value || present[i] != want.present {
			t.Errorf("column %d (%s): got %q present=%v, want %q present=%v",
				i, s.Columns()[i], values[i], present[i], want.value, want.present)
		}
	}
	if _, _, err := s.Next(); err != connect.EOF {
		t.Errorf("want EOF after the one DUMMY row, got %v", err)
	}
}

// The full conformance suite, over the wire.
func TestLiveConformance(t *testing.T) {
	const q = `SELECT 'a' AS C1, CAST(NULL AS NVARCHAR(1)) AS C2 FROM DUMMY`
	cfg := liveConfig(t, q)
	connect.Verify(t, Open, []connect.Fixture{{
		Name:   "one row from DUMMY",
		Config: cfg,
		Want: []connect.Row{{
			Values:  []string{"a", ""},
			Present: []bool{true, false},
		}},
	}})
}

// A wrong password must not come back carrying the password.
func TestLiveAuthFailureDoesNotEchoTheCredential(t *testing.T) {
	cfg := liveConfig(t, "SELECT 1 FROM DUMMY")
	const wrong = "definitely-not-the-password-@/"
	cfg.Credential = func() (string, error) { return wrong, nil }
	_, err := Open(context.Background(), cfg)
	if err == nil {
		t.Fatal("a wrong password was accepted")
	}
	if strings.Contains(err.Error(), wrong) {
		t.Errorf("the password came back in the error: %v", err)
	}
}
