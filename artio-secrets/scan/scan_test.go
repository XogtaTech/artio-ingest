package scan

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func rules(fs []Finding) string {
	var out []string
	for _, f := range fs {
		out = append(out, f.Rule)
	}
	return strings.Join(out, ",")
}

func TestReferencesAndPlaceholdersPassAndLiteralsDoNot(t *testing.T) {
	doc := `
contract: 1
source:
  kind: sql
  dsn_ref: env:PATIENT_DSN
  password: ""
transfer:
  auth_ref: vault:secret/data/claims-transfer
  auth_ref2: awssm:prod/claims#dsn
destination:
  catalog:
    props_ref: env:CATALOG_PROPS
    auth_mode: mtls
    token_env: GITHUB_TOKEN
    token_file: ~/.config/gh/token
    password: ${DB_PASSWORD}
    secret: CHANGEME
    api_key_required: true
    max_tokens: 200
`
	if fs := Bytes("ok.yaml", []byte(doc)); len(fs) != 0 {
		t.Fatalf("clean contract flagged: %v", fs)
	}
	bad := `
source:
  dsn_ref: postgres://app:hunter2@db.internal:5432/claims
  password: hunter2
  token_env: "ghp_abcdefghijklmnopqrstuvwxyz0123456789ABCD"
transfer:
  auth_ref: env:OK
  sas: "https://acct.blob.core.windows.net/c?sv=2020&sig=abcdefghijklmnopqrstuvwxyz1234567890%2B"
  aws_access_key_id: AKIAIOSFODNN7EXAMPLE
  secret_access_key: wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY
key: |
  -----BEGIN RSA PRIVATE KEY-----
jwt: ` + "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9" + "." + "eyJzdWIiOiIxMjM0NTY3ODkwIn0" + "." + "SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c" + `
vault_token: hvs.CAESIJ7Zj6Qv0mM1234567890abcdefghijklmnop
`
	fs := Bytes("bad.yaml", []byte(bad))
	got := rules(fs)
	for _, want := range []string{"credential-field", "url-userinfo", "github-token", "azure-sas", "aws-access-key", "private-key", "jwt", "vault-token"} {
		if !strings.Contains(got, want) {
			t.Errorf("missing %s in %s", want, got)
		}
	}
	for _, f := range fs {
		if strings.Contains(f.Excerpt, "hunter2") || strings.Contains(f.Excerpt, "wJalrXUtnFEMI/K7MDENG") || strings.Contains(f.Excerpt, "SflKxwRJ") {
			t.Errorf("the report repeats the secret: %s", f)
		}
	}
	// The dsn_ref holding a URL is both a bad reference and a URL with a
	// password; both say so.
	var dsnFindings int
	for _, f := range fs {
		if f.Line == 3 {
			dsnFindings++
		}
	}
	if dsnFindings != 2 {
		t.Errorf("dsn_ref line: %d findings, want credential-field and url-userinfo", dsnFindings)
	}
}

func TestKeysMatchOnWholeSegmentsOnly(t *testing.T) {
	doc := "author_npi: 1234567890\ntokenization: fpe\njs-tokens: ^4.0.0\nGF_AUTH_ANONYMOUS_ORG_ROLE: Viewer\nauthority: MDM\n"
	if fs := Bytes("x.yaml", []byte(doc)); len(fs) != 0 {
		t.Fatalf("non-credential keys flagged: %v", fs)
	}
	doc = "api_token: abc123def456\nbasic-auth: user:pw\npassword_hash: $2b$12$abcdefghijklmnop\nPOSTGRES_PASSWORD: dev\n"
	if fs := Bytes("y.yaml", []byte(doc)); len(fs) != 4 {
		t.Fatalf("credential keys not flagged: %v", fs)
	}
}

func TestJSONFieldsAndCommentsAndAllowMarkers(t *testing.T) {
	doc := `{
  "dsn_ref": "env:DSN",
  "password": "literal-pw",
  "note": "postgres://u:p@h/d",
  "fixture": "postgres://u:p@h/d"  // secrets:allow
}`
	fs := Bytes("c.json", []byte(doc))
	if rules(fs) != "credential-field,url-userinfo" {
		t.Fatalf("%v", fs)
	}
	if fs[0].Line != 3 || fs[1].Line != 4 {
		t.Fatalf("%v", fs)
	}
	yaml := "password: real  # secrets:allow\n# password: in-a-comment\nauth: bearer\n"
	if fs := Bytes("y.yaml", []byte(yaml)); len(fs) != 0 {
		t.Fatalf("allow marker or comment flagged: %v", fs)
	}
}

func TestPathsWalksContractsAndSkipsWhatItShould(t *testing.T) {
	dir := t.TempDir()
	os.MkdirAll(filepath.Join(dir, "contracts", "node_modules"), 0o755)
	os.WriteFile(filepath.Join(dir, "contracts", "a.yaml"), []byte("dsn_ref: env:A\n"), 0o644)
	os.WriteFile(filepath.Join(dir, "contracts", "b.yml"), []byte("password: leaked\n"), 0o644)
	os.WriteFile(filepath.Join(dir, "contracts", "node_modules", "c.json"), []byte(`{"password":"x"}`), 0o644)
	os.WriteFile(filepath.Join(dir, "contracts", "notes.md"), []byte("password: prose\n"), 0o644)
	fs, err := Paths([]string{dir}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(fs) != 1 || !strings.HasSuffix(fs[0].File, "b.yml") {
		t.Fatalf("%v", fs)
	}
}
