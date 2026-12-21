package runner

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// run.json records the outbound proxy the run used, credentials redacted;
// the child steps inherit the same environment, so this is the run's proxy.
func TestRunJSONRecordsTheProxy(t *testing.T) {
	for _, k := range []string{"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy",
		"NO_PROXY", "no_proxy", "KUBERNETES_SERVICE_HOST", "ARTIO_PROXY_ANNOUNCED_PID"} {
		t.Setenv(k, "")
	}
	t.Setenv("HTTPS_PROXY", "http://alice:s3cret@proxy.corp.example:3128")
	stateDir, err := namedEgressRun(t, `{
  "bank-lake": {"kind": "rest", "warehouse": "file://TMP/lake",
                "properties": {"uri": "http://localhost:8182"}}
}`)
	runs, _ := filepath.Glob(filepath.Join(stateDir, "customer", "runs", "*", "run.json"))
	if len(runs) == 0 {
		t.Fatalf("no run.json under %s (err %v)", stateDir, err)
	}
	b, rerr := os.ReadFile(runs[0])
	if rerr != nil {
		t.Fatal(rerr)
	}
	var rm struct {
		Proxy *string `json:"proxy"`
	}
	if jerr := json.Unmarshal(b, &rm); jerr != nil {
		t.Fatal(jerr)
	}
	if rm.Proxy == nil || *rm.Proxy != "http://REDACTED@proxy.corp.example:3128" {
		t.Fatalf("run.json proxy = %v", rm.Proxy)
	}
	if strings.Contains(string(b), "s3cret") || strings.Contains(string(b), "alice") {
		t.Fatalf("run.json carries the proxy credentials:\n%s", b)
	}
}

// A malformed proxy variable refuses the run before it creates any state.
func TestMalformedProxyRefusesTheRun(t *testing.T) {
	for _, k := range []string{"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy"} {
		t.Setenv(k, "")
	}
	t.Setenv("HTTPS_PROXY", "http://u:s3cret@proxy.corp.example:port")
	stateDir, err := namedEgressRun(t, `{
  "bank-lake": {"kind": "rest", "warehouse": "file://TMP/lake",
                "properties": {"uri": "http://localhost:8182"}}
}`)
	if err == nil || !strings.Contains(err.Error(), "HTTPS_PROXY") || strings.Contains(err.Error(), "s3cret") {
		t.Fatalf("malformed HTTPS_PROXY: err = %v", err)
	}
	if _, statErr := os.Stat(stateDir); !os.IsNotExist(statErr) {
		t.Fatalf("the refused run created state (%v)", statErr)
	}
}
