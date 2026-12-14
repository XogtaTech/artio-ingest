package trace

import (
	"net/url"
	"os"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// The variables the OTLP exporter's headers come from, in the order they are
// applied: the signal-specific one wins over the general one for a header
// both name, as the OpenTelemetry specification has it.
var headerVars = []string{"OTEL_EXPORTER_OTLP_HEADERS", "OTEL_EXPORTER_OTLP_TRACES_HEADERS"}

// headersFromEnv reads the exporter's headers.
//
// Headers are how a collector or a vendor authenticates an exporter
// (Authorization=Bearer ..., x-honeycomb-team=..., api-key=...), and this
// package reads them itself, so they follow the rule every Artio secret
// does (artio-secrets/secretenv): a variable whose headers carry a credential
// (credentialHeader) is read from the owner-only file NAME_FILE names, and
// from the plain variable only under -allow-env-secrets or
// ARTIO_ALLOW_ENV_SECRETS=1, with a warning. Headers that carry none (a
// tenant id, a dataset name) are configuration and are read from the plain
// variable as they are. This is the rule artio-load applies to
// PUSHPARQ_CATALOG_PROPS.
//
// A refusal is returned as the error and no header is sent; the value is
// never part of it.
func headersFromEnv() (map[string]string, error) {
	h := map[string]string{}
	for _, name := range headerVars {
		raw, err := headerVar(name)
		if err != nil {
			return nil, err
		}
		for k, v := range parseHeaders(raw) {
			h[k] = v
		}
	}
	return h, nil
}

func headerVar(name string) (string, error) {
	v := os.Getenv(name)
	if v != "" && strings.TrimSpace(os.Getenv(name+secretenv.FileSuffix)) == "" && !headersCarryCredential(v) {
		return v, nil
	}
	return secretenv.Get(name)
}

// parseHeaders reads k=v,k=v. Values are percent-decoded, as the
// specification's W3C-baggage form has them (Authorization=Bearer%20...); a
// value that does not decode is kept as it was written.
func parseHeaders(raw string) map[string]string {
	h := map[string]string{}
	for _, kv := range strings.Split(raw, ",") {
		k, v, ok := strings.Cut(kv, "=")
		if !ok {
			continue
		}
		k, v = strings.TrimSpace(k), strings.TrimSpace(v)
		if d, err := url.PathUnescape(v); err == nil {
			v = d
		}
		if k != "" {
			h[k] = v
		}
	}
	return h
}

func headersCarryCredential(raw string) bool {
	for k, v := range parseHeaders(raw) {
		if credentialHeader(k, v) {
			return true
		}
	}
	return false
}

// credentialWords are the parts of a header name that mark it as carrying a
// credential. Matched case-insensitively anywhere in the name, so
// Authorization, Proxy-Authorization, api-key, x-api-key, dd-api-key,
// lightstep-access-token, x-sf-token and uptrace-dsn all count.
var credentialWords = []string{"auth", "key", "token", "secret", "password", "passwd",
	"credential", "cookie", "session", "signature", "dsn"}

// credentialNames are vendor headers that carry a credential under a name
// the words above do not catch.
var credentialNames = map[string]bool{"x-honeycomb-team": true}

// credentialHeader reports whether one header carries a credential: its name
// contains one of credentialWords or is one of credentialNames, or its value
// is an HTTP authorization scheme (Bearer, Basic). Anything else, such as
// x-scope-orgid or x-honeycomb-dataset, is configuration.
func credentialHeader(name, value string) bool {
	n := strings.ToLower(name)
	if credentialNames[n] {
		return true
	}
	for _, w := range credentialWords {
		if strings.Contains(n, w) {
			return true
		}
	}
	v := strings.ToLower(strings.TrimSpace(value))
	return strings.HasPrefix(v, "bearer ") || strings.HasPrefix(v, "basic ")
}
