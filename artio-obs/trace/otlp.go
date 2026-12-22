package trace

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-obs/internal/egress"
	"github.com/xogtatech/artio-ingest/artio-obs/internal/endpoint"
)

// OTLP exports spans to an OTLP/HTTP endpoint as JSON.
//
// JSON rather than protobuf so that no generated code is needed. The
// collector accepts both on the same port; the only difference is the
// Content-Type. The encoding follows the OTLP specification's JSON mapping,
// whose two surprises are that ids are hex strings rather than base64 and
// that 64-bit integers are strings.
//
// The collector is the customer's observability infrastructure, so plain
// http to it is allowed, warned once and recorded (artio-etl ADR 0004); a
// credential header is never sent over http except to a loopback address,
// and the URL never carries user info (internal/endpoint).
type OTLP struct {
	// URL is the full traces endpoint, e.g. https://collector:4318/v1/traces.
	URL string
	// Headers are sent with every export, for endpoints that authenticate.
	Headers map[string]string
	// Client defaults to one with a 10s timeout whose transport honours
	// HTTPS_PROXY/NO_PROXY with the host-local destinations always direct
	// (internal/egress ProxyTransport, the estate's proxy rule) and which
	// follows a redirect only to the same scheme, host and port, so the
	// headers are never replayed to another host.
	Client *http.Client
}

// carriesCredential reports whether any header is a credential.
func (o *OTLP) carriesCredential() bool {
	for k, v := range o.Headers {
		if credentialHeader(k, v) {
			return true
		}
	}
	return false
}

// Export sends one batch.
func (o *OTLP) Export(ctx context.Context, spans []*Span) error {
	if len(spans) == 0 {
		return nil
	}
	ep, err := endpoint.Check("the OTLP endpoint", o.URL, o.carriesCredential())
	if err != nil {
		return fmt.Errorf("trace: %w", err)
	}
	endpoint.WarnPlaintext("the OTLP endpoint", ep)
	body, err := json.Marshal(encode(spans))
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, o.URL, bytes.NewReader(body))
	if err != nil {
		return fmt.Errorf("trace: export to %s: %w", ep.Origin, endpoint.WithoutURL(err))
	}
	req.Header.Set("Content-Type", "application/json")
	for k, v := range o.Headers {
		req.Header.Set(k, v)
	}
	c := o.Client
	if c == nil {
		if c, err = exportClient(); err != nil {
			return fmt.Errorf("trace: export to %s: %w", ep.Origin, err)
		}
	}
	resp, err := c.Do(req)
	if err != nil {
		return fmt.Errorf("trace: export to %s: %w", ep.Origin, endpoint.WithoutURL(err))
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return fmt.Errorf("trace: collector returned %d: %s", resp.StatusCode, strings.TrimSpace(string(b)))
	}
	return nil
}

// FromEnv builds a provider from the standard OTEL_* variables:
//
//	OTEL_EXPORTER_OTLP_TRACES_ENDPOINT  full traces URL, or
//	OTEL_EXPORTER_OTLP_ENDPOINT         base URL, to which /v1/traces is added
//	OTEL_EXPORTER_OTLP_HEADERS          k=v,k=v (percent-decoded)
//	OTEL_EXPORTER_OTLP_TRACES_HEADERS   the same, winning per header
//	OTEL_SERVICE_NAME                   overrides the service argument
//	OTEL_SDK_DISABLED                   "true" disables tracing entirely
//
// Headers that carry a credential are a secret: they are read from the file
// NAME_FILE names, and from the plain variable only when the operator opted
// in to environment secrets (headers.go). A refused or unreadable header
// variable leaves tracing off and is the error returned.
//
// The endpoint must be http or https with no user info in it. The collector
// is the customer's, so plain http is allowed, warned once on stderr and
// recorded (artio-run puts the exporter's origin and transport in run.json);
// but headers that carry a credential are sent over http only to a loopback
// address, and an endpoint that would need otherwise leaves tracing off and
// is the error returned.
//
// With no endpoint set the provider is a no-op, and the error is
// ErrNoEndpoint so a caller can log that tracing is off without treating it
// as a failure.
func FromEnv(service string, opts ...Option) (*Provider, error) {
	if n := os.Getenv("OTEL_SERVICE_NAME"); n != "" {
		service = n
	}
	if strings.EqualFold(os.Getenv("OTEL_SDK_DISABLED"), "true") {
		return New(service, nil, opts...), ErrNoEndpoint
	}
	name, u := "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", os.Getenv("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT")
	if u == "" {
		if base := os.Getenv("OTEL_EXPORTER_OTLP_ENDPOINT"); base != "" {
			name, u = "OTEL_EXPORTER_OTLP_ENDPOINT", strings.TrimRight(base, "/")+"/v1/traces"
		}
	}
	if u == "" {
		return New(service, nil, opts...), ErrNoEndpoint
	}
	headers, err := headersFromEnv()
	if err != nil {
		// A credential refused (or unreadable) is not sent, and an exporter
		// without it would only be turned away: tracing is off, and the
		// caller is told why.
		return New(service, nil, opts...), err
	}
	exp := &OTLP{URL: u, Headers: headers}
	ep, err := endpoint.Check(name, u, exp.carriesCredential())
	if err != nil {
		return New(service, nil, opts...), err
	}
	endpoint.WarnPlaintext(name, ep)
	// A malformed proxy variable leaves tracing off and is the error
	// returned, as a refused header is; a proxy in use is announced once.
	client, err := exportClient()
	if err != nil {
		return New(service, nil, opts...), err
	}
	exp.Client = client
	return New(service, exp, opts...), nil
}

// exportClient is the default export client: a 10s timeout, the proxies
// every Artio HTTPS client honours, and redirects only to the same origin.
func exportClient() (*http.Client, error) {
	tr, err := egress.ProxyTransport()
	if err != nil {
		return nil, err
	}
	return &http.Client{Timeout: 10 * time.Second, Transport: tr, CheckRedirect: endpoint.SameOrigin}, nil
}

// The OTLP JSON shapes. Only the fields a span needs.

type otlpRequest struct {
	ResourceSpans []otlpResourceSpans `json:"resourceSpans"`
}

type otlpResourceSpans struct {
	Resource   otlpResource     `json:"resource"`
	ScopeSpans []otlpScopeSpans `json:"scopeSpans"`
}

type otlpResource struct {
	Attributes []otlpKV `json:"attributes"`
}

type otlpScopeSpans struct {
	Scope otlpScope  `json:"scope"`
	Spans []otlpSpan `json:"spans"`
}

type otlpScope struct {
	Name string `json:"name"`
}

type otlpSpan struct {
	TraceID      string     `json:"traceId"`
	SpanID       string     `json:"spanId"`
	ParentSpanID string     `json:"parentSpanId,omitempty"`
	Name         string     `json:"name"`
	Kind         int        `json:"kind"`
	Start        string     `json:"startTimeUnixNano"`
	End          string     `json:"endTimeUnixNano"`
	Attributes   []otlpKV   `json:"attributes"`
	Status       otlpStatus `json:"status"`
}

type otlpStatus struct {
	Code    int    `json:"code"`
	Message string `json:"message,omitempty"`
}

type otlpKV struct {
	Key   string    `json:"key"`
	Value otlpValue `json:"value"`
}

type otlpValue struct {
	String *string  `json:"stringValue,omitempty"`
	Bool   *bool    `json:"boolValue,omitempty"`
	Int    *string  `json:"intValue,omitempty"`
	Double *float64 `json:"doubleValue,omitempty"`
}

func value(v any) otlpValue {
	switch x := v.(type) {
	case string:
		return otlpValue{String: &x}
	case bool:
		return otlpValue{Bool: &x}
	case int:
		s := strconv.FormatInt(int64(x), 10)
		return otlpValue{Int: &s}
	case int64:
		s := strconv.FormatInt(x, 10)
		return otlpValue{Int: &s}
	case uint64:
		s := strconv.FormatUint(x, 10)
		return otlpValue{Int: &s}
	case float64:
		return otlpValue{Double: &x}
	case time.Duration:
		s := strconv.FormatInt(x.Nanoseconds(), 10)
		return otlpValue{Int: &s}
	case error:
		s := x.Error()
		return otlpValue{String: &s}
	}
	s := fmt.Sprint(v)
	return otlpValue{String: &s}
}

func kvs(attrs []Attr) []otlpKV {
	out := make([]otlpKV, 0, len(attrs))
	for _, a := range attrs {
		out = append(out, otlpKV{Key: a.Key, Value: value(a.Value)})
	}
	return out
}

func encode(spans []*Span) otlpRequest {
	// Every span in a batch came from one provider, so one resource block.
	p := spans[0].p
	res := []otlpKV{{Key: "service.name", Value: value(p.service)}}
	res = append(res, kvs(p.resource)...)
	out := make([]otlpSpan, 0, len(spans))
	for _, s := range spans {
		s.mu.Lock()
		o := otlpSpan{
			TraceID:    s.sc.TraceID.String(),
			SpanID:     s.sc.SpanID.String(),
			Name:       s.name,
			Kind:       int(s.kind),
			Start:      strconv.FormatInt(s.start.UnixNano(), 10),
			End:        strconv.FormatInt(s.end.UnixNano(), 10),
			Attributes: kvs(s.attrs),
			Status:     otlpStatus{Code: int(s.status), Message: s.msg},
		}
		if !s.parent.IsZero() {
			o.ParentSpanID = s.parent.String()
		}
		s.mu.Unlock()
		out = append(out, o)
	}
	return otlpRequest{ResourceSpans: []otlpResourceSpans{{
		Resource:   otlpResource{Attributes: res},
		ScopeSpans: []otlpScopeSpans{{Scope: otlpScope{Name: "artio-obs/trace"}, Spans: out}},
	}}}
}
