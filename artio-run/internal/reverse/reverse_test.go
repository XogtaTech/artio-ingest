package reverse

import (
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/runstate"
)

const baseContract = `contract: 1
kind: reverse
name: chargeback-recon
purpose: chargeback
source:
  catalog: bank-lake
  table: raw.card_txn
  filter: "business_date = '${business_date}'"
columns:
  - name: txn_id
    type: bigint
  - name: customer_id
    type: bigint
  - name: card_number
    type: string
    reveal: {protection: vault-token, class: pci}
destination:
  connection: settlement
  kind: file
  path: out/chargebacks-${business_date}.csv
  format: csv
  mode: create
`

func write(t *testing.T, dir, name, body string) string {
	t.Helper()
	p := filepath.Join(dir, name)
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

// connsFile writes a connections file whose settlement entry is a local
// directory, with the path JSON-encoded (a Windows path has backslashes).
func connsFile(t *testing.T, dir, base string) string {
	t.Helper()
	b, _ := json.Marshal(map[string]any{"connections": map[string]any{
		"settlement": map[string]string{"driver": "file", "basePath": base}}})
	return write(t, dir, "conns.json", string(b))
}

func load(t *testing.T, body string) (*Contract, error) {
	t.Helper()
	return Load(write(t, t.TempDir(), "c.yaml", body))
}

func TestContractRefusesWhatCannotBeRevealed(t *testing.T) {
	for name, tc := range map[string]struct{ from, to, want string }{
		"mask":          {"protection: vault-token", "protection: mask", "irreversible"},
		"pseudonymize":  {"protection: vault-token", "protection: pseudonymize", "irreversible"},
		"fpe":           {"protection: vault-token", "protection: fpe", "not served yet"},
		"no purpose":    {"purpose: chargeback", "purpose: \"\"", "purpose"},
		"filter":        {"business_date = '${business_date}'", "card_number = 'x'", "revealed column"},
		"own permitted": {"mode: create\n", "mode: create\n  egress: permitted\n", "environment's to state"},
		"escape":        {"out/chargebacks", "../chargebacks", "base directory"},
		"bad format":    {"format: csv", "format: xml", "csv, fixed-width or parquet"},
		"not string":    {"type: string\n    reveal", "type: bigint\n    reveal", "is a string"},
		"no reveal":     {"    reveal: {protection: vault-token, class: pci}\n", "", "at least one column"},
	} {
		t.Run(name, func(t *testing.T) {
			_, err := load(t, strings.Replace(baseContract, tc.from, tc.to, 1))
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("want %q, got %v", tc.want, err)
			}
		})
	}
	if _, err := load(t, baseContract); err != nil {
		t.Fatal(err)
	}
}

func TestIsReverseOnlyForKindReverse(t *testing.T) {
	dir := t.TempDir()
	if ok, _ := IsReverse(write(t, dir, "r.yaml", baseContract)); !ok {
		t.Fatal("reverse contract not recognised")
	}
	if ok, _ := IsReverse(write(t, dir, "f.yaml", "contract: 1\nname: x\n")); ok {
		t.Fatal("forward contract taken for reverse")
	}
}

func TestEgressInReverse(t *testing.T) {
	c, err := load(t, baseContract)
	if err != nil {
		t.Fatal(err)
	}
	local := t.TempDir()
	cases := []struct {
		name   string
		conn   Connection
		run    string
		policy string
	}{
		{"local directory", Connection{Driver: "file", BasePath: local}, "", "permitted"},
		{"cloud bucket", Connection{Driver: "file", BasePath: "s3://bucket/settlement"}, "", "protected"},
		{"sftp unstated", Connection{Driver: "sftp", URL: "sftp://u@h/x"}, "", "protected"},
		{"sftp stated", Connection{Driver: "sftp", URL: "sftp://u@h/x", Egress: "permitted"}, "", "permitted"},
		{"run tightens", Connection{Driver: "file", BasePath: local}, "protected", "protected"},
		{"run cannot loosen", Connection{Driver: "sftp", URL: "sftp://u@h/x"}, "permitted", "protected"},
		{"entry protected", Connection{Driver: "file", BasePath: local, Egress: "protected"}, "", "protected"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dec, err := c.Egress(map[string]Connection{"settlement": tc.conn}, tc.run)
			if err != nil {
				t.Fatal(err)
			}
			if dec.Policy != tc.policy {
				t.Fatalf("policy %s (%s), want %s", dec.Policy, dec.Source, tc.policy)
			}
			err = c.CheckEgress(dec)
			if (err != nil) != (tc.policy == "protected") {
				t.Fatalf("check: %v", err)
			}
			if err != nil && !strings.Contains(err.Error(), `"card_number" (pci, revealed from vault-token)`) {
				t.Fatalf("refusal does not name the column: %v", err)
			}
		})
	}
	if _, err := c.Egress(map[string]Connection{"settlement": {Driver: "kafka"}}, ""); err == nil {
		t.Fatal("a kafka connection took a file destination")
	}
}

func TestSealedColumnsAreNotClear(t *testing.T) {
	keyFile := write(t, t.TempDir(), "r.pub", hex.EncodeToString(make([]byte, 1216)))
	c, err := load(t, baseContract+"sealed_export:\n  recipient: acquirer\n  recipient_key: "+keyFile+"\n  path: out/pans.sealed\n")
	if err != nil {
		t.Fatal(err)
	}
	if len(c.ClearColumns()) != 0 || len(c.SealedColumns()) != 1 {
		t.Fatalf("clear %v sealed %v", c.ClearColumns(), c.SealedColumns())
	}
	// A cloud destination receives no clear value, so egress does not refuse.
	dec, _ := c.Egress(map[string]Connection{"settlement": {Driver: "file", BasePath: "s3://b/x"}}, "")
	if err := c.CheckEgress(dec); err != nil {
		t.Fatal(err)
	}
	doc := c.DeliveryDocument()
	for _, col := range doc.Pipeline.Blocks[0].Columns {
		if col.Reveal != nil {
			t.Fatalf("sealed column %s revealed in the delivery", col.Name)
		}
	}
}

func TestDeliveryDocument(t *testing.T) {
	c, err := load(t, strings.Replace(baseContract, "  - name: card_number", `  - name: first_name
    type: string
    reveal: {protection: encrypt, class: pii, subject_column: customer_id, subject_type: customer}
  - name: card_number`, 1))
	if err != nil {
		t.Fatal(err)
	}
	doc := c.DeliveryDocument()
	b, _ := json.Marshal(doc)
	for _, want := range []string{`"version":"1.13"`, `"subjectColumn":"customer_id"`, `"column":"raw.card_txn.card_number"`,
		`"purpose":"chargeback"`, `"deliver":{"connection":"settlement","kind":"file"`, `"name":"business_date","type":"date"`} {
		if !strings.Contains(string(b), want) {
			t.Errorf("document lacks %s: %s", want, b)
		}
	}
}

// fakeToken is an unsigned JWT-shaped token; the fake vault does not verify.
func fakeToken(t *testing.T, dir string, claims map[string]any) string {
	p, _ := json.Marshal(claims)
	tok := "e30." + base64.RawURLEncoding.EncodeToString(p) + ".sig"
	return write(t, dir, "token", tok)
}

func fakeVault(t *testing.T, refuse map[string]string) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != checkPath || !strings.HasPrefix(r.Header.Get("Authorization"), "Bearer ") {
			http.NotFound(w, r)
			return
		}
		var req map[string]string
		_ = json.NewDecoder(r.Body).Decode(&req)
		w.Header().Set("X-Request-Id", "rid-"+req["column"])
		if reason, ok := refuse[req["column"]]; ok {
			w.WriteHeader(http.StatusForbidden)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": "reveal refused", "reason": reason})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"allowed": true, "grant": "g-" + req["purpose"],
			"not_after": "2030-01-01T00:00:00Z", "max_rows": 100, "remaining": 100})
	}))
}

func TestValidateChecksTheGrantPerColumn(t *testing.T) {
	dir := t.TempDir()
	c, _ := load(t, baseContract)
	conns := connsFile(t, dir, dir)
	tok := fakeToken(t, dir, map[string]any{"sub": "payments/chargeback-recon", "iss": "https://o", "run_id": "r1", "artio_purpose": "chargeback"})

	ok := fakeVault(t, nil)
	defer ok.Close()
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(EnvCustodyURI, ok.URL)
	checked, err := Validate(context.Background(), c, Options{ConnectionsFile: conns, TokenFile: tok}, true)
	if err != nil {
		t.Fatal(err)
	}
	if len(checked.Grants) != 1 || checked.Grants[0].Grant != "g-chargeback" || checked.Identity.Principal != "payments/chargeback-recon" {
		t.Fatalf("%+v", checked)
	}

	no := fakeVault(t, map[string]string{"raw.card_txn.card_number": "no-grant"})
	defer no.Close()
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(EnvCustodyURI, no.URL)
	_, err = Validate(context.Background(), c, Options{ConnectionsFile: conns, TokenFile: tok}, true)
	if err == nil || !strings.Contains(err.Error(), "reason no-grant") || !strings.Contains(err.Error(), `"card_number"`) {
		t.Fatalf("want a no-grant refusal naming the column, got %v", err)
	}

	// No token: validate says so, run refuses.
	if checked, err := Validate(context.Background(), c, Options{ConnectionsFile: conns}, false); err != nil || checked.Identity != nil {
		t.Fatalf("validate without a token: %v %+v", err, checked)
	}
	t.Setenv(EnvTokenFile, "")
	if _, err := Validate(context.Background(), c, Options{ConnectionsFile: conns}, true); err == nil {
		t.Fatal("run without a token was not refused")
	}

	// A vault unreachable at check time refuses before anything is read.
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(EnvCustodyURI, "http://127.0.0.1:1")
	if _, err := Validate(context.Background(), c, Options{ConnectionsFile: conns, TokenFile: tok}, true); err == nil {
		t.Fatal("unreachable vault did not refuse")
	}
}

// The vaults hand back clear values: https, or plain http to loopback only
// when ARTIO_ALLOW_LOOPBACK_HTTP=1 asks for it. ARTIO_REVEAL_ALLOW_PLAINTEXT,
// which let plain http reach any host, is gone.
func TestVaultLinksAreHTTPSOrDeclaredLoopback(t *testing.T) {
	for _, tc := range []struct{ custody, allow, refused string }{
		{"https://custody.internal:8443", "", ""},
		{"http://custody.internal:8443", "1", "https only"},
		{"http://127.0.0.1:8443", "", "ARTIO_ALLOW_LOOPBACK_HTTP=1"},
		{"http://127.0.0.1:8443", "1", ""},
		{"http://[::1]:8443", "1", ""},
	} {
		t.Setenv(AllowLoopbackHTTPEnv, tc.allow)
		t.Setenv("ARTIO_REVEAL_ALLOW_PLAINTEXT", "1") // no longer read
		t.Setenv(EnvCustodyURI, tc.custody)
		t.Setenv(EnvKeyringURI, "")
		_, err := VaultsFromEnv("")
		switch {
		case tc.refused == "" && err != nil:
			t.Errorf("%s refused: %v", tc.custody, err)
		case tc.refused != "" && (err == nil || !strings.Contains(err.Error(), tc.refused)):
			t.Errorf("%s (allow %q): err = %v; want %q", tc.custody, tc.allow, err, tc.refused)
		}
	}
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(EnvCustodyURI, "")
	t.Setenv(EnvKeyringURI, "http://keyring.internal:8080")
	if _, err := VaultsFromEnv(""); err == nil || !strings.Contains(err.Error(), EnvKeyringURI) {
		t.Fatalf("keyring over remote http: err = %v", err)
	}
}

// fakeETL is an artio-etl stand-in: it writes the result the test gives it
// and, for the tokens step, a CSV of tokens.
func fakeETL(t *testing.T, binDir, deliverResult string, deliverExit int) {
	if runtime.GOOS == "windows" {
		t.Skip("the artio-etl stand-in is a shell script")
	}
	script := `#!/bin/sh
doc=""; wh=""
while [ $# -gt 0 ]; do
  case "$1" in --file) doc=$2; shift;; --warehouse) wh=$2; shift;; esac; shift
done
case "$doc" in
*tokens.pipeline.json)
  mkdir -p "$wh/tokens"; printf 'card_number\n00000000000000a1\n00000000000000a2\n00000000000000a1\n' > "$wh/tokens/part-1.csv"
  echo '{"runId": "etl-tokens", "status": "succeeded", "targets": [{"rowCount": 3}]}'; exit 0;;
*)
  cat <<'EOF'
` + deliverResult + `
EOF
  exit ` + strconv.Itoa(deliverExit) + `;;
esac
`
	write(t, binDir, "artio-etl", script)
	if err := os.Chmod(filepath.Join(binDir, "artio-etl"), 0o700); err != nil {
		t.Fatal(err)
	}
}

func TestRunRecordsTheAuditJoin(t *testing.T) {
	dir := t.TempDir()
	c, _ := load(t, baseContract)
	path := write(t, dir, "c.yaml", baseContract)
	out := filepath.Join(dir, "out")
	conns := connsFile(t, dir, out)
	tok := fakeToken(t, dir, map[string]any{"sub": "payments/chargeback-recon", "iss": "https://o", "run_id": "orch-1"})
	v := fakeVault(t, nil)
	defer v.Close()
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(EnvCustodyURI, v.URL)
	bin := filepath.Join(dir, "bin")
	fakeETL(t, bin, `{"runId": "etl-1", "status": "succeeded", "rowsRead": {"delivered": 3},
 "deliveries": [{"kind": "file", "rowCount": 3, "status": "committed"}],
 "reveals": [{"name": "card_number", "column": "raw.card_txn.card_number", "requests": 1, "values": 2, "requestIds": ["v-1"]}]}`, 0)
	state := filepath.Join(dir, "state")
	err := Run(context.Background(), c, path, Options{StateDir: state, BinDir: bin, ConnectionsFile: conns, TokenFile: tok, BusinessDate: "2026-12-18"})
	if err != nil {
		t.Fatal(err)
	}
	m := readRun(t, state)
	if m.Outcome != "succeeded" || !m.Destination.Committed || m.Rows.Delivered != 3 || m.Principal.Principal != "payments/chargeback-recon" {
		t.Fatalf("%+v", m)
	}
	join := strings.Join(m.AuditJoin.VaultRequestIDs, ",")
	if join != "rid-raw.card_txn.card_number,v-1" || m.AuditJoin.TokenRunID != "orch-1" || m.AuditJoin.EngineRunIDs[0] != "etl-1" {
		t.Fatalf("audit join %+v", m.AuditJoin)
	}
	if m.Columns[2].Grant != "g-chargeback" || m.Columns[2].Values != 2 {
		t.Fatalf("column record %+v", m.Columns[2])
	}
}

func TestSealedPartialRemovedWhenDeliveryFails(t *testing.T) {
	dir := t.TempDir()
	keyFile := write(t, dir, "r.pub", hex.EncodeToString(make([]byte, 1216)))
	body := baseContract + "sealed_export:\n  recipient: acquirer\n  recipient_key: " + keyFile + "\n  path: out/pans-${business_date}.sealed\n"
	c, err := load(t, body)
	if err != nil {
		t.Fatal(err)
	}
	path := write(t, dir, "c.yaml", body)
	base := filepath.Join(dir, "dest")
	conns := connsFile(t, dir, base)
	tok := fakeToken(t, dir, map[string]any{"sub": "p/j", "iss": "https://o"})
	var exported []string
	v := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case checkPath:
			_ = json.NewEncoder(w).Encode(map[string]any{"allowed": true, "grant": "bulk"})
		case exportPath:
			var req struct{ Tokens []string }
			_ = json.NewDecoder(r.Body).Decode(&req)
			exported = req.Tokens
			w.Header().Set("Trailer", "X-Rows, X-Missing-Count")
			w.Header().Set("X-Request-Id", "export-1")
			_, _ = w.Write([]byte("sealed-bytes"))
			w.Header().Set("X-Rows", "2")
			w.Header().Set("X-Missing-Count", "0")
		}
	}))
	defer v.Close()
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(EnvCustodyURI, v.URL)
	bin := filepath.Join(dir, "bin")
	fakeETL(t, bin, `{"runId": "etl-2", "status": "failed", "error": {"code": "REVEAL_FAILED", "message": "vault unreachable"}}`, 1)
	state := filepath.Join(dir, "state")
	err = Run(context.Background(), c, path, Options{StateDir: state, BinDir: bin, ConnectionsFile: conns, TokenFile: tok, BusinessDate: "2026-12-18"})
	if err == nil || !strings.Contains(err.Error(), "REVEAL_FAILED") {
		t.Fatalf("want the delivery failure, got %v", err)
	}
	if len(exported) != 2 {
		t.Fatalf("export asked for %v, want the two distinct tokens", exported)
	}
	entries, _ := os.ReadDir(filepath.Join(base, "out"))
	if len(entries) != 0 {
		t.Fatalf("destination holds %v after a failed run", entries)
	}
	m := readRun(t, state)
	if m.Outcome != "failed" || m.Sealed == nil || m.Sealed.Committed || m.Sealed.RequestID != "export-1" {
		t.Fatalf("%+v %+v", m, m.Sealed)
	}

	// And with the delivery succeeding, the sealed file is committed.
	fakeETL(t, bin, `{"runId": "etl-3", "status": "succeeded", "deliveries": [{"kind": "file", "rowCount": 3, "status": "committed"}]}`, 0)
	if err := Run(context.Background(), c, path, Options{StateDir: filepath.Join(dir, "state2"), BinDir: bin, ConnectionsFile: conns, TokenFile: tok, BusinessDate: "2026-12-18"}); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(filepath.Join(base, "out", "pans-2026-12-18.sealed"))
	if err != nil || string(b) != "sealed-bytes" {
		t.Fatalf("sealed file %q %v", b, err)
	}
}

// E-7: a sealed export whose path runs through a symlinked directory is
// refused before the vault is asked, and nothing is written at the link's
// target.
func TestASealedExportThroughASymlinkedDirectoryIsRefused(t *testing.T) {
	dir := t.TempDir()
	keyFile := write(t, dir, "r.pub", hex.EncodeToString(make([]byte, 1216)))
	body := baseContract + "sealed_export:\n  recipient: acquirer\n  recipient_key: " + keyFile + "\n  path: out/pans-${business_date}.sealed\n"
	c, err := load(t, body)
	if err != nil {
		t.Fatal(err)
	}
	path := write(t, dir, "c.yaml", body)
	base, outside := filepath.Join(dir, "dest"), t.TempDir()
	if err := os.MkdirAll(base, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(base, "out")); err != nil {
		t.Fatal(err)
	}
	conns := connsFile(t, dir, base)
	tok := fakeToken(t, dir, map[string]any{"sub": "p/j", "iss": "https://o"})
	exported := false
	v := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case checkPath:
			_ = json.NewEncoder(w).Encode(map[string]any{"allowed": true, "grant": "bulk"})
		case exportPath:
			exported = true
			w.Header().Set("Trailer", "X-Rows, X-Missing-Count")
			_, _ = w.Write([]byte("sealed-bytes"))
			w.Header().Set("X-Rows", "2")
			w.Header().Set("X-Missing-Count", "0")
		}
	}))
	defer v.Close()
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(EnvCustodyURI, v.URL)
	bin := filepath.Join(dir, "bin")
	fakeETL(t, bin, `{"runId": "etl-3", "status": "succeeded", "deliveries": [{"kind": "file", "rowCount": 3, "status": "committed"}]}`, 0)
	err = Run(context.Background(), c, path, Options{StateDir: filepath.Join(dir, "state"), BinDir: bin, ConnectionsFile: conns, TokenFile: tok, BusinessDate: "2026-12-18"})
	if err == nil || !strings.Contains(err.Error(), "symbolic link") {
		t.Fatalf("sealed export through a symlink: %v", err)
	}
	if exported {
		t.Fatal("the vault was asked to export")
	}
	if entries, _ := os.ReadDir(outside); len(entries) != 0 {
		t.Fatalf("written outside the base: %v", entries)
	}
}

func readRun(t *testing.T, state string) Manifest {
	t.Helper()
	matches, _ := filepath.Glob(filepath.Join(state, "*", "runs", "*", "run.json"))
	if len(matches) == 0 {
		t.Fatal("no run.json")
	}
	b, err := os.ReadFile(matches[len(matches)-1])
	if err != nil {
		t.Fatal(err)
	}
	var m Manifest
	if err := json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	return m
}

// kafkaContract delivers baseContract's columns to a Kafka topic.
func kafkaContract() string {
	return strings.Replace(baseContract, `destination:
  connection: settlement
  kind: file
  path: out/chargebacks-${business_date}.csv
  format: csv
  mode: create
`, `destination:
  connection: settlement
  kind: kafka
  topic: chargebacks
`, 1)
}

func kafkaConns(t *testing.T, dir string, props, refs map[string]string) string {
	t.Helper()
	entry := map[string]any{"driver": "kafka", "egress": "permitted", "properties": props}
	if refs != nil {
		entry["propertiesRef"] = refs
	}
	b, _ := json.Marshal(map[string]any{"connections": map[string]any{"settlement": entry}})
	return write(t, dir, "kafka-conns.json", string(b))
}

func TestKafkaTransportInReverse(t *testing.T) {
	brokers := "kafka.internal:9093"
	cases := []struct {
		name      string
		revealed  bool
		props     map[string]string
		refs      map[string]string
		refused   string // refusal fragment; "" for accepted
		transport string
		note      string // fragment of the note; "" for none
	}{
		{"revealed over tls", true, map[string]string{"brokers": brokers, "tls": "true"}, nil, "", "tls", ""},
		{"revealed over tls 1, PLAIN", true, map[string]string{"brokers": brokers, "tls": "1", "sasl_mechanism": "PLAIN"}, nil, "", "tls", ""},
		{"revealed over TRUE", true, map[string]string{"brokers": brokers, "tls": "TRUE"}, nil, "", "tls", ""},
		{"revealed, tls absent", true, map[string]string{"brokers": brokers}, nil, "", "plaintext", `revealed columns ("card_number") travel to kafka topic chargebacks`},
		{"revealed, tls false", true, map[string]string{"brokers": brokers, "tls": "false"}, nil, "", "plaintext", "unencrypted"},
		{"revealed, PLAIN without tls", true, map[string]string{"brokers": brokers, "sasl_mechanism": "plain"}, nil, "", "plaintext", "SASL PLAIN password unencrypted"},
		{"nothing revealed, plaintext", false, map[string]string{"brokers": brokers, "tls": "0"}, nil, "", "plaintext", ""},
		{"mistyped tls", false, map[string]string{"brokers": brokers, "tls": "yes"}, nil, `tls is "yes"`, "", ""},
		{"mistyped tls on", true, map[string]string{"brokers": brokers, "tls": "ture"}, nil, `tls is "ture"`, "", ""},
		{"tls on", true, map[string]string{"brokers": brokers, "tls": "on"}, nil, `tls is "on"`, "", ""},
		{"tls empty", true, map[string]string{"brokers": brokers, "tls": ""}, nil, `tls is ""`, "", ""},
		{"tls with spaces", true, map[string]string{"brokers": brokers, "tls": " true"}, nil, `tls is " true"`, "", ""},
		{"tls_ca without tls", true, map[string]string{"brokers": brokers, "tls_ca": "-----BEGIN CERTIFICATE-----"}, nil, "names a tls_ca but tls is not true", "", ""},
		{"tls_ca by reference, tls false", true, map[string]string{"brokers": brokers, "tls": "false"}, map[string]string{"tls_ca": "env:CA"}, "names a tls_ca but tls is not true", "", ""},
		{"tls_ca with tls", true, map[string]string{"brokers": brokers, "tls": "true", "tls_ca": "-----BEGIN CERTIFICATE-----"}, nil, "", "tls", ""},
		{"tls by reference", true, map[string]string{"brokers": brokers}, map[string]string{"tls": "env:KAFKA_TLS"}, "", "unknown", "gives tls as a reference"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			c, err := load(t, kafkaContract())
			if err != nil {
				t.Fatal(err)
			}
			if !tc.revealed {
				// A loaded reverse contract reveals at least one column; drop
				// it to check a delivery that carries none.
				for i := range c.Columns {
					c.Columns[i].Reveal = nil
				}
			}
			conns := kafkaConns(t, dir, tc.props, tc.refs)
			checked, err := Validate(context.Background(), c, Options{ConnectionsFile: conns}, false)
			if tc.refused != "" {
				if err == nil || !strings.Contains(err.Error(), tc.refused) {
					t.Fatalf("want a refusal with %q, got %v", tc.refused, err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if checked.Egress.Transport != tc.transport {
				t.Fatalf("transport %q, want %q", checked.Egress.Transport, tc.transport)
			}
			if note := checked.Egress.TransportNote; (tc.note == "") != (note == "") || !strings.Contains(note, tc.note) {
				t.Fatalf("note %q, want %q", note, tc.note)
			}
			if checked.Egress.CarriesRevealed != tc.revealed {
				t.Fatalf("carries_revealed %v, want %v", checked.Egress.CarriesRevealed, tc.revealed)
			}
		})
	}
}

// A malformed tls stops run before the vault is asked or artio-etl is
// started.
func TestKafkaMalformedTLSRefusedBeforeAnyRow(t *testing.T) {
	dir := t.TempDir()
	body := kafkaContract()
	c, err := load(t, body)
	if err != nil {
		t.Fatal(err)
	}
	path := write(t, dir, "c.yaml", body)
	conns := kafkaConns(t, dir, map[string]string{"brokers": "kafka.internal:9092", "tls": "on"}, nil)
	tok := fakeToken(t, dir, map[string]any{"sub": "payments/chargeback-recon", "iss": "https://o", "run_id": "orch-1"})
	asked := false
	v := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked = true
		http.Error(w, "no", http.StatusForbidden)
	}))
	defer v.Close()
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(EnvCustodyURI, v.URL)
	bin := filepath.Join(dir, "bin")
	fakeETL(t, bin, `{"runId": "etl-1", "status": "succeeded"}`, 0)
	state := filepath.Join(dir, "state")
	err = Run(context.Background(), c, path, Options{StateDir: state, BinDir: bin, ConnectionsFile: conns, TokenFile: tok, BusinessDate: "2026-12-18"})
	if err == nil || !strings.Contains(err.Error(), `tls is "on"`) {
		t.Fatalf("want a malformed-tls refusal, got %v", err)
	}
	if asked {
		t.Fatal("the vault was asked before the setting was refused")
	}
	if st := stateOf(t, c, Options{StateDir: state}); st.Data != runstate.DataNotCommitted {
		t.Fatalf("state %+v", st)
	}
}

// Revealed columns over plaintext are delivered, and run.json says so.
func TestKafkaPlaintextIsRecordedNotRefused(t *testing.T) {
	dir := t.TempDir()
	body := kafkaContract()
	c, err := load(t, body)
	if err != nil {
		t.Fatal(err)
	}
	path := write(t, dir, "c.yaml", body)
	conns := kafkaConns(t, dir, map[string]string{"brokers": "kafka.internal:9092", "sasl_mechanism": "PLAIN"}, nil)
	tok := fakeToken(t, dir, map[string]any{"sub": "payments/chargeback-recon", "iss": "https://o", "run_id": "orch-1"})
	v := fakeVault(t, nil)
	defer v.Close()
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(EnvCustodyURI, v.URL)
	bin := filepath.Join(dir, "bin")
	fakeETL(t, bin, `{"runId": "etl-1", "status": "succeeded", "rowsRead": {"delivered": 3},
 "deliveries": [{"kind": "kafka", "rowCount": 3, "status": "committed"}],
 "reveals": [{"name": "card_number", "column": "raw.card_txn.card_number", "requests": 1, "values": 2, "requestIds": ["v-1"]}]}`, 0)
	state := filepath.Join(dir, "state")
	if err := Run(context.Background(), c, path, Options{StateDir: state, BinDir: bin, ConnectionsFile: conns, TokenFile: tok, BusinessDate: "2026-12-18"}); err != nil {
		t.Fatal(err)
	}
	m := readRun(t, state)
	if m.Outcome != "succeeded" || m.Destination.Transport != "plaintext" || !m.Destination.CarriesRevealed ||
		!strings.Contains(m.Destination.TransportNote, `revealed columns ("card_number")`) ||
		!strings.Contains(m.Destination.TransportNote, "SASL PLAIN") {
		t.Fatalf("outcome %s, transport %q, note %q", m.Outcome, m.Destination.Transport, m.Destination.TransportNote)
	}
}
