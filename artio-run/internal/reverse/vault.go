package reverse

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

// The vault side of a reverse run: the read-only grant check before any row
// is read, and Custody's sealed export for card numbers in bulk. The engine
// calls the per-batch reveal endpoints itself (artio-etl's reveal client);
// artio-run calls only these two, with the same workload token and the same
// environment the engine reads, so the two cannot disagree about which vault
// or which identity.
const (
	EnvCustodyURI     = "ARTIO_VAULT_URI"
	EnvKeyringURI     = "ARTIO_KEYRING_URI"
	EnvTokenFile      = "ARTIO_REVEAL_TOKEN_FILE" // #nosec G101 -- EnvTokenFile is the name of the env var (ARTIO_REVEAL_TOKEN_FILE) that points at the token file; the constant holds no token
	EnvCAFile         = "ARTIO_REVEAL_CA_FILE"
	EnvClientCert     = "ARTIO_REVEAL_CLIENT_CERT"
	EnvClientKey      = "ARTIO_REVEAL_CLIENT_KEY"
	EnvAllowPlaintext = "ARTIO_REVEAL_ALLOW_PLAINTEXT"

	checkPath  = "/v1/reveal/check"
	exportPath = "/v1/reveal/export"
)

// Vaults is the client for both vaults.
type Vaults struct {
	CustodyURI string
	KeyringURI string
	TokenFile  string
	http       *http.Client
	export     *http.Client
}

// VaultsFromEnv reads the same variables the engine does.
func VaultsFromEnv(tokenFile string) (*Vaults, error) {
	v := &Vaults{
		CustodyURI: strings.TrimRight(strings.TrimSpace(os.Getenv(EnvCustodyURI)), "/"),
		KeyringURI: strings.TrimRight(strings.TrimSpace(os.Getenv(EnvKeyringURI)), "/"),
		TokenFile:  tokenFile,
	}
	if v.TokenFile == "" {
		v.TokenFile = strings.TrimSpace(os.Getenv(EnvTokenFile))
	}
	allow := os.Getenv(EnvAllowPlaintext) == "1" || strings.EqualFold(os.Getenv(EnvAllowPlaintext), "true")
	for _, u := range []struct{ name, uri string }{{EnvCustodyURI, v.CustodyURI}, {EnvKeyringURI, v.KeyringURI}} {
		if u.uri == "" {
			continue
		}
		if err := checkEndpoint(u.name, u.uri, allow); err != nil {
			return nil, err
		}
	}
	tlsCfg := &tls.Config{MinVersion: tls.VersionTLS13}
	if strings.TrimSpace(os.Getenv("ARTIO_TLS_MIN")) == "1.2" {
		tlsCfg.MinVersion = tls.VersionTLS12
	}
	if ca := os.Getenv(EnvCAFile); ca != "" {
		pem, err := os.ReadFile(ca) // #nosec G304 G703 -- ca is $ARTIO_REVEAL_CA_FILE from the run's environment (the one the engine reads too); read only as PEM roots to verify the vault's TLS certificate
		if err != nil {
			return nil, fmt.Errorf("%s: %w", EnvCAFile, err)
		}
		pool := x509.NewCertPool()
		if !pool.AppendCertsFromPEM(pem) {
			return nil, fmt.Errorf("%s holds no PEM certificate", EnvCAFile)
		}
		tlsCfg.RootCAs = pool
	}
	cert, key := os.Getenv(EnvClientCert), os.Getenv(EnvClientKey)
	if (cert == "") != (key == "") {
		return nil, fmt.Errorf("%s and %s go together", EnvClientCert, EnvClientKey)
	}
	if cert != "" {
		pair, err := tls.LoadX509KeyPair(cert, key)
		if err != nil {
			return nil, fmt.Errorf("client certificate: %w", err)
		}
		tlsCfg.Certificates = []tls.Certificate{pair}
	}
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.TLSClientConfig = tlsCfg
	noRedirect := func(*http.Request, []*http.Request) error { return errors.New("vault redirects are not followed") }
	v.http = &http.Client{Timeout: 30 * time.Second, Transport: tr, CheckRedirect: noRedirect}
	// The export streams a whole artifact; its bound is the run's context.
	v.export = &http.Client{Transport: tr, CheckRedirect: noRedirect}
	return v, nil
}

func checkEndpoint(name, raw string, allowPlaintext bool) error {
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return fmt.Errorf("%s is not a URL", name)
	}
	switch u.Scheme {
	case "https":
		return nil
	case "http":
		host := u.Hostname()
		ip := net.ParseIP(host)
		if allowPlaintext || strings.EqualFold(host, "localhost") || (ip != nil && ip.IsLoopback()) {
			return nil
		}
		return fmt.Errorf("%s is http:// to %s: clear values would cross the network unencrypted; use https, or set %s=1 for a test environment",
			name, host, EnvAllowPlaintext)
	}
	return fmt.Errorf("%s has scheme %q; use https", name, u.Scheme)
}

// token reads the workload token. It is re-read for every request, so a
// token refreshed in place is picked up, and it is never logged.
func (v *Vaults) token() (string, error) {
	if v.TokenFile == "" {
		return "", fmt.Errorf("no workload identity token: set %s (Artio Orchestra sets it for a job whose identity is a vault workload profile)", EnvTokenFile)
	}
	b, err := os.ReadFile(v.TokenFile)
	if err != nil {
		return "", fmt.Errorf("workload identity token: %w", err)
	}
	t := strings.TrimSpace(string(b))
	if t == "" {
		return "", errors.New("workload identity token file is empty")
	}
	return t, nil
}

// Identity is what the run's token says about it, decoded for the record.
// The vault verifies the signature; artio-run only reads the claims so that
// run.json names who ran. The token itself is never written anywhere.
type Identity struct {
	Principal string   `json:"principal"`
	Issuer    string   `json:"issuer"`
	Audience  []string `json:"audience,omitempty"`
	Purpose   string   `json:"purpose,omitempty"`
	Job       string   `json:"job,omitempty"`
	RunID     string   `json:"run_id,omitempty"`
	JTI       string   `json:"jti,omitempty"`
	ExpiresAt string   `json:"expires_at,omitempty"`
}

// Identity decodes the token's claims without verifying them.
func (v *Vaults) Identity() (Identity, error) {
	t, err := v.token()
	if err != nil {
		return Identity{}, err
	}
	parts := strings.Split(t, ".")
	if len(parts) != 3 {
		return Identity{}, errors.New("workload identity token is not a JWT")
	}
	raw, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return Identity{}, errors.New("workload identity token: payload is not base64url")
	}
	var c struct {
		Sub     string          `json:"sub"`
		Iss     string          `json:"iss"`
		Aud     json.RawMessage `json:"aud"`
		Purpose string          `json:"artio_purpose"`
		Job     string          `json:"job"`
		RunID   string          `json:"run_id"`
		JTI     string          `json:"jti"`
		Exp     int64           `json:"exp"`
	}
	if err := json.Unmarshal(raw, &c); err != nil {
		return Identity{}, errors.New("workload identity token: payload is not JSON")
	}
	id := Identity{Principal: c.Sub, Issuer: c.Iss, Purpose: c.Purpose, Job: c.Job, RunID: c.RunID, JTI: c.JTI}
	var one string
	if json.Unmarshal(c.Aud, &one) == nil && one != "" {
		id.Audience = []string{one}
	} else {
		_ = json.Unmarshal(c.Aud, &id.Audience)
	}
	if c.Exp > 0 {
		id.ExpiresAt = time.Unix(c.Exp, 0).UTC().Format(time.RFC3339)
	}
	return id, nil
}

// Grant is a vault's answer to a check.
type Grant struct {
	Column            string `json:"column_name"`
	Vault             string `json:"vault"`
	GrantColumn       string `json:"column"`
	Class             string `json:"class"`
	Protection        string `json:"protection"`
	Grant             string `json:"grant"`
	NotAfter          string `json:"not_after,omitempty"`
	MaxRows           int64  `json:"max_rows,omitempty"`
	MaxRowsPerRequest int64  `json:"max_rows_per_request,omitempty"`
	Remaining         int64  `json:"remaining,omitempty"`
	Approvers         int    `json:"approvers"`
	RequestID         string `json:"request_id,omitempty"`
}

// Refusal is a vault's refusal, or its absence.
type Refusal struct {
	Export    bool
	Column    string
	Vault     string
	Status    int
	Reason    string
	Message   string
	RequestID string
}

func (r *Refusal) Error() string {
	if r.Export {
		return fmt.Sprintf("sealed export of %q: %s refused (HTTP %d, reason %s, request id %s): %s", r.Column, r.Vault, r.Status, r.Reason, r.RequestID, r.Message)
	}
	if r.Status == 0 {
		return fmt.Sprintf("grant for %q: %s could not be asked: %s", r.Column, r.Vault, r.Message)
	}
	return fmt.Sprintf("grant for %q: %s refused (HTTP %d, reason %s): %s", r.Column, r.Vault, r.Status, r.Reason, r.Message)
}

func vaultName(protection string) string {
	if protection == ProtectionEncrypt {
		return "artio-keyring"
	}
	return "artio-custody"
}

func (v *Vaults) base(protection string) (string, string, error) {
	if protection == ProtectionEncrypt {
		if v.KeyringURI == "" {
			return "", "", fmt.Errorf("%s is not set; encrypt columns are revealed by Artio Keyring", EnvKeyringURI)
		}
		return v.KeyringURI, "artio-keyring", nil
	}
	if v.CustodyURI == "" {
		return "", "", fmt.Errorf("%s is not set; vault-token columns are revealed by Artio Custody's gateway", EnvCustodyURI)
	}
	return v.CustodyURI, "artio-custody", nil
}

// Check asks the column's vault whether a grant covers the run's identity,
// the purpose, the column and its class. It spends nothing.
func (v *Vaults) Check(ctx context.Context, purpose, grantColumn string, col Column) (Grant, error) {
	base, vault, err := v.base(col.Reveal.Protection)
	if err != nil {
		return Grant{}, &Refusal{Column: col.Name, Vault: vaultName(col.Reveal.Protection), Message: err.Error()}
	}
	tok, err := v.token()
	if err != nil {
		return Grant{}, &Refusal{Column: col.Name, Vault: vault, Message: err.Error()}
	}
	body, _ := json.Marshal(map[string]string{"purpose": purpose, "column": grantColumn, "class": col.Reveal.Class})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, base+checkPath, bytes.NewReader(body))
	if err != nil {
		return Grant{}, err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Content-Type", "application/json")
	resp, err := v.http.Do(req)
	if err != nil {
		return Grant{}, &Refusal{Column: col.Name, Vault: vault, Message: "unreachable: " + scrub(err)}
	}
	defer resp.Body.Close()
	rid := resp.Header.Get("X-Request-Id")
	var ans struct {
		Allowed           bool   `json:"allowed"`
		Grant             string `json:"grant"`
		NotAfter          string `json:"not_after"`
		MaxRows           int64  `json:"max_rows"`
		MaxRowsPerRequest int64  `json:"max_rows_per_request"`
		Remaining         int64  `json:"remaining"`
		Approvers         int    `json:"approvers"`
		Error             string `json:"error"`
		Reason            string `json:"reason"`
	}
	_ = json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&ans)
	if resp.StatusCode != http.StatusOK || !ans.Allowed {
		msg := ans.Error
		if msg == "" {
			msg = http.StatusText(resp.StatusCode)
		}
		if resp.StatusCode == http.StatusNotFound || resp.StatusCode == http.StatusMethodNotAllowed {
			msg = "this vault does not serve " + checkPath + " (no reveal policy, or a release before reverse pipelines)"
		}
		return Grant{}, &Refusal{Column: col.Name, Vault: vault, Status: resp.StatusCode, Reason: ans.Reason, Message: msg, RequestID: rid}
	}
	return Grant{
		Column: col.Name, Vault: vault, GrantColumn: grantColumn, Class: col.Reveal.Class,
		Protection: col.Reveal.Protection, Grant: ans.Grant, NotAfter: ans.NotAfter,
		MaxRows: ans.MaxRows, MaxRowsPerRequest: ans.MaxRowsPerRequest, Remaining: ans.Remaining,
		Approvers: ans.Approvers, RequestID: rid,
	}, nil
}

// ExportResult is what Custody's sealed export did.
type ExportResult struct {
	RequestID string `json:"request_id"`
	Tokens    int    `json:"tokens"`
	Rows      string `json:"rows,omitempty"`
	Missing   string `json:"missing,omitempty"`
	Bytes     int64  `json:"bytes"`
	SHA256    string `json:"sha256"`
}

// Export asks Custody's gateway to seal the card numbers behind tokens to
// the recipient's key, streaming the sealed artifact into w.
func (v *Vaults) Export(ctx context.Context, purpose, grantColumn, class, queryID string, tokens []string,
	recipient, recipientKeyHex string, ttlSeconds int, w io.Writer) (ExportResult, error) {
	res := ExportResult{Tokens: len(tokens)}
	if v.CustodyURI == "" {
		return res, fmt.Errorf("%s is not set; the sealed export is Artio Custody's", EnvCustodyURI)
	}
	tok, err := v.token()
	if err != nil {
		return res, err
	}
	body, err := json.Marshal(map[string]any{
		"purpose": purpose, "column": grantColumn, "class": class, "query_id": queryID,
		"tokens": tokens, "recipient_key": recipientKeyHex, "recipient_name": recipient,
		"ttl_seconds": ttlSeconds,
	})
	if err != nil {
		return res, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, v.CustodyURI+exportPath, bytes.NewReader(body))
	if err != nil {
		return res, err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Content-Type", "application/json")
	resp, err := v.export.Do(req)
	if err != nil {
		return res, fmt.Errorf("sealed export: Artio Custody unreachable: %s", scrub(err))
	}
	defer resp.Body.Close()
	res.RequestID = resp.Header.Get("X-Request-Id")
	if resp.StatusCode != http.StatusOK {
		var ans struct {
			Error  string `json:"error"`
			Reason string `json:"reason"`
		}
		_ = json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&ans)
		return res, &Refusal{Export: true, Column: grantColumn, Vault: "artio-custody", Status: resp.StatusCode,
			Reason: ans.Reason, Message: ans.Error, RequestID: res.RequestID}
	}
	h := newHasher()
	n, err := io.Copy(io.MultiWriter(w, h), resp.Body)
	res.Bytes, res.SHA256 = n, h.sum()
	if err != nil {
		return res, fmt.Errorf("sealed export: the stream broke after %d bytes: %s", n, scrub(err))
	}
	res.Rows, res.Missing = resp.Trailer.Get("X-Rows"), resp.Trailer.Get("X-Missing-Count")
	if res.Rows == "" {
		// The vault sets the trailers once the stream is complete; without
		// them there is no proof the artifact is whole.
		return res, errors.New("sealed export: the stream ended without the vault's row count; the artifact is incomplete")
	}
	if res.Missing != "" && res.Missing != "0" {
		return res, fmt.Errorf("sealed export: %s tokens are not in the vault; a short artifact is not delivered", res.Missing)
	}
	return res, nil
}

// scrub keeps an error to its class: a URL error can carry a query string,
// and nothing here should carry more than the host.
func scrub(err error) string {
	var ue *url.Error
	if errors.As(err, &ue) {
		return ue.Op + ": " + ue.Err.Error()
	}
	return err.Error()
}
