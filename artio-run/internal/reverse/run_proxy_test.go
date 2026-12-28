package reverse

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// run.json records the outbound proxy the run used, credentials redacted, or
// null; a malformed proxy variable refuses the run before it starts.
func TestRunRecordsTheProxy(t *testing.T) {
	dir := t.TempDir()
	c, _ := load(t, baseContract)
	path := write(t, dir, "c.yaml", baseContract)
	conns := connsFile(t, dir, filepath.Join(dir, "out"))
	tok := fakeToken(t, dir, map[string]any{"sub": "payments/chargeback-recon", "iss": "https://o", "run_id": "orch-1"})
	v := fakeVault(t, nil)
	defer v.Close()
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(EnvCustodyURI, v.URL)
	bin := filepath.Join(dir, "bin")
	fakeETL(t, bin, `{"runId": "etl-1", "status": "succeeded", "rowsRead": {"delivered": 3},
 "deliveries": [{"kind": "file", "rowCount": 3, "status": "committed"}]}`, 0)
	run := func(state string) error {
		return Run(context.Background(), c, path, Options{StateDir: state, BinDir: bin, ConnectionsFile: conns, TokenFile: tok, BusinessDate: "2026-12-18"})
	}

	clearProxyEnv(t)
	t.Setenv("HTTPS_PROXY", "http://alice:s3cret@proxy.corp.example:3128")
	state := filepath.Join(dir, "state-proxied")
	if err := run(state); err != nil {
		t.Fatal(err)
	}
	m := readRun(t, state)
	if m.Proxy == nil || *m.Proxy != "http://REDACTED@proxy.corp.example:3128" {
		t.Fatalf("run.json proxy = %v", m.Proxy)
	}
	raw := runJSON(t, state)
	if strings.Contains(raw, "s3cret") || strings.Contains(raw, "alice") {
		t.Fatalf("run.json carries the proxy credentials:\n%s", raw)
	}

	clearProxyEnv(t)
	state = filepath.Join(dir, "state-direct")
	if err := run(state); err != nil {
		t.Fatal(err)
	}
	if raw := runJSON(t, state); !strings.Contains(raw, `"proxy": null`) {
		t.Fatalf("a direct run does not record proxy null:\n%s", raw)
	}

	t.Setenv("HTTPS_PROXY", "http://proxy.corp.example:port")
	state = filepath.Join(dir, "state-malformed")
	if err := run(state); err == nil || !strings.Contains(err.Error(), "HTTPS_PROXY") {
		t.Fatalf("malformed HTTPS_PROXY: err = %v", err)
	}
	if runs, _ := filepath.Glob(filepath.Join(state, "*", "runs", "*", "run.json")); len(runs) != 0 {
		t.Fatalf("the refused run went on: %v", runs)
	}
}

func runJSON(t *testing.T, state string) string {
	t.Helper()
	matches, _ := filepath.Glob(filepath.Join(state, "*", "runs", "*", "run.json"))
	if len(matches) == 0 {
		t.Fatal("no run.json")
	}
	b, err := os.ReadFile(matches[0])
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}
