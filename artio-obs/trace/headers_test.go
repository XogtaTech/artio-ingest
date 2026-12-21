package trace

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// headerEnv clears every variable the headers come from and points the
// exporter at endpoint.
func headerEnv(t *testing.T, endpoint string) {
	t.Helper()
	t.Setenv("OTEL_SDK_DISABLED", "")
	t.Setenv("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "")
	t.Setenv("OTEL_EXPORTER_OTLP_ENDPOINT", endpoint)
	t.Setenv(secretenv.AllowEnvVar, "")
	t.Setenv(secretenv.RequireFilesVar, "")
	for _, name := range headerVars {
		t.Setenv(name, "")
		t.Setenv(name+secretenv.FileSuffix, "")
	}
}

func ownerOnlyFile(t *testing.T, value string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "headers")
	if err := os.WriteFile(p, []byte(value+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

// A credential in the plain variable is refused unless the operator opted in;
// the refusal names the file variable, never the value, and nothing is sent.
func TestACredentialHeaderInThePlainVariableIsRefused(t *testing.T) {
	for _, tc := range []struct{ name, value string }{
		{"OTEL_EXPORTER_OTLP_HEADERS", "Authorization=Bearer%20sekrit-123"},
		{"OTEL_EXPORTER_OTLP_HEADERS", "x-honeycomb-team=sekrit-123"},
		{"OTEL_EXPORTER_OTLP_HEADERS", "api-key=sekrit-123,x-scope-orgid=tenant1"},
		{"OTEL_EXPORTER_OTLP_HEADERS", "x-custom=Basic sekrit-123"},
		{"OTEL_EXPORTER_OTLP_TRACES_HEADERS", "lightstep-access-token=sekrit-123"},
	} {
		headerEnv(t, "https://collector:4318")
		t.Setenv(tc.name, tc.value)
		p, err := FromEnv("svc")
		if !errors.Is(err, secretenv.ErrEnvRefused) || !strings.Contains(err.Error(), tc.name+"_FILE") {
			t.Fatalf("%s=%s: err = %v, want a refusal naming %s_FILE", tc.name, tc.value, err, tc.name)
		}
		if strings.Contains(err.Error(), "sekrit") {
			t.Fatalf("the refusal repeats the credential: %v", err)
		}
		if p.Enabled() {
			t.Fatalf("%s: tracing is on with its credential refused", tc.value)
		}

		t.Setenv(secretenv.AllowEnvVar, "1")
		p, err = FromEnv("svc")
		if err != nil || !p.Enabled() {
			t.Fatalf("%s opted in: enabled=%v err=%v", tc.value, p.Enabled(), err)
		}
	}
}

// Headers without a credential are configuration and stay in the variable.
func TestCredentialFreeHeadersStayPlain(t *testing.T) {
	headerEnv(t, "http://collector:4318")
	t.Setenv("OTEL_EXPORTER_OTLP_HEADERS", "x-scope-orgid=tenant1, x-honeycomb-dataset=runs")
	p, err := FromEnv("svc")
	if err != nil || !p.Enabled() {
		t.Fatalf("enabled=%v err=%v", p.Enabled(), err)
	}
	h := p.exp.(*OTLP).Headers
	if h["x-scope-orgid"] != "tenant1" || h["x-honeycomb-dataset"] != "runs" {
		t.Fatalf("headers %v", h)
	}
}

// The file form is read in every mode, is percent-decoded, and the
// signal-specific variable wins over the general one for the same header. The
// collector receives what the file held.
func TestCredentialHeadersComeFromTheFile(t *testing.T) {
	var (
		mu   sync.Mutex
		seen http.Header
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seen = r.Header.Clone()
		mu.Unlock()
	}))
	defer srv.Close()
	headerEnv(t, srv.URL)
	t.Setenv("OTEL_EXPORTER_OTLP_HEADERS_FILE", ownerOnlyFile(t, "Authorization=Bearer%20general,x-scope-orgid=tenant1"))
	t.Setenv("OTEL_EXPORTER_OTLP_TRACES_HEADERS_FILE", ownerOnlyFile(t, "Authorization=Bearer%20traces"))

	p, err := FromEnv("svc")
	if err != nil || !p.Enabled() {
		t.Fatalf("enabled=%v err=%v", p.Enabled(), err)
	}
	_, s := p.Start(context.Background(), "op", KindInternal)
	s.End()
	if err := p.Shutdown(context.Background()); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	defer mu.Unlock()
	if seen == nil {
		t.Fatal("nothing was exported")
	}
	if got := seen.Get("Authorization"); got != "Bearer traces" {
		t.Fatalf("Authorization = %q, want the traces file's", got)
	}
	if got := seen.Get("X-Scope-Orgid"); got != "tenant1" {
		t.Fatalf("x-scope-orgid = %q", got)
	}
}

// Both forms of one variable is refused, as for every secret.
func TestHeadersInBothFormsAreRefused(t *testing.T) {
	headerEnv(t, "http://collector:4318")
	t.Setenv("OTEL_EXPORTER_OTLP_HEADERS", "x-scope-orgid=tenant1")
	t.Setenv("OTEL_EXPORTER_OTLP_HEADERS_FILE", ownerOnlyFile(t, "Authorization=Bearer%20x"))
	if _, err := FromEnv("svc"); !errors.Is(err, secretenv.ErrBoth) {
		t.Fatalf("err = %v, want ErrBoth", err)
	}
}

func TestCredentialHeaderRule(t *testing.T) {
	for _, tc := range []struct {
		name, value string
		want        bool
	}{
		{"Authorization", "x", true},
		{"Proxy-Authorization", "x", true},
		{"api-key", "x", true},
		{"DD-API-KEY", "x", true},
		{"x-sf-token", "x", true},
		{"uptrace-dsn", "x", true},
		{"x-honeycomb-team", "x", true},
		{"x-anything", "Bearer abc", true},
		{"x-scope-orgid", "tenant1", false},
		{"x-honeycomb-dataset", "runs", false},
		{"x-tenant", "acme", false},
	} {
		if got := credentialHeader(tc.name, tc.value); got != tc.want {
			t.Errorf("credentialHeader(%q, %q) = %v, want %v", tc.name, tc.value, got, tc.want)
		}
	}
}
