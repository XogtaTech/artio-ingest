package hana

import (
	"context"
	"database/sql/driver"
	"errors"
	"math/big"
	"strings"
	"testing"

	connect "github.com/XogtaTech/artio-connect"
)

func cfg(query string, opts map[string]string) connect.Config {
	o := map[string]string{"host": "hana.invalid:30015", "user": "ARTIO", "query": query}
	for k, v := range opts {
		o[k] = v
	}

	return connect.Config{
		Kind: "hana", Options: o,
		Credential: func() (string, error) { return "s3cr3t@/pass", nil },
	}
}

// The conformance suite, which is the whole reason this connector exists in
// this shape. If it passes here it satisfies the published contract; what it
// does not prove is that HANA behaves as the stub does.
func TestConformance(t *testing.T) {
	const q = "SELECT * FROM CONFORMANCE"
	setScript(q, script{
		cols:  []string{"BUKRS", "BELNR", "WRBTR", "BUDAT", "NOTE"},
		kinds: []string{"NVARCHAR", "NVARCHAR", "DECIMAL", "DATE", "NVARCHAR"},
		rows: [][]driver.Value{
			{"1000", "4900000001", newRat(123456, 100), someTime, nil},
			{"1000", "4900000002", nil, someTime, ""},
		},
	})
	want := []connect.Row{
		{
			Values:  []string{"1000", "4900000001", "1234.56", "2026-09-11", ""},
			Present: []bool{true, true, true, true, false},
		},
		{
			Values:  []string{"1000", "4900000002", "", "2026-09-11", ""},
			Present: []bool{true, true, false, true, true},
		},
	}
	connect.Verify(t, Open, []connect.Fixture{
		{Name: "a journal header", Config: cfg(q, nil), Want: want},
	})
}

// NULL and empty string are different things, and a relational source is
// where that matters most: collapsing them turns every NULL NVARCHAR in SAP
// into an empty string, and nothing downstream can tell which it was.
func TestNullIsAbsentAndEmptyStringIsPresent(t *testing.T) {
	const q = "SELECT * FROM NULLS"
	setScript(q, script{
		cols:  []string{"A", "B"},
		kinds: []string{"NVARCHAR", "NVARCHAR"},
		rows:  [][]driver.Value{{nil, ""}},
	})
	s, err := Open(context.Background(), cfg(q, nil))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	values, present, err := s.Next()
	if err != nil {
		t.Fatal(err)
	}
	if values[0] != "" || present[0] {
		t.Errorf("NULL: got %q present=%v, want \"\" present=false", values[0], present[0])
	}
	if values[1] != "" || !present[1] {
		t.Errorf("empty string: got %q present=%v, want \"\" present=true", values[1], present[1])
	}
}

// Money must not become a float on the way out, and it must keep the number
// of places the column declares.
//
// This is where porting a real source earned its keep. go-hdb hands DECIMAL
// back as *big.Rat, which normalises: DECIMAL(10,2) holding 1234.50 arrives
// as 12345/10, and a reader that renders from the value alone writes
// "1234.5". Every row then disagrees with the next about how many places the
// column has — from a type that exists to fix exactly that.
func TestDecimalKeepsTheScaleTheColumnDeclares(t *testing.T) {
	for _, tc := range []struct {
		name  string
		in    driver.Value
		scale int64
		want  string
	}{
		{"two places", newRat(123456, 100), 2, "1234.56"},
		{"a trailing zero is not dropped", newRat(123450, 100), 2, "1234.50"},
		{"a whole amount still shows its places", newRat(1234, 1), 2, "1234.00"},
		{"negative", newRat(-99, 100), 2, "-0.99"},
		{"six places", newRat(1, 1000000), 6, "0.000001"},
		{"scale zero is an integer", newRat(1234, 1), 0, "1234"},
		{"rounds to the declared scale", newRat(12345, 1000), 2, "12.35"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			q := "SELECT * FROM DEC_" + tc.name
			setScript(q, script{cols: []string{"V"}, kinds: []string{"DECIMAL"},
				scales: []int64{tc.scale}, rows: [][]driver.Value{{tc.in}}})
			if got := firstValue(t, q); got != tc.want {
				t.Errorf("got %q, want %q", got, tc.want)
			}
		})
	}
}

// dec is a decimal the way go-hdb hands DECIMAL over when built with Go 1.26
// or later: database/sql's Decompose interface, not *big.Rat.
type dec struct {
	neg  bool
	coef int64
	exp  int32
}

func (d dec) Decompose(buf []byte) (byte, bool, []byte, int32) {
	return 0, d.neg, big.NewInt(d.coef).Bytes(), d.exp
}

func TestADecomposedDecimalKeepsTheScaleTheColumnDeclares(t *testing.T) {
	for _, tc := range []struct {
		name  string
		in    dec
		scale int64
		want  string
	}{
		{"two places", dec{coef: 123456, exp: -2}, 2, "1234.56"},
		{"a trailing zero is not dropped", dec{coef: 12345, exp: -1}, 2, "1234.50"},
		{"negative", dec{neg: true, coef: 99, exp: -2}, 2, "-0.99"},
		{"a positive exponent", dec{coef: 12, exp: 3}, 0, "12000"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			q := "SELECT * FROM DECOMPOSED_" + tc.name
			setScript(q, script{cols: []string{"V"}, kinds: []string{"DECIMAL"},
				scales: []int64{tc.scale}, rows: [][]driver.Value{{tc.in}}})
			if got := firstValue(t, q); got != tc.want {
				t.Errorf("got %q, want %q", got, tc.want)
			}
		})
	}
}

// Not every driver answers ColumnTypePrecisionScale. When none is given the
// value's own denominator is the best available answer, and it must still be
// exact rather than rounded to a float.
func TestDecimalWithoutADeclaredScaleStaysExact(t *testing.T) {
	for _, tc := range []struct {
		name string
		in   driver.Value
		want string
	}{
		{"two places", newRat(123456, 100), "1234.56"},
		{"whole", newRat(1234, 1), "1234"},
		{"a third is not a power of ten", newRat(1, 3), "0.3333333333333333333333333333333333"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			q := "SELECT * FROM NOSCALE_" + tc.name
			setScript(q, script{cols: []string{"V"}, kinds: []string{"DECIMAL"},
				rows: [][]driver.Value{{tc.in}}})
			if got := firstValue(t, q); got != tc.want {
				t.Errorf("got %q, want %q", got, tc.want)
			}
		})
	}
}

// HANA's temporal types are distinct and a reader that renders them all as
// RFC 3339 puts a midnight on every date.
func TestTemporalTypesRenderAsThemselves(t *testing.T) {
	for _, tc := range []struct{ kind, want string }{
		{"DATE", "2026-09-11"},
		{"DAYDATE", "2026-09-11"},
		{"TIME", "14:30:05"},
		{"SECONDTIME", "14:30:05"},
		{"TIMESTAMP", "2026-09-11T14:30:05.1234567Z"},
		{"SECONDDATE", "2026-09-11T14:30:05.1234567Z"},
	} {
		t.Run(tc.kind, func(t *testing.T) {
			q := "SELECT * FROM T_" + tc.kind
			setScript(q, script{cols: []string{"V"}, kinds: []string{tc.kind},
				rows: [][]driver.Value{{someTime}}})
			if got := firstValue(t, q); got != tc.want {
				t.Errorf("%s: got %q, want %q", tc.kind, got, tc.want)
			}
		})
	}
}

// A BLOB pasted raw into a text pipeline is not recoverable, and may not even
// be valid UTF-8.
func TestBinaryIsHexAndTextIsNot(t *testing.T) {
	setScript("SELECT * FROM BIN", script{
		cols: []string{"B", "C"}, kinds: []string{"BLOB", "NCLOB"},
		rows: [][]driver.Value{{[]byte{0xDE, 0xAD, 0xBE, 0xEF}, []byte("plain text")}},
	})
	s, err := Open(context.Background(), cfg("SELECT * FROM BIN", nil))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	v, _, err := s.Next()
	if err != nil {
		t.Fatal(err)
	}
	if v[0] != "DEADBEEF" {
		t.Errorf("BLOB: got %q, want DEADBEEF", v[0])
	}
	if v[1] != "plain text" {
		t.Errorf("NCLOB: got %q, want plain text", v[1])
	}
}

// A table name cannot be a bind parameter in any SQL dialect, so it is either
// validated or it is an injection. It arrives from a form.
//
// Asserted against statement() rather than Open(), because the first version
// of this test went through Open and proved nothing: the injected SQL reached
// the driver, the stub had no script for it, and the test saw an error and
// called it a refusal. Mutation testing caught it — deleting the validation
// entirely left the test passing, while on a real server the statement would
// have run. A security check has to assert the refusal, not that something
// somewhere went wrong.
func TestATableNameThatIsNotOneIsRefused(t *testing.T) {
	for _, bad := range []string{
		"SAPABAP1.BKPF; DROP TABLE USERS",
		"BKPF WHERE 1=1 UNION SELECT * FROM CREDENTIALS",
		"BKPF--",
		`BKPF"`,
		"BKPF'",
		"A.B.C",
		"1TABLE",
		"",
	} {
		c := connect.Config{Location: bad, Options: map[string]string{}}
		got, err := statement(c)
		if err == nil {
			t.Errorf("%q was accepted and became: %s", bad, got)

			continue
		}
		if bad != "" && !strings.Contains(err.Error(), "not a plain table name") {
			t.Errorf("%q was refused for the wrong reason: %v", bad, err)
		}
	}
}

// And the refusal must not be so eager that it blocks real SAP tables, which
// is how a validation gets deleted six months later.
func TestRealTableNamesAreAccepted(t *testing.T) {
	for _, good := range []string{
		"BKPF", "SAPABAP1.BKPF", "SAPABAP1.BSEG", "_SYS_BIC.MYVIEW",
		"SCHEMA.T$X", "T#1",
		// Trimmed, not refused. It arrives from a form field and a trailing
		// space is a typing artefact, not an attack.
		"  SAPABAP1.BKPF  ",
	} {
		c := connect.Config{Location: good, Options: map[string]string{}}
		got, err := statement(c)
		if err != nil {
			t.Errorf("%q is a valid HANA table name and was refused: %v", good, err)

			continue
		}
		if got != "SELECT * FROM "+strings.TrimSpace(good) {
			t.Errorf("%q became %q", good, got)
		}
	}
}

// options.query is taken as written: whoever authored the contract is trusted
// with SQL, and refusing would make the connector useless for delta reads.
func TestAnExplicitQueryIsPassedThrough(t *testing.T) {
	c := connect.Config{
		Location: "ignored",
		Options:  map[string]string{"query": "SELECT BUKRS FROM BKPF WHERE CPUDT > ?"},
	}
	got, err := statement(c)
	if err != nil {
		t.Fatal(err)
	}
	if got != "SELECT BUKRS FROM BKPF WHERE CPUDT > ?" {
		t.Errorf("the query was rewritten: %q", got)
	}
}

func TestAPlainTableNameBecomesASelect(t *testing.T) {
	setScript("SELECT * FROM SAPABAP1.BKPF", script{
		cols: []string{"BUKRS"}, kinds: []string{"NVARCHAR"},
		rows: [][]driver.Value{{"1000"}},
	})
	c := cfg("", nil)
	delete(c.Options, "query")
	c.Location = "SAPABAP1.BKPF"
	s, err := Open(context.Background(), c)
	if err != nil {
		t.Fatalf("a plain table name was refused: %v", err)
	}
	s.Close()
}

// The password reaches the driver and must not come back out. A driver that
// echoes its DSN is not hypothetical; the stub does it on purpose.
func TestThePasswordNeverAppearsInAnError(t *testing.T) {
	const password = "s3cr3t@/pass"
	c := cfg("SELECT 1", map[string]string{"host": "refuse-me:30015"})
	_, err := Open(context.Background(), c)
	if err == nil {
		t.Fatal("expected a connection error")
	}
	if strings.Contains(err.Error(), password) {
		t.Errorf("the password is in the error: %v", err)
	}
	if !strings.Contains(err.Error(), "[redacted]") {
		t.Errorf("expected the password to be redacted, got: %v", err)
	}
}

// A password with @ and / in it is routine in SAP estates, and a DSN built by
// concatenation points somewhere else entirely when one arrives.
func TestAPasswordWithUrlCharactersDoesNotMoveTheHost(t *testing.T) {
	got := dsn("hana.example:30015", "ARTIO", "p@ss/word?x=1", map[string]string{})
	if !strings.HasPrefix(got, "hdb://") {
		t.Fatalf("not a hdb DSN: %s", got)
	}
	if !strings.Contains(got, "@hana.example:30015") {
		t.Errorf("the host moved: %s", got)
	}
	if strings.Contains(got, "p@ss/word") {
		t.Errorf("the password was not escaped: %s", got)
	}
}

// go-hdb uses TLS only when the DSN carries a TLS parameter. Unset, tls is
// documented as keeping TLS, and it must: without a parameter the password
// crossed the network in the clear.
func TestTLSIsOnUnlessTurnedOffAndOffOnlySkipsVerification(t *testing.T) {
	for _, tc := range []struct {
		name string
		opts map[string]string
		want []string
		not  []string
	}{
		{"unset", map[string]string{}, []string{"TLSServerName=hana.example"}, []string{"TLSInsecureSkipVerify"}},
		{"on", map[string]string{"tls": "on"}, []string{"TLSServerName=hana.example"}, []string{"TLSInsecureSkipVerify"}},
		{"off", map[string]string{"tls": "off"}, []string{"TLSInsecureSkipVerify=true"}, nil},
		{"a named server", map[string]string{"tls_server_name": "db.internal"}, []string{"TLSServerName=db.internal"}, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := dsn("hana.example:30015", "ARTIO", "pw", tc.opts)
			for _, w := range tc.want {
				if !strings.Contains(got, w) {
					t.Errorf("%s: want %s in %s", tc.name, w, got)
				}
			}
			for _, n := range tc.not {
				if strings.Contains(got, n) {
					t.Errorf("%s: %s should not be in %s", tc.name, n, got)
				}
			}
		})
	}
}

func TestOpeningWithoutACredentialSaysSo(t *testing.T) {
	c := cfg("SELECT 1", nil)
	c.Credential = func() (string, error) { return "", connect.ErrNoCredential }
	_, err := Open(context.Background(), c)
	if err == nil || !strings.Contains(err.Error(), "credential reference") {
		t.Errorf("want a message naming what the contract is missing, got %v", err)
	}
}

func TestAMidStreamErrorIsReportedAndSticks(t *testing.T) {
	const q = "SELECT * FROM BREAKS"
	setScript(q, script{
		cols: []string{"A"}, kinds: []string{"NVARCHAR"},
		rows: [][]driver.Value{{"one"}},
		err:  errors.New("connection reset by peer"),
	})
	s, err := Open(context.Background(), cfg(q, nil))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if _, _, err := s.Next(); err != nil {
		t.Fatalf("first row: %v", err)
	}
	_, _, err = s.Next()
	if err == nil || errors.Is(err, connect.EOF) {
		t.Fatalf("a broken stream must not look like EOF, got %v", err)
	}
	// And it must not then pretend there is more.
	if _, _, err := s.Next(); !errors.Is(err, connect.EOF) {
		t.Errorf("after an error, want EOF, got %v", err)
	}
}

// The session is what a HANA administrator counts. A source that leaks one
// per pipeline exhausts the instance long before it exhausts the machine.
func TestCloseReleasesTheSession(t *testing.T) {
	const q = "SELECT * FROM SESSIONS"
	setScript(q, script{cols: []string{"A"}, kinds: []string{"NVARCHAR"},
		rows: [][]driver.Value{{"one"}}})
	before, closedBefore := connCounts()
	s, err := Open(context.Background(), cfg(q, nil))
	if err != nil {
		t.Fatal(err)
	}
	for {
		if _, _, err := s.Next(); err != nil {
			break
		}
	}
	if err := s.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	after, closedAfter := connCounts()
	if after <= before {
		t.Skip("the stub was not asked for a connection")
	}
	if closedAfter <= closedBefore {
		t.Errorf("Close left the session open: opened %d, closed %d", after, closedAfter)
	}
}

func TestOpeningHonoursACancelledContext(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := Open(ctx, cfg("SELECT 1", nil)); err == nil {
		t.Error("a cancelled context was ignored")
	}
}

func TestTheConnectorIsRegisteredUnderItsKind(t *testing.T) {
	r, err := connect.Lookup("hana")
	if err != nil {
		t.Fatal(err)
	}
	if r.Contract != connect.Version {
		t.Errorf("contract v%d, platform speaks v%d", r.Contract, connect.Version)
	}
	if r.Describe == "" {
		t.Error("no description for the authoring UI")
	}
}

func firstValue(t *testing.T, query string) string {
	t.Helper()
	s, err := Open(context.Background(), cfg(query, nil))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	v, _, err := s.Next()
	if err != nil {
		t.Fatal(err)
	}

	return v[0]
}
