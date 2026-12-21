package secrets

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// Azure reads Azure Key Vault secrets.
//
// A reference is azkv:<vault>/<secret>, or azkv:<vault>/<secret>/<version>
// to pin one; <vault> is the vault's name (its host is <vault>.vault.azure.net)
// or a full https URL. Key Vault versions every set, so the previous
// version is the newest enabled version older than the current one.
//
// Identity comes from client credentials (AZURE_TENANT_ID, AZURE_CLIENT_ID,
// AZURE_CLIENT_SECRET), a federated token file (AZURE_FEDERATED_TOKEN_FILE,
// the workload-identity layout), or managed identity through either the
// App Service endpoint (IDENTITY_ENDPOINT / IDENTITY_HEADER) or the IMDS.
type Azure struct {
	TenantID, ClientID, ClientSecret string
	FederatedTokenFile               string
	// AuthorityHost defaults to https://login.microsoftonline.com.
	// AuthorityHost and VaultEndpoint are held to the rule for Artio's own
	// links (endpoint.go): https, or plain http to loopback only under
	// ARTIO_ALLOW_LOOPBACK_HTTP=1. The client secret goes to the one and the
	// bearer to the other.
	AuthorityHost string
	// VaultEndpoint overrides https://<vault>.vault.azure.net; tests.
	VaultEndpoint string
	// IdentityEndpoint overrides the managed identity endpoint; tests.
	IdentityEndpoint string
	Timeout          time.Duration

	client *http.Client
	mu     sync.Mutex
	token  string
	expiry time.Time

	// envErr is a secret AzureFromEnv could not read; every request fails
	// with it rather than fall through to a different identity.
	envErr error
}

const azureScope = "https://vault.azure.net/.default"

// AzureFromEnv reads the AZURE_* identity variables and the two
// managed-identity endpoints.
//
// The client secret is read through package secretenv: from
// AZURE_CLIENT_SECRET_FILE, and from AZURE_CLIENT_SECRET only under
// -allow-env-secrets or ARTIO_ALLOW_ENV_SECRETS=1. Workload and managed
// identity need no secret at all. IDENTITY_HEADER is put in the environment by
// the Azure platform itself and is read as it is.
func AzureFromEnv() *Azure {
	z := &Azure{
		TenantID:           os.Getenv("AZURE_TENANT_ID"),
		ClientID:           os.Getenv("AZURE_CLIENT_ID"),
		FederatedTokenFile: os.Getenv("AZURE_FEDERATED_TOKEN_FILE"),
		AuthorityHost:      os.Getenv("AZURE_AUTHORITY_HOST"),
		VaultEndpoint:      os.Getenv("AZURE_KEYVAULT_ENDPOINT"),
		IdentityEndpoint:   os.Getenv("IDENTITY_ENDPOINT"),
	}
	var err error
	if z.ClientSecret, err = secretenv.Get("AZURE_CLIENT_SECRET"); err != nil {
		z.envErr = fmt.Errorf("azure: %w", err)
	}
	return z
}

func (z *Azure) httpClient() *http.Client {
	z.mu.Lock()
	defer z.mu.Unlock()
	if z.client == nil {
		t := z.Timeout
		if t <= 0 {
			t = 15 * time.Second
		}
		// A redirect would replay X-IDENTITY-HEADER and a token request's
		// body (the client secret): followed only within one origin.
		z.client = &http.Client{Timeout: t, Transport: proxiedTransport("azure"), CheckRedirect: SameOrigin}
	}
	return z.client
}

// accessToken returns a bearer token for Key Vault, cached until near expiry.
func (z *Azure) accessToken(ctx context.Context) (string, error) {
	if z.envErr != nil {
		return "", z.envErr
	}
	z.mu.Lock()
	if z.token != "" && time.Now().Before(z.expiry) {
		t := z.token
		z.mu.Unlock()
		return t, nil
	}
	z.mu.Unlock()

	var tok string
	var ttl time.Duration
	var err error
	switch {
	case z.TenantID != "" && z.ClientID != "" && (z.ClientSecret != "" || z.FederatedTokenFile != ""):
		tok, ttl, err = z.clientCredentials(ctx)
	case z.IdentityEndpoint != "" || os.Getenv("IDENTITY_HEADER") != "":
		tok, ttl, err = z.managedIdentity(ctx, z.IdentityEndpoint, os.Getenv("IDENTITY_HEADER"))
	default:
		tok, ttl, err = z.managedIdentity(ctx, "", "")
	}
	if err != nil {
		return "", err
	}
	if ttl <= 0 {
		ttl = time.Hour
	}
	z.mu.Lock()
	z.token, z.expiry = tok, time.Now().Add(ttl-ttl/4)
	z.mu.Unlock()
	return tok, nil
}

func (z *Azure) clientCredentials(ctx context.Context) (string, time.Duration, error) {
	host := z.AuthorityHost
	if host == "" {
		host = "https://login.microsoftonline.com"
	}
	form := url.Values{"grant_type": {"client_credentials"}, "client_id": {z.ClientID}, "scope": {azureScope}}
	if z.ClientSecret != "" {
		form.Set("client_secret", z.ClientSecret)
	} else {
		jwt, err := os.ReadFile(z.FederatedTokenFile)
		if err != nil {
			return "", 0, fmt.Errorf("azure: federated token: %w", err)
		}
		form.Set("client_assertion_type", "urn:ietf:params:oauth:client-assertion-type:jwt-bearer")
		form.Set("client_assertion", strings.TrimSpace(string(jwt)))
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost,
		strings.TrimRight(host, "/")+"/"+z.TenantID+"/oauth2/v2.0/token", strings.NewReader(form.Encode()))
	if err != nil {
		return "", 0, err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	return z.tokenResponse(req)
}

func (z *Azure) managedIdentity(ctx context.Context, endpoint, header string) (string, time.Duration, error) {
	q := url.Values{"resource": {"https://vault.azure.net"}}
	var req *http.Request
	var err error
	if endpoint != "" {
		q.Set("api-version", "2019-08-01")
		req, err = http.NewRequestWithContext(ctx, http.MethodGet, endpoint+"?"+q.Encode(), nil)
		if err != nil {
			return "", 0, err
		}
		req.Header.Set("X-IDENTITY-HEADER", header)
	} else {
		q.Set("api-version", "2018-02-01")
		if z.ClientID != "" {
			q.Set("client_id", z.ClientID)
		}
		req, err = http.NewRequestWithContext(ctx, http.MethodGet,
			"http://169.254.169.254/metadata/identity/oauth2/token?"+q.Encode(), nil)
		if err != nil {
			return "", 0, err
		}
		req.Header.Set("Metadata", "true")
	}
	tok, ttl, err := z.tokenResponse(req)
	if err != nil {
		return "", 0, fmt.Errorf("azure: no client credentials and managed identity failed: %w", err)
	}
	return tok, ttl, nil
}

func (z *Azure) tokenResponse(req *http.Request) (string, time.Duration, error) {
	resp, err := z.httpClient().Do(req)
	if err != nil {
		return "", 0, fmt.Errorf("azure: token: %w", err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode/100 != 2 {
		return "", 0, fmt.Errorf("azure: token endpoint answered %d: %s", resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	var t struct {
		AccessToken string          `json:"access_token"`
		ExpiresIn   json.RawMessage `json:"expires_in"`
	}
	if err := json.Unmarshal(raw, &t); err != nil || t.AccessToken == "" {
		return "", 0, errors.New("azure: token endpoint returned no token")
	}
	var secs float64
	if len(t.ExpiresIn) > 0 {
		var n json.Number
		if json.Unmarshal(t.ExpiresIn, &n) == nil {
			secs, _ = n.Float64()
		} else {
			var s string
			if json.Unmarshal(t.ExpiresIn, &s) == nil {
				fmt.Sscanf(s, "%f", &secs)
			}
		}
	}
	return t.AccessToken, time.Duration(secs) * time.Second, nil
}

func (z *Azure) base(vault string) string {
	if z.VaultEndpoint != "" {
		return strings.TrimRight(z.VaultEndpoint, "/")
	}
	if strings.HasPrefix(vault, "https://") {
		return strings.TrimRight(vault, "/")
	}
	return "https://" + vault + ".vault.azure.net"
}

type azSecret struct {
	Value      string `json:"value"`
	ID         string `json:"id"`
	Attributes struct {
		Enabled bool  `json:"enabled"`
		Created int64 `json:"created"`
	} `json:"attributes"`
}

// Resolve reads the secret and, unless a version was pinned, the newest
// enabled version before it.
func (z *Azure) Resolve(ctx context.Context, ref Ref) (Secret, error) {
	vault, rest, ok := strings.Cut(strings.Trim(ref.Path, "/"), "/")
	if !ok || rest == "" {
		return Secret{}, fmt.Errorf("azure: %s: want azkv:<vault>/<secret>[/<version>]", ref.Raw)
	}
	name, version, _ := strings.Cut(rest, "/")
	if z.VaultEndpoint != "" {
		if err := CheckArtioEndpoint("AZURE_KEYVAULT_ENDPOINT", z.VaultEndpoint); err != nil {
			return Secret{}, fmt.Errorf("azure: %w", err)
		}
	}
	if z.AuthorityHost != "" {
		if err := CheckArtioEndpoint("AZURE_AUTHORITY_HOST", z.AuthorityHost); err != nil {
			return Secret{}, fmt.Errorf("azure: %w", err)
		}
	}
	tok, err := z.accessToken(ctx)
	if err != nil {
		return Secret{}, err
	}
	base := z.base(vault)
	cur, err := z.get(ctx, tok, base+"/secrets/"+url.PathEscape(name)+"/"+url.PathEscape(version))
	if err != nil {
		return Secret{}, err
	}
	s := Secret{Value: cur.Value, Version: versionOf(cur.ID)}
	if version != "" {
		return s, nil
	}
	// The previous version: newest enabled, created before the current.
	var list struct {
		Value []azSecret `json:"value"`
	}
	if raw, err := z.getRaw(ctx, tok, base+"/secrets/"+url.PathEscape(name)+"/versions?maxresults=25"); err == nil &&
		json.Unmarshal(raw, &list) == nil {
		sort.Slice(list.Value, func(i, j int) bool { return list.Value[i].Attributes.Created > list.Value[j].Attributes.Created })
		for _, v := range list.Value {
			if !v.Attributes.Enabled || versionOf(v.ID) == s.Version || v.Attributes.Created > cur.Attributes.Created {
				continue
			}
			if prev, err := z.get(ctx, tok, base+"/secrets/"+url.PathEscape(name)+"/"+versionOf(v.ID)); err == nil {
				s.Previous, s.PreviousVersion = prev.Value, versionOf(v.ID)
			}
			break
		}
	}
	return s, nil
}

func versionOf(id string) string {
	i := strings.LastIndex(id, "/")
	if i < 0 {
		return id
	}
	return id[i+1:]
}

func (z *Azure) get(ctx context.Context, tok, u string) (azSecret, error) {
	raw, err := z.getRaw(ctx, tok, u)
	if err != nil {
		return azSecret{}, err
	}
	var s azSecret
	if err := json.Unmarshal(raw, &s); err != nil {
		return azSecret{}, fmt.Errorf("azure: decoding secret: %w", err)
	}
	return s, nil
}

func (z *Azure) getRaw(ctx context.Context, tok, u string) ([]byte, error) {
	sep := "?"
	if strings.Contains(u, "?") {
		sep = "&"
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(u, "/")+sep+"api-version=7.4", nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	resp, err := z.httpClient().Do(req)
	if err != nil {
		return nil, fmt.Errorf("azure: %w", err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	switch {
	case resp.StatusCode == http.StatusNotFound:
		return nil, fmt.Errorf("%w: %s", ErrNotFound, u)
	case resp.StatusCode/100 != 2:
		return nil, fmt.Errorf("azure: key vault answered %d: %s", resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	return raw, nil
}
