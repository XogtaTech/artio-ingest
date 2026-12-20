package main

import (
	"bytes"
	"database/sql"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// setSecretFile puts value in an owner-only file and points NAME_FILE at it,
// clearing NAME, as artio-run hands a secret over.
func setSecretFile(t *testing.T, name, value string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), strings.ToLower(name))
	if err := os.WriteFile(p, []byte(value+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv(name, "")
	t.Setenv(name+secretenv.FileSuffix, p)
	return p
}

func setDSNFile(t *testing.T, value string) string {
	t.Helper()
	return setSecretFile(t, DSNEnv, value)
}

// strictSecrets clears the opt-in, so the test sees the default.
func strictSecrets(t *testing.T) {
	t.Helper()
	// Registered first, so it runs last: once the variables below are
	// restored, the process-wide mode is read from them again rather than
	// left as the last test configured it.
	t.Cleanup(func() { _ = secretenv.Configure(false, false) })
	t.Setenv(secretenv.AllowEnvVar, "")
	t.Setenv(secretenv.RequireFilesVar, "")
	t.Setenv(DSNEnv+secretenv.FileSuffix, "")
	t.Setenv(DSNPreviousEnv, "")
	t.Setenv(DSNPreviousEnv+secretenv.FileSuffix, "")
}

// A plain PARQ_DSN is refused by default, with the error every other Artio
// secret gives: it names the variable to move and the opt-in, never the value.
func TestPlainPARQDSNIsRefused(t *testing.T) {
	strictSecrets(t)
	t.Setenv(DSNEnv, "postgres://u:hunter2@db/x")

	_, err := resolveDSN("postgres", dsnReference)
	if !errors.Is(err, secretenv.ErrEnvRefused) {
		t.Fatalf("sql: err = %v, want ErrEnvRefused", err)
	}
	for _, want := range []string{"PARQ_DSN is set", "PARQ_DSN_FILE", "-allow-env-secrets", "ARTIO_ALLOW_ENV_SECRETS=1"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("refusal %q does not mention %q", err, want)
		}
	}
	if strings.Contains(err.Error(), "hunter2") {
		t.Errorf("the refusal carries the password: %q", err)
	}

	// The connector path reads the same variable the same way.
	if _, err := credentialFromEnv(nil); !errors.Is(err, secretenv.ErrEnvRefused) {
		t.Fatalf("connect: err = %v, want ErrEnvRefused", err)
	}
	// And so does the rotation's previous version.
	t.Setenv(DSNEnv, "")
	t.Setenv(DSNPreviousEnv, "postgres://u:old@db/x")
	if _, err := resolveDSN("sqlite", "/data/x.db"); !errors.Is(err, secretenv.ErrEnvRefused) ||
		!strings.Contains(err.Error(), "PARQ_DSN_PREVIOUS_FILE") {
		t.Fatalf("previous: err = %v, want a refusal naming PARQ_DSN_PREVIOUS_FILE", err)
	}
}

// PARQ_DSN_FILE is read, trimmed, and stands in for ${PARQ_DSN}; -dsn may be
// left off altogether.
func TestPARQDSNFileIsRead(t *testing.T) {
	strictSecrets(t)
	setDSNFile(t, "postgres://u:s3cret@db:5432/x?sslmode=disable")

	if got := defaultDSN(""); got != dsnReference {
		t.Fatalf("default -dsn = %q, want %q", got, dsnReference)
	}
	got, err := resolveDSN("postgres", dsnReference)
	if err != nil || got != "postgres://u:s3cret@db:5432/x?sslmode=disable" {
		t.Fatalf("resolveDSN = %q, %v", got, err)
	}
	if v, err := credentialFromEnv(nil); err != nil || v != "postgres://u:s3cret@db:5432/x?sslmode=disable" {
		t.Fatalf("credentialFromEnv = %q, %v", v, err)
	}

	// Any other reference in -dsn is a secret too, read the same way.
	setSecretFile(t, "SRC_PASSWORD", "pw")
	got, err = resolveDSN("postgres", "postgres://u:${SRC_PASSWORD}@db/x")
	if err != nil || got != "postgres://u:pw@db/x" {
		t.Fatalf("embedded reference = %q, %v", got, err)
	}
	t.Setenv("SRC_PASSWORD_FILE", "")
	t.Setenv("SRC_PASSWORD", "pw")
	if _, err := resolveDSN("postgres", "postgres://u:${SRC_PASSWORD}@db/x"); !errors.Is(err, secretenv.ErrEnvRefused) {
		t.Fatalf("embedded plain reference: err = %v, want ErrEnvRefused", err)
	}
}

// A PARQ_DSN_FILE that group or other can read is refused, as every secret
// file is. (Windows has no mode bits; secretenv's own tests cover its ACLs.)
func TestPARQDSNFileMustBeOwnerOnly(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("mode bits; the access control list check is tested in artio-secrets")
	}
	strictSecrets(t)
	p := setDSNFile(t, "postgres://u:s3cret@db/x")
	if err := os.Chmod(p, 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := resolveDSN("postgres", dsnReference); !errors.Is(err, secretenv.ErrPermissions) {
		t.Fatalf("sql: err = %v, want ErrPermissions", err)
	}
	if _, err := credentialFromEnv(nil); !errors.Is(err, secretenv.ErrPermissions) {
		t.Fatalf("connect: err = %v, want ErrPermissions", err)
	}
}

// Opted in, the plain variable is used, with one warning naming it and never
// its value. Run in a child process: secretenv warns once per process, and
// another test reaching PARQ_DSN first would take the warning.
func TestPARQDSNOptInWarnsOnce(t *testing.T) {
	if os.Getenv("ARTIO_DSN_WARN_CHILD") == "1" {
		for i := 0; i < 3; i++ {
			got, err := resolveDSN("postgres", dsnReference)
			if err != nil || got != "postgres://u:hunter2@db/x" {
				t.Fatalf("resolveDSN = %q, %v", got, err)
			}
			if _, err := credentialFromEnv(nil); err != nil {
				t.Fatal(err)
			}
		}
		return
	}
	// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- test-only: re-executes this test binary (os.Args[0]) with a fixed -test.run pattern, argv form, no shell
	cmd := exec.Command(os.Args[0], "-test.run=^TestPARQDSNOptInWarnsOnce$", "-test.count=1")
	cmd.Env = append(os.Environ(), "ARTIO_DSN_WARN_CHILD=1", secretenv.AllowEnvVar+"=1",
		DSNEnv+"=postgres://u:hunter2@db/x", DSNEnv+"_FILE=", DSNPreviousEnv+"=", DSNPreviousEnv+"_FILE=")
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if out, err := cmd.Output(); err != nil {
		t.Fatalf("child: %v\n%s\n%s", err, out, stderr.String())
	}
	log := stderr.String()
	if n := strings.Count(log, "warning: PARQ_DSN was read from the environment"); n != 1 {
		t.Fatalf("%d warnings, want 1:\n%s", n, log)
	}
	if !strings.Contains(log, "PARQ_DSN_FILE") || strings.Contains(log, "hunter2") {
		t.Fatalf("warning: %q", log)
	}
}

// A password typed into -dsn is on the command line, which every user on the
// host can read. It is refused like a plain variable; a reference, or a DSN
// with no password at all, is not.
func TestALiteralPasswordOnTheCommandLineIsRefused(t *testing.T) {
	strictSecrets(t)
	setSecretFile(t, "PW", "pw")
	for _, tc := range []struct {
		driver, dsn string
		literal     bool
	}{
		{"postgres", "postgres://u:hunter2@db:5432/x", true},
		{"postgres", "host=db user=u password=hunter2 dbname=x", true},
		{"sqlserver", "sqlserver://sa:hunter2@db:1433?database=x", true},
		{"oracle", "oracle://system:hunter2@db:1521/FREEPDB1", true},
		{"mysql", "u:hunter2@tcp(db:3306)/x", true},
		{"postgres", "postgres://u:${PW}x@db/x", true}, // part typed, part referenced
		{"postgres", "${PARQ_DSN}", false},
		{"postgres", "$PARQ_DSN", false},
		{"postgres", "postgres://u:${PW}@db/x", false},
		{"postgres", "host=db user=u password=${PW} dbname=x", false},
		{"mysql", "u:${PW}@tcp(db:3306)/x?parseTime=true", false},
		{"sqlserver", "sqlserver://sa:${PW}@db:1433?database=x", false},
		// The estate's source job: the password is in a passfile.
		{"postgres", "postgres://src_app@127.0.0.1:5433/cards?sslmode=disable&passfile=/etc/xogta/source-secrets/source-pgpass", false},
		{"sqlite", "/var/lib/data/x.db", false},
		{"db2", "x", false},
	} {
		if got := dsnCarriesLiteralPassword(tc.driver, tc.dsn); got != tc.literal {
			t.Errorf("%s %q: literal = %v, want %v", tc.driver, tc.dsn, got, tc.literal)
			continue
		}
		if tc.dsn == dsnReference || tc.dsn == "$PARQ_DSN" {
			continue // resolving needs PARQ_DSN, which this test does not set
		}
		_, err := resolveDSN(tc.driver, tc.dsn)
		if tc.literal != errors.Is(err, secretenv.ErrEnvRefused) {
			t.Errorf("%s %q: err = %v", tc.driver, tc.dsn, err)
		}
		if err != nil && (strings.Contains(err.Error(), "hunter2") || !strings.Contains(err.Error(), "PARQ_DSN_FILE")) {
			t.Errorf("%s %q: refusal %q", tc.driver, tc.dsn, err)
		}
	}

	// Opted in, it is used.
	t.Setenv(secretenv.AllowEnvVar, "1")
	var warn bytes.Buffer
	old := secretenv.WarnOut
	secretenv.WarnOut = &warn
	t.Cleanup(func() { secretenv.WarnOut = old })
	if got, err := resolveDSN("postgres", "postgres://u:hunter2@db/x"); err != nil || got != "postgres://u:hunter2@db/x" {
		t.Fatalf("opted in: %q, %v", got, err)
	}
	if strings.Contains(warn.String(), "hunter2") {
		t.Fatalf("the warning carries the password: %q", warn.String())
	}
}

// End to end through the sql command: a plain PARQ_DSN stops the run before a
// connection is opened, and PARQ_DSN_FILE with no -dsn reads the database.
func TestSQLReadsTheDSNFromItsFile(t *testing.T) {
	strictSecrets(t)
	db := filepath.Join(t.TempDir(), "src.db")
	seedSQLite(t, db)

	t.Setenv(DSNEnv, db)
	out := filepath.Join(t.TempDir(), "o.parquet")
	if _, rc := stdoutOf(t, func() int {
		return runSQL([]string{"-driver", "sqlite", "-dsn", dsnReference, "-from-table", "t", "-out", out})
	}); rc != 2 {
		t.Fatalf("plain PARQ_DSN: exit %d, want 2", rc)
	}

	setDSNFile(t, db)
	if _, rc := stdoutOf(t, func() int {
		return runSQL([]string{"-driver", "sqlite", "-from-table", "t", "-out", out})
	}); rc != 0 {
		t.Fatalf("PARQ_DSN_FILE: exit %d", rc)
	}
	if _, err := os.Stat(out); err != nil {
		t.Fatal(err)
	}
}

func seedSQLite(t *testing.T, path string) {
	t.Helper()
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(`CREATE TABLE t (id INTEGER NOT NULL, name TEXT); INSERT INTO t VALUES (1, 'a'), (2, 'b')`); err != nil {
		t.Fatal(err)
	}
}
