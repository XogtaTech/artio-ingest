package tokclient

import (
	"encoding/json"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// The proxy rule against artio-ingest's docs/proxy-conformance.json, the
// test vectors every implementation in the estate passes (docs/PROXY.md).
// This file is identical in every copy of proxy.go.

type proxyConformance struct {
	Runtimes map[string]struct {
		ProxySchemes []string `json:"proxy_schemes"`
	} `json:"runtimes"`
	Cases []struct {
		Name            string            `json:"name"`
		Env             map[string]string `json:"env"`
		URL             string            `json:"url"`
		Expect          string            `json:"expect"`
		ExpectByRuntime map[string]string `json:"expect_by_runtime"`
		Record          json.RawMessage   `json:"record"`
		MustNotContain  string            `json:"must_not_contain"`
	} `json:"cases"`
}

// proxyConformanceFile finds docs/proxy-conformance.json above this package.
func proxyConformanceFile(t *testing.T) []byte {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	for {
		b, err := os.ReadFile(filepath.Join(dir, "docs", "proxy-conformance.json"))
		if err == nil {
			return b
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			t.Fatal("docs/proxy-conformance.json not found above the package")
		}
		dir = parent
	}
}

func TestProxyConformance(t *testing.T) {
	var spec proxyConformance
	if err := json.Unmarshal(proxyConformanceFile(t), &spec); err != nil {
		t.Fatal(err)
	}
	if got, want := strings.Join(proxySchemes, ","), strings.Join(spec.Runtimes["go"].ProxySchemes, ","); got != want {
		t.Fatalf("this runtime reaches proxies over %s; the spec says go is %s", got, want)
	}
	if len(spec.Cases) == 0 {
		t.Fatal("no cases")
	}
	for _, tc := range spec.Cases {
		t.Run(tc.Name, func(t *testing.T) {
			if runtime.GOOS == "windows" {
				// Environment names are case-insensitive there: a case
				// setting both spellings cannot be expressed.
				seen := map[string]bool{}
				for k := range tc.Env {
					if seen[strings.ToUpper(k)] {
						t.Skip("sets both spellings of one variable")
					}
					seen[strings.ToUpper(k)] = true
				}
			}
			clearProxyEnv(t)
			t.Setenv("ALL_PROXY", "")
			t.Setenv("all_proxy", "")
			for k, v := range tc.Env {
				t.Setenv(k, v)
			}
			want := tc.Expect
			if w, ok := tc.ExpectByRuntime["go"]; ok {
				want = w
			}
			c, err := loadProxyConfig()
			if err != nil {
				msg := err.Error()
				if tc.MustNotContain != "" && strings.Contains(msg, tc.MustNotContain) {
					t.Fatalf("the refusal echoes the value: %v", err)
				}
				if v, ok := strings.CutPrefix(want, "refused "); ok {
					if !strings.Contains(msg, v) && !(runtime.GOOS == "windows" &&
						strings.Contains(msg, strings.ToUpper(v))) {
						t.Fatalf("refused, but not naming %s: %v", v, err)
					}
					return
				}
				t.Fatalf("refused (%v); want %s", err, want)
			}
			got := "direct"
			u, err := url.Parse(tc.URL)
			if err != nil {
				t.Fatal(err)
			}
			if p := c.proxyFor(u); p != nil {
				got = "proxy " + p.Scheme + "://" + proxyCanonicalHost(p)
			}
			if got != want {
				t.Fatalf("got %q, want %q", got, want)
			}
			if len(tc.Record) > 0 {
				var rec *string
				if err := json.Unmarshal(tc.Record, &rec); err != nil {
					t.Fatal(err)
				}
				if r := c.redacted(); (rec == nil && r != "") || (rec != nil && r != *rec) {
					t.Fatalf("record %q, want %s", r, tc.Record)
				}
			}
		})
	}
}
