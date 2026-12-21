package reverse

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// The egress case list artio-etl runs too (artio-etl
// testdata/egress/conformance.json; this copy is kept identical): a
// destination's connections entry gets the same answer from Artio Run as
// from artio-etl run directly, so the composed path never refuses in one and
// allows in the other.
func TestEgressConformance(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("testdata", "egress-conformance.json"))
	if err != nil {
		t.Fatal(err)
	}
	// @ABS@ is an absolute directory on this host, written with forward
	// slashes so it needs no JSON escaping (a drive path on Windows).
	raw = []byte(strings.ReplaceAll(string(raw), "@ABS@", strings.TrimSuffix(filepath.ToSlash(t.TempDir()), "/")))
	var list struct {
		Connections []struct {
			Name      string      `json:"name"`
			Kind      string      `json:"kind"`
			Entry     *Connection `json:"entry"`
			RunEgress string      `json:"runEgress"`
			Clear     string      `json:"clear"`
		} `json:"connections"`
	}
	if err := json.Unmarshal(raw, &list); err != nil {
		t.Fatal(err)
	}
	if len(list.Connections) == 0 {
		t.Fatal("no cases")
	}
	c, err := load(t, baseContract)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range list.Connections {
		t.Run(tc.Name, func(t *testing.T) {
			conns := map[string]Connection{}
			if tc.Entry != nil {
				conns["dest"] = *tc.Entry
			}
			cc := *c
			cc.Destination = Destination{Connection: "dest", Kind: tc.Kind}
			dec, err := cc.Egress(conns, tc.RunEgress)
			got := "refused"
			if err == nil && dec.Policy == "permitted" {
				got = "allowed"
			}
			if err == nil && (cc.CheckEgress(dec) == nil) != (got == "allowed") {
				t.Fatalf("policy %s, check %v", dec.Policy, cc.CheckEgress(dec))
			}
			if got != tc.Clear {
				t.Fatalf("clear values %s, want %s (policy %q from %q, err %v)", got, tc.Clear, dec.Policy, dec.Source, err)
			}
		})
	}
}

// artio-etl applies the egress rule again. It is given this run's egress,
// not whatever $ARTIO_EGRESS the run inherited, so the engine cannot refuse
// what the run's own check allowed.
func TestTheEngineIsGivenTheRunsEgress(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the artio-etl stand-in is a shell script")
	}
	dir := t.TempDir()
	c, _ := load(t, baseContract)
	path := write(t, dir, "c.yaml", baseContract)
	conns := connsFile(t, dir, filepath.Join(dir, "out"))
	tok := fakeToken(t, dir, map[string]any{"sub": "payments/chargeback-recon", "iss": "https://o", "run_id": "orch-1"})
	v := fakeVault(t, nil)
	defer v.Close()
	t.Setenv(AllowLoopbackHTTPEnv, "1") // the test vault is plain http on loopback
	t.Setenv(EnvCustodyURI, v.URL)
	t.Setenv(EgressEnv, "protected")
	seen := filepath.Join(dir, "seen")
	bin := filepath.Join(dir, "bin")
	write(t, bin, "artio-etl", `#!/bin/sh
printf '%s' "$ARTIO_EGRESS" > '`+seen+`'
echo '{"runId": "etl-1", "status": "succeeded", "deliveries": [{"kind": "file", "rowCount": 1, "status": "committed"}]}'
`)
	if err := os.Chmod(filepath.Join(bin, "artio-etl"), 0o700); err != nil {
		t.Fatal(err)
	}
	err := Run(context.Background(), c, path, Options{StateDir: filepath.Join(dir, "state"), BinDir: bin, ConnectionsFile: conns,
		TokenFile: tok, BusinessDate: "2026-12-18", Egress: "permitted"})
	if err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(seen); string(b) != "permitted" {
		t.Fatalf("artio-etl saw ARTIO_EGRESS=%q", b)
	}
}
