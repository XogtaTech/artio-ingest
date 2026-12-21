package secrets

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// Vault reads HashiCorp Vault KV v2.
//
// A reference is vault:<mount>/data/<path>#<key>, the form the scaffold has
// always written, or vault:<mount>/<path>#<key>, which is completed to the
// same thing. The previous version is KV v2's version N-1, read when it
// exists and has not been destroyed — Vault's own versioning is exactly the
// rotation history a grace period needs.
type Vault struct {
	// Address is the API base, e.g. https://vault.internal:8200.
	Address string
	// Token is a static token. Development and break-glass only.
	Token string
	// RoleID and SecretID authenticate with AppRole.
	RoleID, SecretID string
	// K8sRole authenticates with the Kubernetes auth method using the pod's
	// service account token (K8sTokenFile, default the usual mount).
	K8sRole, K8sTokenFile string
	// Namespace, for Vault Enterprise.
	Namespace string
	// CACertFile pins the CA. The Vault's certificate and name are always
	// verified; there is no setting that skips either.
	CACertFile string
	Timeout    time.Duration

	client *http.Client
	mu     sync.Mutex
	token  string
	expiry time.Time

	// envErr is a VAULT_* value VaultFromEnv could not use; every request
	// fails with it rather than run with a guessed setting.
	envErr error
}

// VaultFromEnv reads the standard VAULT_* variables: VAULT_ADDR,
// VAULT_TOKEN_FILE, VAULT_ROLE_ID, VAULT_SECRET_ID_FILE, VAULT_K8S_ROLE,
// VAULT_NAMESPACE, VAULT_CACERT, VAULT_SKIP_VERIFY. The token and the
// secret_id are secrets and are read through package secretenv: from their
// _FILE form, and from VAULT_TOKEN or VAULT_SECRET_ID only under
// -allow-env-secrets or ARTIO_ALLOW_ENV_SECRETS=1.
func VaultFromEnv() *Vault {
	v := &Vault{
		Address:    os.Getenv("VAULT_ADDR"),
		RoleID:     os.Getenv("VAULT_ROLE_ID"),
		K8sRole:    os.Getenv("VAULT_K8S_ROLE"),
		Namespace:  os.Getenv("VAULT_NAMESPACE"),
		CACertFile: os.Getenv("VAULT_CACERT"),
	}
	var err error
	if v.Token, err = secretenv.Get("VAULT_TOKEN"); err != nil {
		v.envErr = fmt.Errorf("vault: %w", err)
	}
	if v.SecretID, err = secretenv.Get("VAULT_SECRET_ID"); err != nil && v.envErr == nil {
		v.envErr = fmt.Errorf("vault: %w", err)
	}
	// Vault's own clients read VAULT_SKIP_VERIFY=true as "do not check the
	// Vault's certificate". Artio always checks it, so a true value is
	// refused rather than ignored: the operator learns that it has no
	// effect, and what to do instead. False, or unset, is fine.
	if sv := strings.TrimSpace(os.Getenv("VAULT_SKIP_VERIFY")); sv != "" && v.envErr == nil {
		if b, err := strconv.ParseBool(sv); err != nil {
			v.envErr = fmt.Errorf("vault: VAULT_SKIP_VERIFY=%q is not a boolean (use true or false)", sv)
		} else if b {
			v.envErr = errSkipVerify
		}
	}
	return v
}

// errSkipVerify is what VAULT_SKIP_VERIFY=true gets.
var errSkipVerify = errors.New("vault: VAULT_SKIP_VERIFY=true is refused: Artio always verifies the Vault's " +
	"certificate and name. Set VAULT_CACERT to the CA that signed it (a development Vault started with " +
	"`vault server -dev-tls` prints the path of its CA), and unset VAULT_SKIP_VERIFY")

func (v *Vault) httpClient() (*http.Client, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.envErr != nil {
		return nil, v.envErr
	}
	if v.client != nil {
		return v.client, nil
	}
	// VaultFromEnv refuses VAULT_SKIP_VERIFY=true; a Vault built directly
	// does too, so the setting is never silently ignored by one path.
	if sv := strings.TrimSpace(os.Getenv("VAULT_SKIP_VERIFY")); sv != "" {
		if b, err := strconv.ParseBool(sv); err != nil {
			return nil, fmt.Errorf("vault: VAULT_SKIP_VERIFY=%q is not a boolean (use true or false)", sv)
		} else if b {
			return nil, errSkipVerify
		}
	}
	if err := CheckArtioEndpoint("VAULT_ADDR", v.Address); err != nil {
		return nil, fmt.Errorf("vault: %w", err)
	}
	tlsCfg := &tls.Config{MinVersion: tlsMinVersion()}
	if v.CACertFile != "" {
		pem, err := os.ReadFile(v.CACertFile)
		if err != nil {
			return nil, fmt.Errorf("vault: reading CA: %w", err)
		}
		pool := x509.NewCertPool()
		if !pool.AppendCertsFromPEM(pem) {
			return nil, fmt.Errorf("vault: %s holds no usable certificate", v.CACertFile)
		}
		tlsCfg.RootCAs = pool
	}
	t := v.Timeout
	if t <= 0 {
		t = 15 * time.Second
	}
	// HTTPS_PROXY/NO_PROXY are honoured (proxy.go); the TLS above runs end to
	// end through the tunnel and is verified against the Vault's name.
	tr, err := ProxyTransport()
	if err != nil {
		return nil, fmt.Errorf("vault: %w", err)
	}
	tr.TLSClientConfig = tlsCfg
	v.client = &http.Client{Timeout: t, Transport: tr, CheckRedirect: SameOrigin}
	return v.client, nil
}

// login obtains a token when none is held or the held one is near expiry.
func (v *Vault) login(ctx context.Context) (string, error) {
	v.mu.Lock()
	if v.token != "" && time.Now().Before(v.expiry) {
		t := v.token
		v.mu.Unlock()
		return t, nil
	}
	v.mu.Unlock()

	var path string
	var body map[string]string
	switch {
	case v.Token != "":
		v.mu.Lock()
		v.token, v.expiry = v.Token, time.Now().Add(365*24*time.Hour)
		v.mu.Unlock()
		return v.Token, nil
	case v.RoleID != "" && v.SecretID != "":
		path, body = "/v1/auth/approle/login", map[string]string{"role_id": v.RoleID, "secret_id": v.SecretID}
	case v.K8sRole != "":
		f := v.K8sTokenFile
		if f == "" {
			f = "/var/run/secrets/kubernetes.io/serviceaccount/token"
		}
		jwt, err := os.ReadFile(f) // #nosec G304 -- f is the K8sTokenFile field set by the embedding program (VaultFromEnv leaves it empty) or the fixed service-account mount /var/run/secrets/kubernetes.io/serviceaccount/token
		if err != nil {
			return "", fmt.Errorf("vault: kubernetes auth: %w", err)
		}
		path, body = "/v1/auth/kubernetes/login", map[string]string{"role": v.K8sRole, "jwt": strings.TrimSpace(string(jwt))}
	default:
		return "", errors.New("vault: no credentials: set VAULT_TOKEN, VAULT_ROLE_ID+VAULT_SECRET_ID, or VAULT_K8S_ROLE")
	}
	raw, err := v.do(ctx, http.MethodPost, path, "", body)
	if err != nil {
		return "", fmt.Errorf("vault: login: %w", err)
	}
	var resp struct {
		Auth struct {
			ClientToken   string `json:"client_token"`
			LeaseDuration int    `json:"lease_duration"`
		} `json:"auth"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil || resp.Auth.ClientToken == "" {
		return "", errors.New("vault: login returned no token")
	}
	lease := time.Duration(resp.Auth.LeaseDuration) * time.Second
	if lease <= 0 {
		lease = time.Hour
	}
	v.mu.Lock()
	v.token, v.expiry = resp.Auth.ClientToken, time.Now().Add(lease-lease/4)
	v.mu.Unlock()
	return resp.Auth.ClientToken, nil
}

func (v *Vault) do(ctx context.Context, method, path, token string, body any) ([]byte, error) {
	c, err := v.httpClient()
	if err != nil {
		return nil, err
	}
	var rdr io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		rdr = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, strings.TrimRight(v.Address, "/")+path, rdr)
	if err != nil {
		return nil, err
	}
	if token != "" {
		req.Header.Set("X-Vault-Token", token)
	}
	if v.Namespace != "" {
		req.Header.Set("X-Vault-Namespace", v.Namespace)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	switch {
	case resp.StatusCode == http.StatusNotFound:
		return nil, ErrNotFound
	case resp.StatusCode/100 != 2:
		return nil, fmt.Errorf("vault answered %d: %s", resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	return raw, nil
}

// dataPath turns the reference path into a KV v2 data path.
func dataPath(p string) string {
	p = strings.Trim(p, "/")
	if strings.Contains("/"+p+"/", "/data/") {
		return p
	}
	mount, rest, ok := strings.Cut(p, "/")
	if !ok {
		return p
	}
	return mount + "/data/" + rest
}

// Resolve reads the current version and, when Vault still holds it, the
// previous one.
func (v *Vault) Resolve(ctx context.Context, ref Ref) (Secret, error) {
	if v.Address == "" {
		return Secret{}, fmt.Errorf("%w: VAULT_ADDR", ErrNotConfigured)
	}
	token, err := v.login(ctx)
	if err != nil {
		return Secret{}, err
	}
	path := "/v1/" + dataPath(ref.Path)
	cur, version, err := v.read(ctx, token, path, 0, ref)
	if err != nil {
		return Secret{}, err
	}
	s := Secret{Value: cur, Version: strconv.Itoa(version)}
	if version > 1 {
		if prev, pv, err := v.read(ctx, token, path, version-1, ref); err == nil {
			s.Previous, s.PreviousVersion = prev, strconv.Itoa(pv)
		}
	}
	return s, nil
}

func (v *Vault) read(ctx context.Context, token, path string, version int, ref Ref) (string, int, error) {
	if version > 0 {
		path += "?version=" + strconv.Itoa(version)
	}
	raw, err := v.do(ctx, http.MethodGet, path, token, nil)
	if err != nil {
		return "", 0, err
	}
	var resp struct {
		Data struct {
			Data     map[string]any `json:"data"`
			Metadata struct {
				Version   int    `json:"version"`
				Destroyed bool   `json:"destroyed"`
				Deleted   string `json:"deletion_time"`
			} `json:"metadata"`
		} `json:"data"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return "", 0, fmt.Errorf("vault: decoding %s: %w", ref.Raw, err)
	}
	if resp.Data.Metadata.Destroyed || resp.Data.Metadata.Deleted != "" || resp.Data.Data == nil {
		return "", 0, fmt.Errorf("%w: version %d of %s is deleted", ErrNotFound, resp.Data.Metadata.Version, ref.Raw)
	}
	val, err := pick(resp.Data.Data, ref.Key, ref.Raw)
	if err != nil {
		return "", 0, err
	}
	return val, resp.Data.Metadata.Version, nil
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
