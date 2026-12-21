package runner

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

const telemetryCatalogs = `{
  "bank-lake": {"kind": "rest", "warehouse": "file://TMP/lake",
                "properties": {"uri": "http://localhost:8182"}}
}`

func clearTelemetryEnv(t *testing.T) {
	t.Helper()
	for _, k := range []string{"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy",
		"OTEL_SDK_DISABLED", "OTEL_EXPORTER_OTLP_ENDPOINT", "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"} {
		t.Setenv(k, "")
	}
}

// run.json records every telemetry destination by origin and transport,
// never the path (a collector path can carry a token) or the query.
func TestRunJSONRecordsTheTelemetryDestinations(t *testing.T) {
	clearTelemetryEnv(t)
	var warn bytes.Buffer
	old := telemetryWarnings
	telemetryWarnings = &warn
	t.Cleanup(func() { telemetryWarnings = old })
	collector := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	defer collector.Close()
	t.Setenv("OTEL_EXPORTER_OTLP_ENDPOINT", "http://otel.example:4318/tok3n-path")
	stateDir, err := namedEgressRunWith(t, telemetryCatalogs, func(o *Options) {
		o.LineageURL = collector.URL
		o.MetricsPush = "http://pushgw.example:9091/?k=tok3n"
	})
	runs, _ := filepath.Glob(filepath.Join(stateDir, "customer", "runs", "*", "run.json"))
	if len(runs) == 0 {
		t.Fatalf("no run.json under %s (err %v)", stateDir, err)
	}
	b, rerr := os.ReadFile(runs[0])
	if rerr != nil {
		t.Fatal(rerr)
	}
	var rm struct {
		Telemetry []telemetryRecord `json:"telemetry"`
	}
	if jerr := json.Unmarshal(b, &rm); jerr != nil {
		t.Fatal(jerr)
	}
	want := []telemetryRecord{
		{Kind: "openlineage", Origin: collector.URL, Transport: "plaintext"},
		{Kind: "pushgateway", Origin: "http://pushgw.example:9091", Transport: "plaintext"},
		{Kind: "otlp", Origin: "http://otel.example:4318", Transport: "plaintext"},
	}
	if len(rm.Telemetry) != len(want) {
		t.Fatalf("telemetry = %+v", rm.Telemetry)
	}
	for i := range want {
		if rm.Telemetry[i] != want[i] {
			t.Fatalf("telemetry[%d] = %+v, want %+v", i, rm.Telemetry[i], want[i])
		}
	}
	if strings.Contains(string(b), "tok3n") {
		t.Fatalf("run.json carries a path or query:\n%s", b)
	}
	// The Pushgateway on another host is warned; the loopback collector is not.
	w := warn.String()
	if !strings.Contains(w, "-metrics-push is plain http to http://pushgw.example:9091") || strings.Contains(w, "-openlineage-url") {
		t.Fatalf("warnings = %q", w)
	}
}

// With no telemetry configured the record is an empty list, not absent.
func TestRunJSONRecordsNoTelemetry(t *testing.T) {
	clearTelemetryEnv(t)
	stateDir, _ := namedEgressRun(t, telemetryCatalogs)
	runs, _ := filepath.Glob(filepath.Join(stateDir, "customer", "runs", "*", "run.json"))
	if len(runs) == 0 {
		t.Fatal("no run.json")
	}
	b, _ := os.ReadFile(runs[0])
	if !bytes.Contains(b, []byte(`"telemetry": []`)) {
		t.Fatalf("run.json has no empty telemetry list:\n%s", b)
	}
}

// A malformed telemetry address refuses the run before it creates any
// state, naming the setting and not echoing a credential.
func TestAMalformedTelemetryAddressRefusesTheRun(t *testing.T) {
	clearTelemetryEnv(t)
	for _, tc := range []struct{ lineage, push, name string }{
		{"ftp://marquez:5000", "", "-openlineage-url"},
		{"https://user:s3cret@marquez:5000", "", "-openlineage-url"},
		{"", "pushgw:9091", "-metrics-push"},
	} {
		stateDir, err := namedEgressRunWith(t, telemetryCatalogs, func(o *Options) {
			o.LineageURL, o.MetricsPush = tc.lineage, tc.push
		})
		if err == nil || !strings.Contains(err.Error(), tc.name) || strings.Contains(err.Error(), "s3cret") {
			t.Fatalf("%+v: err = %v", tc, err)
		}
		if _, statErr := os.Stat(stateDir); !os.IsNotExist(statErr) {
			t.Fatalf("%+v: the refused run created state (%v)", tc, statErr)
		}
	}
}

// A lineage collector that redirects to another origin does not get the
// events replayed there.
func TestLineageRefusesACrossOriginRedirect(t *testing.T) {
	clearTelemetryEnv(t)
	var elsewhere atomic.Int32
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { elsewhere.Add(1) }))
	defer other.Close()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, other.URL+"/api/v1/lineage", http.StatusTemporaryRedirect)
	}))
	defer srv.Close()
	c := &contract.Contract{Name: "card_txn"}
	c.Destination.Catalog.URI = "http://localhost:8181"
	c.Destination.Table = "raw.card_txn"
	rm := &runManifest{NativeRunID: "r1", OpenLineageRunID: "5a0b8dc1-0000-4000-8000-000000000000", Outcome: "success"}
	err := emitLineage(c, rm, Options{LineageURL: srv.URL}, t.TempDir())
	if err == nil || !strings.Contains(err.Error(), "refused a redirect") {
		t.Fatalf("err = %v", err)
	}
	if elsewhere.Load() != 0 {
		t.Fatal("lineage was replayed to another origin")
	}
}
