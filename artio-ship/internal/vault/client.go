package vault

import (
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/logging"
)

const (
	connectTimeout = 10 * time.Second
	readTimeout    = 30 * time.Second
)

// Client authenticates to Vault and fetches credentials.
// The client token is stored internally and zeroed on Close.
type Client struct {
	cfg         *config.Config
	log         *logging.Logger
	http        *http.Client
	clientToken []byte
}

// NewClient creates a Vault client with TLS 1.3 enforced (ARTIO_TLS_MIN=1.2 lowers it).
// The Vault's certificate chain and name are always verified, against
// cfg.VaultCACert when set and the system roots otherwise; there is no
// setting that skips either.
func NewClient(cfg *config.Config, log *logging.Logger) (*Client, error) {
	if err := CheckArtioEndpoint("-vault-addr", cfg.VaultAddr); err != nil {
		return nil, fmt.Errorf("vault: %w", err)
	}
	// Vault's own clients read VAULT_SKIP_VERIFY=true as "do not check the
	// Vault's certificate". This client always checks it, so a true value is
	// refused rather than silently ignored, as artio-secrets does.
	if sv := strings.TrimSpace(os.Getenv("VAULT_SKIP_VERIFY")); sv != "" {
		b, err := strconv.ParseBool(sv)
		if err != nil {
			return nil, fmt.Errorf("vault: VAULT_SKIP_VERIFY=%q is not a boolean (use true or false)", sv)
		}
		if b {
			return nil, fmt.Errorf("vault: VAULT_SKIP_VERIFY=true is refused: artio-ship always verifies the Vault's " +
				"certificate and name. Set -vault-cacert (or VAULT_CACERT) to the CA that signed it, and unset VAULT_SKIP_VERIFY")
		}
	}
	tlsCfg := &tls.Config{MinVersion: tlsMinVersion()}
	if cfg.VaultCACert != "" {
		pem, err := os.ReadFile(cfg.VaultCACert) // #nosec G304 -- path is -vault-cacert (default $VAULT_CACERT); read only as PEM roots to verify the Vault's TLS certificate
		if err != nil {
			return nil, fmt.Errorf("vault: reading CA: %w", err)
		}
		pool := x509.NewCertPool()
		if !pool.AppendCertsFromPEM(pem) {
			return nil, fmt.Errorf("vault: %s holds no PEM certificate", cfg.VaultCACert)
		}
		tlsCfg.RootCAs = pool
	}

	// HTTPS_PROXY/NO_PROXY are honoured (proxy.go); the TLS above runs end to
	// end through the tunnel and is verified against the Vault's name.
	transport, err := ProxyTransport()
	if err != nil {
		return nil, fmt.Errorf("vault: %w", err)
	}
	transport.TLSClientConfig = tlsCfg
	httpClient := &http.Client{
		Transport:     transport,
		Timeout:       readTimeout,
		CheckRedirect: SameOrigin,
	}
	return &Client{cfg: cfg, log: log, http: httpClient}, nil
}

// Login authenticates using the configured auth method and stores the token.
func (c *Client) Login() error {
	c.log.Info("Vault login — method=%s addr=%s", c.cfg.VaultAuthMethod, c.cfg.VaultAddr)
	var err error
	switch c.cfg.VaultAuthMethod {
	case config.VaultAuthToken:
		err = c.loginWithToken()
	case config.VaultAuthAppRole:
		err = c.loginWithAppRole()
	case config.VaultAuthKubernetes:
		err = c.loginWithKubernetes()
	default:
		err = fmt.Errorf("unknown vault auth method: %q", c.cfg.VaultAuthMethod)
	}
	if err != nil {
		return fmt.Errorf("vault login: %w", err)
	}
	c.log.Info("Vault login successful")
	return nil
}

// FetchCredentials reads the ADLS credentials from Vault KV v2.
func (c *Client) FetchCredentials() (*Credentials, error) {
	if len(c.clientToken) == 0 {
		return nil, fmt.Errorf("Login() must be called before FetchCredentials()")
	}
	if err := ValidateSecretPath(c.cfg.VaultSecretPath); err != nil {
		return nil, err
	}
	c.log.Info("Reading Vault secret — path=%s", c.cfg.VaultSecretPath)

	data, err := c.readKVSecret(c.cfg.VaultSecretPath)
	if err != nil {
		return nil, err
	}
	return c.buildCredentials(data)
}

// FetchRawSecret returns the raw KV v2 data map for the configured secret path.
// Use this with a Provider's BuildCredentials() to assemble typed credentials
// without creating a circular import between vault and provider packages.
func (c *Client) FetchRawSecret() (map[string]any, error) {
	if len(c.clientToken) == 0 {
		return nil, fmt.Errorf("Login() must be called before FetchRawSecret()")
	}
	if err := ValidateSecretPath(c.cfg.VaultSecretPath); err != nil {
		return nil, err
	}
	c.log.Info("Reading Vault secret — path=%s", c.cfg.VaultSecretPath)
	return c.readKVSecret(c.cfg.VaultSecretPath)
}

// RevokeToken revokes the client token. Always call via defer after Login.
// Static tokens (auth-method=token) are never revoked.
func (c *Client) RevokeToken() {
	if c.cfg.VaultAuthMethod == config.VaultAuthToken || len(c.clientToken) == 0 {
		return
	}
	c.log.Info("Revoking Vault token")
	_, _ = c.post("auth/token/revoke-self", nil)
	zeroSlice(c.clientToken)
	c.clientToken = nil
}

// ── Auth methods ──────────────────────────────────────────────────────────────

func (c *Client) loginWithToken() error {
	// Static token — store as-is; never self-revoke
	c.clientToken = make([]byte, len(c.cfg.VaultToken))
	copy(c.clientToken, c.cfg.VaultToken)
	// Zero the config copy immediately — we have our own copy
	zeroSlice(c.cfg.VaultToken)
	return nil
}

func (c *Client) loginWithAppRole() error {
	body := map[string]string{
		"role_id":   string(c.cfg.VaultRoleID),
		"secret_id": string(c.cfg.VaultSecretID),
	}
	// Zero config credentials immediately after building the request body
	defer func() {
		zeroSlice(c.cfg.VaultRoleID)
		zeroSlice(c.cfg.VaultSecretID)
	}()

	resp, err := c.post("auth/"+c.cfg.VaultApproleMount+"/login", body)
	if err != nil {
		return fmt.Errorf("approle login: %w", err)
	}

	token, err := extractStringPath(resp, "auth", "client_token")
	if err != nil {
		return fmt.Errorf("approle response missing client_token: %w", err)
	}
	c.clientToken = []byte(token)

	if lease, ok := resp["auth"].(map[string]any); ok {
		c.log.Info("AppRole login ok — lease=%vs", lease["lease_duration"])
	}
	return nil
}

func (c *Client) loginWithKubernetes() error {
	jwt, err := os.ReadFile(c.cfg.VaultK8sTokenPath)
	if err != nil {
		return fmt.Errorf("read k8s token %s: %w", c.cfg.VaultK8sTokenPath, err)
	}

	body := map[string]string{
		"jwt":  strings.TrimSpace(string(jwt)),
		"role": c.cfg.VaultK8sRole,
	}
	resp, err := c.post("auth/"+c.cfg.VaultK8sMount+"/login", body)
	if err != nil {
		return fmt.Errorf("kubernetes login: %w", err)
	}

	token, err := extractStringPath(resp, "auth", "client_token")
	if err != nil {
		return fmt.Errorf("kubernetes response missing client_token: %w", err)
	}
	c.clientToken = []byte(token)
	c.log.Info("Kubernetes login successful")
	return nil
}

// ── KV v2 ─────────────────────────────────────────────────────────────────────

func (c *Client) readKVSecret(path string) (map[string]any, error) {
	resp, err := c.get(path)
	if err != nil {
		return nil, fmt.Errorf("read secret %s: %w", path, err)
	}

	dataNode, ok := resp["data"].(map[string]any)
	if !ok {
		return nil, fmt.Errorf("vault response missing 'data' at path %s", path)
	}
	innerData, ok := dataNode["data"].(map[string]any)
	if !ok {
		return nil, fmt.Errorf("vault response missing 'data.data' — is %s a KV v2 path?", path)
	}
	return innerData, nil
}

func (c *Client) buildCredentials(data map[string]any) (*Credentials, error) {
	prefix := c.cfg.VaultSecretKeyPrefix
	creds := &Credentials{}

	switch c.cfg.AuthMethod {
	case "sas":
		sas, err := requireField(data, prefix+"sas_token")
		if err != nil {
			return nil, err
		}
		creds.Type = CredSAS
		creds.SASToken = []byte(sas)

	case "service_principal":
		tenant, err := requireField(data, prefix+"sp_tenant_id")
		if err != nil {
			return nil, err
		}
		clientID, err := requireField(data, prefix+"sp_client_id")
		if err != nil {
			return nil, err
		}
		secret, err := requireField(data, prefix+"sp_client_secret")
		if err != nil {
			return nil, err
		}
		creds.Type = CredServicePrincipal
		creds.SPTenantID = []byte(tenant)
		creds.SPClientID = []byte(clientID)
		creds.SPClientSecret = []byte(secret)

	default:
		return nil, fmt.Errorf("unknown auth method: %q", c.cfg.AuthMethod)
	}
	return creds, nil
}

// ── HTTP helpers ──────────────────────────────────────────────────────────────

func (c *Client) get(path string) (map[string]any, error) {
	req, err := http.NewRequest(http.MethodGet, c.vaultURL(path), nil)
	if err != nil {
		return nil, err
	}
	c.addHeaders(req)
	return c.doRequest(req)
}

func (c *Client) post(path string, body any) (map[string]any, error) {
	var buf *bytes.Buffer
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return nil, fmt.Errorf("marshal request: %w", err)
		}
		buf = bytes.NewBuffer(b)
	} else {
		buf = bytes.NewBuffer([]byte("{}"))
	}

	req, err := http.NewRequest(http.MethodPost, c.vaultURL(path), buf)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	c.addHeaders(req)
	return c.doRequest(req)
}

func (c *Client) addHeaders(req *http.Request) {
	if len(c.clientToken) > 0 {
		req.Header.Set("X-Vault-Token", string(c.clientToken))
	}
	if c.cfg.VaultNamespace != "" {
		req.Header.Set("X-Vault-Namespace", c.cfg.VaultNamespace)
	}
}

func (c *Client) doRequest(req *http.Request) (map[string]any, error) {
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, fmt.Errorf("http %s %s: %w", req.Method, req.URL.Path, err)
	}
	defer resp.Body.Close()

	c.log.Debug("Vault response — %s %s status=%d", req.Method, req.URL.Path, resp.StatusCode)

	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, fmt.Errorf("read response body: %w", err)
	}

	if resp.StatusCode == http.StatusNoContent {
		return map[string]any{}, nil
	}

	var result map[string]any
	if err := json.Unmarshal(body, &result); err != nil {
		return nil, fmt.Errorf("decode response (status=%d): %w", resp.StatusCode, err)
	}

	if resp.StatusCode == http.StatusForbidden {
		return nil, fmt.Errorf("vault permission denied (403) — check policy for path %s", req.URL.Path)
	}
	if resp.StatusCode >= 400 {
		errs, _ := result["errors"].([]any)
		return nil, fmt.Errorf("vault error (status=%d): %v", resp.StatusCode, errs)
	}
	return result, nil
}

func (c *Client) vaultURL(path string) string {
	base := strings.TrimSuffix(c.cfg.VaultAddr, "/")
	// Escaped segment by segment rather than pasted in whole. The path is not
	// always ours — a secret path arrives from a contract by way of
	// --vault-secret-path — and concatenating it into a URL let anything it
	// contained be read as URL syntax rather than as a name.
	parts := strings.Split(path, "/")
	for i, part := range parts {
		parts[i] = url.PathEscape(part)
	}

	return base + "/v1/" + strings.Join(parts, "/")
}

// ValidateSecretPath checks that path names a secret, and only a secret.
//
// The value reaches this process from a contract: artio-run takes
// transfer.auth_ref, strips the "vault:" scheme and passes the rest to
// --vault-secret-path unexamined. A contract is an ordinary file in an
// ordinary repository, and the people who write one are not usually the people
// who write Vault policy — so the string has to be treated as input, and the
// request it produces has to stay a KV read.
//
// What this does not do is decide *which* secret may be read. Two paths that
// are both well-formed KV paths are both allowed here, and Vault's own policy
// on the token is what separates them; no client-side check can substitute for
// that. The narrower job here is to stop the path leaving the KV API
// altogether — reaching sys/, auth/, another host, or a query parameter that
// selects a different version of the secret.
func ValidateSecretPath(path string) error {
	if strings.TrimSpace(path) != path || path == "" {
		return fmt.Errorf("vault secret path %q is empty or padded with spaces", path)
	}
	if strings.HasPrefix(path, "/") {
		return fmt.Errorf("vault secret path %q starts with a slash; it is relative to "+
			"the Vault API root and must not be absolute", path)
	}
	if strings.Contains(path, "://") {
		return fmt.Errorf("vault secret path %q looks like a URL; it names a path "+
			"inside the configured VaultAddr, not a host of its own", path)
	}
	for _, r := range path {
		switch {
		case r < 0x20 || r == 0x7f:
			return fmt.Errorf("vault secret path %q contains a control character", path)
		case r == '?' || r == '#' || r == '\\':
			return fmt.Errorf("vault secret path %q contains %q, which would be read as "+
				"URL syntax rather than as part of the name", path, r)
		}
	}
	for _, seg := range strings.Split(path, "/") {
		switch seg {
		case "":
			return fmt.Errorf("vault secret path %q has an empty segment", path)
		case ".", "..":
			return fmt.Errorf("vault secret path %q walks the path with %q; a secret "+
				"path names a secret and does not navigate", path, seg)
		}
	}

	return nil
}

// ── Helpers ───────────────────────────────────────────────────────────────────

func requireField(data map[string]any, field string) (string, error) {
	v, ok := data[field]
	if !ok || v == nil {
		return "", fmt.Errorf("vault secret missing required field %q", field)
	}
	s, ok := v.(string)
	if !ok || s == "" {
		return "", fmt.Errorf("vault field %q is not a non-empty string", field)
	}
	return s, nil
}

func extractStringPath(m map[string]any, keys ...string) (string, error) {
	var cur any = m
	for _, k := range keys {
		node, ok := cur.(map[string]any)
		if !ok {
			return "", fmt.Errorf("path %v: not an object", keys)
		}
		cur = node[k]
	}
	s, ok := cur.(string)
	if !ok || s == "" {
		return "", fmt.Errorf("path %v: not a non-empty string", keys)
	}
	return s, nil
}

// tlsMinVersion is TLS 1.3 unless ARTIO_TLS_MIN=1.2. TLS 1.3 is where Go
// negotiates the hybrid post-quantum key exchange (X25519MLKEM768);
// ARTIO_TLS_MIN=1.2 is the path for an older server that cannot speak 1.3.
func tlsMinVersion() uint16 {
	if strings.TrimSpace(os.Getenv("ARTIO_TLS_MIN")) == "1.2" {
		return tls.VersionTLS12
	}
	return tls.VersionTLS13
}
