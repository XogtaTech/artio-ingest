package runner

import (
	"encoding/json"
	"net/url"
	"strings"
)

// redactArgv is a step's argv as run.json records it: the connector
// options (-options, a JSON object of strings) with the value of every URI
// query option whose name says it is a secret replaced by REDACTED.
//
// A connector's options never hold the source's credential (that travels as
// PARQ_DSN), but a URI option can still carry one: MongoDB's
// tlsCertificateKeyFilePassword decrypts the client key, and the connector
// takes it because the driver does. The connector warns that a secret is in
// the URI; run.json, which is evidence that is kept and shared, never holds
// it. The step itself is given the options unchanged.
func redactArgv(argv []string) []string {
	out := append([]string(nil), argv...)
	for i := 0; i+1 < len(out); i++ {
		if out[i] != "-options" {
			continue
		}
		var opts map[string]string
		if json.Unmarshal([]byte(out[i+1]), &opts) != nil {
			continue
		}
		changed := false
		for k, v := range opts {
			if r, ok := redactURIQuery(v); ok {
				opts[k], changed = r, true
			}
		}
		if changed {
			if b, err := json.Marshal(opts); err == nil {
				out[i+1] = string(b)
			}
		}
	}
	return out
}

// secretQueryWords mark a URI query option's name as a secret, matched
// case-insensitively anywhere in it: tlsCertificateKeyFilePassword,
// sslClientCertificateKeyPassword, password, secret, token.
var secretQueryWords = []string{"password", "passwd", "secret", "token"}

// redactURIQuery replaces the values of secret query options in a URI,
// splitting the query on '&' and ';' as MongoDB's driver does. It reports
// whether anything was replaced; a value that is not a URI with a query is
// left alone.
func redactURIQuery(v string) (string, bool) {
	base, query, ok := strings.Cut(v, "?")
	if !ok || !strings.Contains(base, "://") {
		return v, false
	}
	var b strings.Builder
	changed := false
	start := 0
	for i := 0; i <= len(query); i++ {
		if i < len(query) && query[i] != '&' && query[i] != ';' {
			continue
		}
		pair := query[start:i]
		if k, _, found := strings.Cut(pair, "="); found {
			name, err := url.QueryUnescape(k)
			if err != nil {
				name = k
			}
			lower := strings.ToLower(name)
			for _, w := range secretQueryWords {
				if strings.Contains(lower, w) {
					pair, changed = k+"=REDACTED", true
					break
				}
			}
		}
		b.WriteString(pair)
		if i < len(query) {
			b.WriteByte(query[i])
		}
		start = i + 1
	}
	if !changed {
		return v, false
	}
	return base + "?" + b.String(), true
}
