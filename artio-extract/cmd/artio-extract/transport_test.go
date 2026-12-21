// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	connect "github.com/xogtatech/artio-connect"
	"github.com/xogtatech/artio-connect/connectv2"
	"github.com/xogtatech/artio-connect/process"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// mongodbConnector is the artio-connector-mongodb release the platform
// installs as its out-of-process MongoDB connector (deploy/platform-demo
// setup.sh), and the one these tests read through.
const mongodbConnector = "github.com/xogtatech/artio-connector-mongodb@v0.5.0"

// A read whose connector reports no transport — every v1 read, and a v2
// connector without a transport on its plan — records "unreported", never
// a verified transport, and no settings or note.
func TestManifestRecordsAnUnreportedTransport(t *testing.T) {
	for _, c := range []struct{ version, kind string }{{"v1", "memv2eq"}, {"v2", "memv2eq"}, {"v2", "memv2plain"}} {
		_, m, log := landedBy(t, c.version, c.kind)
		if m.Source.Transport != connectv2.TransportUnreported || m.Source.TransportSettings != nil || m.Source.TransportNote != "" {
			t.Errorf("%s %s: transport %q settings %q note %q", c.version, c.kind,
				m.Source.Transport, m.Source.TransportSettings, m.Source.TransportNote)
		}
		if c.version == "v2" && !strings.Contains(log, "transport=unreported") {
			t.Errorf("%s %s: the log does not name the transport: %s", c.version, c.kind, log)
		}
	}
}

// The compiled-in HANA connector reports its transport on the plan, and the
// manifest records it: tls_skip_verify=true is the customer's choice,
// allowed, and recorded as tls-unverified with the setting that chose it;
// otherwise tls-verified with no setting. A query plan does not connect, so
// this needs no HANA server.
func TestManifestRecordsTheHanaTransport(t *testing.T) {
	reg, err := connectv2.Lookup("hana")
	if err != nil {
		t.Fatal(err)
	}
	for skip, want := range map[string]string{"": connectv2.TransportTLSVerified, "false": connectv2.TransportTLSVerified,
		"true": connectv2.TransportTLSUnverified} {
		opts := map[string]string{"host": "hana.invalid:30015", "user": "reader", "query": "SELECT 1 FROM DUMMY"}
		if skip != "" {
			opts["tls_skip_verify"] = skip
		}
		cfg := connect.Config{Kind: "hana", Options: opts,
			Credential: func(context.Context) (string, error) { return "unused", nil }}
		read, err := connectv2.Prepare(context.Background(), reg, cfg, connectv2.ReadRequest{})
		if err != nil {
			t.Fatalf("tls_skip_verify %q: %v", skip, err)
		}
		m := manifest.New("connect", "")
		recordConsistency(m, &v2Rows{read: read})
		settings := strings.Join(m.Source.TransportSettings, ",")
		if m.Source.Transport != want || (want == connectv2.TransportTLSUnverified) != (settings == "options.tls_skip_verify") ||
			!strings.Contains(m.Source.TransportNote, "hana.invalid:30015") {
			t.Errorf("tls_skip_verify %q: transport %q settings %q note %q, want %s", skip,
				m.Source.Transport, settings, m.Source.TransportNote, want)
		}
	}
}

// The MongoDB connector, installed as its released program and run out of
// process over protocol 2, reports its transport across the process
// boundary and the manifest records it, end to end through `connect`.
// The program is built with its fake-store tag, which reads an in-memory
// deployment instead of a server; nothing else about it differs from the
// release.
func TestManifestRecordsTheMongoDBTransportOutOfProcess(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the process tests install a connector by file name")
	}
	dir := t.TempDir()
	install := exec.Command("go", "install", "-tags", "artio_fakestore", mongodbConnector)
	install.Env = append(os.Environ(), "GOBIN="+dir, "GOFLAGS=")
	if out, err := install.CombinedOutput(); err != nil {
		t.Fatalf("go install %s: %v\n%s", mongodbConnector, err, out)
	}
	_, path, sum := installConnector(t, filepath.Join(dir, "artio-connector-mongodb"))
	conns := filepath.Dir(path)
	if err := os.Rename(path, filepath.Join(conns, "artio-connector-mongodb")); err != nil {
		t.Fatal(err)
	}
	path = filepath.Join(conns, "artio-connector-mongodb")
	allow := filepath.Join(t.TempDir(), "allow.sha256")
	if err := os.WriteFile(allow, []byte(sum+"  "+path+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	fake := filepath.Join(t.TempDir(), "fake.json")
	if err := os.WriteFile(fake, []byte(`{"password":"m0ngo-pw","databases":{"shop":{"people":[`+
		`{"_id":1,"name":"Ann"},{"_id":2,"name":"Bo"},{"_id":3,"name":"Cy"}]}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ARTIO_CONNECTORS_DIR", conns)
	t.Setenv(connectorsAllowEnv, allow)
	t.Setenv("ARTIO_CONNECTOR_MONGODB_FAKE", fake)
	t.Setenv(process.SandboxReadEnv, fake)
	setDSNFile(t, "m0ngo-pw")
	if kinds, kerr, rc := runQuiet(t, "-kinds"); rc != 0 || !strings.Contains(kinds, `"kind":"mongodb"`) || !connectv2.Native("mongodb") {
		t.Fatalf("the installed MongoDB connector offered no protocol 2: -kinds exit %d: %s %s", rc, kinds, kerr)
	}

	for skip, want := range map[string]string{"": connectv2.TransportTLSVerified, "true": connectv2.TransportTLSUnverified} {
		opts := `{"uri":"127.0.0.1:1","user":"tester"}`
		if skip != "" {
			opts = `{"uri":"127.0.0.1:1","user":"tester","tls_skip_verify":"` + skip + `"}`
		}
		out := filepath.Join(t.TempDir(), "t.parquet")
		_, stderr, rc := runQuiet(t, "-contract", "v2", "-kind", "mongodb", "-location", "shop.people",
			"-out", out, "-table", "people", "-options", opts)
		if rc != 0 {
			t.Fatalf("tls_skip_verify %q: exit %d\n%s", skip, rc, stderr)
		}
		m := loadManifest(t, out+".manifest.json")
		settings := strings.Join(m.Source.TransportSettings, ",")
		if m.Output.Rows != 3 || m.Source.Transport != want ||
			(want == connectv2.TransportTLSUnverified) != (settings == "options.tls_skip_verify") ||
			m.Source.TransportNote == "" {
			t.Errorf("tls_skip_verify %q: %d rows, transport %q settings %q note %q, want %s", skip,
				m.Output.Rows, m.Source.Transport, settings, m.Source.TransportNote, want)
		}
		if !strings.Contains(stderr, "transport="+want) || strings.Contains(stderr, "m0ngo-pw") {
			t.Errorf("tls_skip_verify %q: the log: %s", skip, stderr)
		}
	}
}

// The release pins the MongoDB connector program these tests read through.
func TestTheDemoInstallsTheTestedMongoDBConnector(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "deploy", "platform-demo", "setup.sh"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), mongodbConnector) {
		t.Errorf("deploy/platform-demo/setup.sh does not install %s", mongodbConnector)
	}
}
