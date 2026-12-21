package unity

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// Talking to Unity Catalog.
//
// Column tags go through the Entity Tag Assignments API, which needs no SQL
// warehouse — the alternative, ALTER TABLE ... SET TAGS through the Statement
// Execution API, would require one to be configured and running before a
// classification could be published.
//
// Credentials come from the environment, never argv. The run manifest records
// every argument verbatim, so a token on the command line would be written into
// the audit trail this platform exists to produce.

const (
	tagsPath = "/api/2.1/unity-catalog/entity-tag-assignments"

	// entityType for a column. Plural and lowercase, as the API defines it.
	entityTypeColumn = "columns"

	requestTimeout = 30 * time.Second

	// tokenPath is the workspace's OAuth2 token endpoint. A service principal
	// authenticates against the workspace it will act on, not against the
	// account, because the tag write is a workspace API call.
	tokenPath = "/oidc/v1/token" // #nosec G101 -- not a credential: the Databricks workspace OIDC token endpoint path, joined to the workspace host to request a token

	// tokenScope is what Databricks issues a workspace access token for.
	// There is no narrower scope for the tag API; "all-apis" is the grant
	// Databricks documents for a service principal, and the privileges are
	// bounded by what the principal was granted in Unity, not by the scope.
	tokenScope = "all-apis"

	// refreshMargin renews a minted token early. A token that expires between
	// the check and the request arrives at the API as a 401, and a run would
	// report a permission problem it does not have.
	refreshMargin = time.Minute
)

// Config is what this client needs to reach a workspace.
//
// Two ways to authenticate, because deployments differ on what they are
// allowed to hold. A personal access token is one secret and works
// immediately; a service principal's client credentials are what a governed
// workspace issues to a machine, and are what survives the person who created
// them leaving. Either is enough, and a static token wins when both are
// present so that turning OAuth on cannot silently change which identity a
// running pipeline acts as.
type Config struct {
	// Host is the workspace URL with no /api suffix.
	Host string

	// Token is a static bearer credential — a personal access token, or one
	// minted elsewhere. When set, nothing here mints anything.
	Token string

	// ClientID and ClientSecret are a service principal's OAuth2 client
	// credentials. The secret is only ever sent in a POST body to the
	// workspace's token endpoint: never in a URL, never in a header this
	// client logs, never in an error.
	ClientID     string
	ClientSecret string
}

// oauth reports whether this configuration mints its own tokens.
func (c Config) oauth() bool {
	return c.Token == "" && c.ClientID != "" && c.ClientSecret != ""
}

// ConfigFromEnv reads the workspace configuration.
//
// Absent configuration is not an error: most deployments do not use Unity's
// governance features, and the caller treats "not configured" as "skip the
// native tags and say so". Partial configuration IS an error, because it is
// always a mistake — somebody meant to turn this on.
//
// The token and the client secret are read through secretenv: from
// ARTIO_UNITY_TOKEN_FILE and ARTIO_UNITY_CLIENT_SECRET_FILE, and from the plain
// variables only under -allow-env-secrets or ARTIO_ALLOW_ENV_SECRETS=1.
func ConfigFromEnv() (Config, bool, error) {
	token, err := secretenv.Get("ARTIO_UNITY_TOKEN")
	if err != nil {
		return Config{}, false, err
	}
	secret, err := secretenv.Get("ARTIO_UNITY_CLIENT_SECRET")
	if err != nil {
		return Config{}, false, err
	}
	cfg := Config{
		Host:         strings.TrimRight(strings.TrimSpace(os.Getenv("ARTIO_UNITY_HOST")), "/"),
		Token:        strings.TrimSpace(token),
		ClientID:     strings.TrimSpace(os.Getenv("ARTIO_UNITY_CLIENT_ID")),
		ClientSecret: strings.TrimSpace(secret),
	}
	if cfg.Host == "" && cfg.Token == "" && cfg.ClientID == "" && cfg.ClientSecret == "" {
		return Config{}, false, nil
	}
	var missing []string
	if cfg.Host == "" {
		missing = append(missing, "ARTIO_UNITY_HOST")
	}
	switch {
	case cfg.Token != "":
		// A static bearer needs nothing else.
	case cfg.ClientID != "" && cfg.ClientSecret != "":
		// A service principal mints its own.
	case cfg.ClientID != "":
		missing = append(missing, "ARTIO_UNITY_CLIENT_SECRET")
	case cfg.ClientSecret != "":
		missing = append(missing, "ARTIO_UNITY_CLIENT_ID")
	default:
		// Named the way it has always been named — a deployment reading this
		// message is far more likely to be missing the token it already had
		// than to be halfway through adopting a service principal.
		missing = append(missing,
			"ARTIO_UNITY_TOKEN (or ARTIO_UNITY_CLIENT_ID and ARTIO_UNITY_CLIENT_SECRET)")
	}
	if len(missing) > 0 {
		return Config{}, false, fmt.Errorf(
			"Unity tagging is partly configured; missing %s", strings.Join(missing, ", "))
	}
	host, err := workspaceOrigin(cfg.Host, os.Getenv("ARTIO_UNITY_ALLOW_PORT") == "1")
	if err != nil {
		return Config{}, false, err
	}
	cfg.Host = host
	return cfg, true, nil
}

// workspaceOrigin validates ARTIO_UNITY_HOST exactly and returns it as
// https://host[:port], lower-cased. This is where the bearer, and a service
// principal's client_secret, are sent, so a prefix check is not enough: the
// value must be an https origin and nothing else — no userinfo (which can
// hide the real host: https://workspace@evil), no path, query or fragment,
// no port other than 443 unless ARTIO_UNITY_ALLOW_PORT=1, and not a
// loopback, link-local or cloud-metadata address, nor a number that a
// resolver may read as one (2852039166 and 0xa9fea9fe are 169.254.169.254).
func workspaceOrigin(raw string, allowPort bool) (string, error) {
	bad := func(why string) (string, error) {
		return "", fmt.Errorf("ARTIO_UNITY_HOST must be the workspace's https origin "+
			"(https://<workspace host>), got %q: %s", raw, why)
	}
	u, err := url.Parse(raw)
	if err != nil {
		return bad("it does not parse as a URL")
	}
	if !strings.EqualFold(u.Scheme, "https") {
		// The token is a bearer credential, and a client secret is worse: it
		// is posted to this host to obtain one. Plaintext would hand either
		// to anything on the path.
		return bad("it must be https")
	}
	switch {
	case u.Opaque != "":
		return bad("it has no //host part")
	case u.User != nil:
		return bad("it carries userinfo, which can hide the host the credential goes to")
	case strings.HasSuffix(u.Path, "/api"):
		return bad("leave off the /api suffix")
	case u.Path != "" && u.Path != "/":
		return bad("it has a path")
	case u.RawQuery != "" || u.ForceQuery:
		return bad("it has a query")
	case u.Fragment != "" || strings.Contains(raw, "#"):
		return bad("it has a fragment")
	}
	host := strings.ToLower(u.Hostname())
	if host == "" {
		return bad("it names no host")
	}
	if port := u.Port(); port != "" && port != "443" && !allowPort {
		return bad("it names port " + port + "; set ARTIO_UNITY_ALLOW_PORT=1 if the workspace really listens there")
	}
	if ProxyAlwaysDirect(host) {
		return bad("it is a loopback, link-local or cloud-metadata address")
	}
	if net.ParseIP(host) == nil && numericHost(host) {
		return bad("it is a number some resolvers read as an IP address")
	}
	origin := "https://" + host
	if strings.Contains(host, ":") {
		origin = "https://[" + host + "]"
	}
	if port := u.Port(); port != "" {
		origin += ":" + port
	}
	return origin, nil
}

// numericHost reports a host whose last label is not a name: digits, or a
// 0x-prefixed hex number. inet_aton reads "2852039166", "0xa9fea9fe" and
// "169.254.43518" as addresses; no workspace is named like that.
func numericHost(host string) bool {
	last := host[strings.LastIndex(host, ".")+1:]
	if strings.HasPrefix(last, "0x") {
		return true
	}
	for _, r := range last {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}

// Client assigns tags to Unity entities.
type Client struct {
	cfg  Config
	http *http.Client

	// The minted bearer, when the configuration is a service principal's.
	// Guarded because SetColumnTags makes one call per tag per column and a
	// future caller doing those concurrently would otherwise mint one token
	// per request — which is not merely wasteful: Databricks rate-limits the
	// token endpoint far more tightly than the API it lets you call.
	mu        sync.Mutex
	token     string
	tokenTill time.Time

	// now is the clock, so expiry can be tested without waiting an hour.
	now func() time.Time
}

// NewClient builds a client. The workspace is a customer system: the proxy
// rule (proxy.go) applies, HTTPS_PROXY/NO_PROXY honoured with TLS verified
// against the workspace. A malformed proxy variable fails every call, naming
// the variable. A redirect is followed only to the workspace's own scheme,
// host and port (sameOrigin), so neither the client_secret in a token
// request's body nor the bearer is replayed to another host.
func NewClient(cfg Config) *Client {
	var rt http.RoundTripper
	if tr, err := ProxyTransport(); err != nil {
		rt = failingTransport{fmt.Errorf("unity: %w", err)}
	} else {
		tr.TLSClientConfig = &tls.Config{MinVersion: tlsMinVersion()}
		rt = tr
	}
	return &Client{
		cfg:  cfg,
		http: &http.Client{Timeout: requestTimeout, Transport: rt, CheckRedirect: sameOrigin},
		now:  time.Now,
	}
}

type failingTransport struct{ err error }

func (f failingTransport) RoundTrip(*http.Request) (*http.Response, error) { return nil, f.err }

// bearer returns the credential to present, minting one if this client
// authenticates as a service principal.
//
// Cached until a minute before it expires. Databricks issues workspace tokens
// with an hour's life, and a classification publish is many calls in a few
// seconds, so without this every tag on every column would be a round trip to
// the token endpoint before the round trip that does the work.
func (c *Client) bearer(ctx context.Context) (string, error) {
	if c.cfg.Token != "" {
		return c.cfg.Token, nil
	}
	if !c.cfg.oauth() {
		return "", fmt.Errorf("unity: no credential configured")
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.token != "" && c.clock().Before(c.tokenTill) {
		return c.token, nil
	}
	token, lifetime, err := c.mintToken(ctx)
	if err != nil {
		return "", err
	}
	c.token = token
	// A response that does not say how long the token lives is not cached:
	// guessing an hour and being wrong is a 401 in the middle of a publish,
	// and minting per request is merely slow.
	if lifetime > refreshMargin {
		c.tokenTill = c.clock().Add(lifetime - refreshMargin)
	} else {
		c.tokenTill = time.Time{}
	}
	return token, nil
}

func (c *Client) clock() time.Time {
	if c.now == nil {
		return time.Now()
	}
	return c.now()
}

// mintToken performs the OAuth2 client-credentials grant against the
// workspace's token endpoint.
//
// The secret goes in the request body as a form field. Not in the URL, where
// it would be recorded by every proxy and access log between here and the
// workspace; not in a header this code writes anywhere. Databricks also
// accepts HTTP Basic for this grant, which puts the same secret in a header —
// the body form is the one that keeps it out of the places credentials leak
// from.
func (c *Client) mintToken(ctx context.Context) (string, time.Duration, error) {
	form := url.Values{
		"grant_type":    {"client_credentials"},
		"client_id":     {c.cfg.ClientID},
		"client_secret": {c.cfg.ClientSecret},
		"scope":         {tokenScope},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost,
		c.cfg.Host+tokenPath, strings.NewReader(form.Encode()))
	if err != nil {
		return "", 0, fmt.Errorf("unity token request: %w", err)
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")

	res, err := c.http.Do(req)
	if err != nil {
		// %w carries the URL, which is the host and the token path — never
		// the body, which is where the secret is.
		return "", 0, fmt.Errorf("unity token request: %w", err)
	}
	defer res.Body.Close()

	payload, err := io.ReadAll(io.LimitReader(res.Body, 1<<20))
	if err != nil {
		return "", 0, fmt.Errorf("read unity token response: %w", err)
	}
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		return "", 0, fmt.Errorf("unity oauth: %w", apiError(res.StatusCode, payload))
	}

	var minted struct {
		AccessToken string `json:"access_token"`
		TokenType   string `json:"token_type"`
		ExpiresIn   int64  `json:"expires_in"`
		// The endpoint reports a failure in the body with a 200 in some
		// gateway configurations; read it rather than presenting an empty
		// bearer and blaming the API for the 401.
		Error       string `json:"error"`
		Description string `json:"error_description"`
	}
	if err := json.Unmarshal(payload, &minted); err != nil {
		return "", 0, fmt.Errorf("unity oauth: token response is not JSON")
	}
	if minted.AccessToken == "" {
		if minted.Error != "" {
			return "", 0, fmt.Errorf("unity oauth: %s: %s", minted.Error, minted.Description)
		}
		return "", 0, fmt.Errorf("unity oauth: the token response carried no access_token")
	}
	if minted.TokenType != "" && !strings.EqualFold(minted.TokenType, "Bearer") {
		return "", 0, fmt.Errorf("unity oauth: token_type is %q, and this client sends a Bearer", minted.TokenType)
	}
	return minted.AccessToken, time.Duration(minted.ExpiresIn) * time.Second, nil
}

// assignment is the API's EntityTagAssignment. Sent as the bare object, not
// wrapped in an envelope.
type assignment struct {
	EntityType string `json:"entity_type"`
	EntityName string `json:"entity_name"`
	TagKey     string `json:"tag_key"`
	TagValue   string `json:"tag_value,omitempty"`
}

// SetTag assigns one tag to one column, creating or updating it.
//
// The API separates create from update, so an existing tag makes the create
// conflict. Rather than reading first — which costs a round trip on every tag
// and still races — the conflict is treated as the signal to update.
func (c *Client) SetTag(ctx context.Context, entityName, key, value string) error {
	body := assignment{
		EntityType: entityTypeColumn,
		EntityName: entityName,
		TagKey:     key,
		TagValue:   value,
	}
	status, payload, err := c.do(ctx, http.MethodPost, tagsPath, body)
	if err != nil {
		return err
	}
	switch {
	case status >= 200 && status < 300:
		return nil
	case status == http.StatusConflict:
		return c.updateTag(ctx, entityName, key, value)
	default:
		return apiError(status, payload)
	}
}

func (c *Client) updateTag(ctx context.Context, entityName, key, value string) error {
	// The tag key travels in the path here and may contain characters that
	// need escaping; governed tag keys are hierarchical and can contain a
	// slash, which unescaped routes to no endpoint and 404s.
	path := fmt.Sprintf("%s/%s/%s/tags/%s",
		tagsPath, entityTypeColumn, entityName, url.PathEscape(key))
	path += "?update_mask=tag_value"

	body := assignment{
		EntityType: entityTypeColumn,
		EntityName: entityName,
		TagKey:     key,
		TagValue:   value,
	}
	status, payload, err := c.do(ctx, http.MethodPatch, path, body)
	if err != nil {
		return err
	}
	if status < 200 || status >= 300 {
		return apiError(status, payload)
	}
	return nil
}

// DeleteTag removes one tag from one column.
//
// A missing tag is success: the desired state is "this tag is not here", and
// failing because it was already absent would make every run after a
// declassification report an error.
func (c *Client) DeleteTag(ctx context.Context, entityName, key string) error {
	path := fmt.Sprintf("%s/%s/%s/tags/%s",
		tagsPath, entityTypeColumn, entityName, url.PathEscape(key))
	status, payload, err := c.do(ctx, http.MethodDelete, path, nil)
	if err != nil {
		return err
	}
	if status == http.StatusNotFound || (status >= 200 && status < 300) {
		return nil
	}
	return apiError(status, payload)
}

func apiError(status int, payload []byte) error {
	var parsed struct {
		ErrorCode string `json:"error_code"`
		Message   string `json:"message"`
	}
	if json.Unmarshal(payload, &parsed) == nil && parsed.Message != "" {
		if parsed.ErrorCode != "" {
			return fmt.Errorf("unity %d %s: %s", status, parsed.ErrorCode, parsed.Message)
		}
		return fmt.Errorf("unity %d: %s", status, parsed.Message)
	}
	return fmt.Errorf("unity %d: %s", status, truncate(strings.TrimSpace(string(payload)), 300))
}

func (c *Client) do(ctx context.Context, method, path string, body any) (int, []byte, error) {
	var reader io.Reader
	if body != nil {
		encoded, err := json.Marshal(body)
		if err != nil {
			return 0, nil, err
		}
		reader = bytes.NewReader(encoded)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.cfg.Host+path, reader)
	if err != nil {
		return 0, nil, err
	}
	bearer, err := c.bearer(ctx)
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Authorization", "Bearer "+bearer)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}

	res, err := c.http.Do(req)
	if err != nil {
		// The URL can carry the host but never the token, which is a header.
		return 0, nil, fmt.Errorf("unity request: %w", err)
	}
	defer res.Body.Close()

	payload, err := io.ReadAll(io.LimitReader(res.Body, 1<<20))
	if err != nil {
		return res.StatusCode, nil, fmt.Errorf("read unity response: %w", err)
	}
	return res.StatusCode, payload, nil
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "…"
}

// SetColumnTags tags every classified column and clears the declassified ones.
//
// One call per tag per column: the API assigns a single tag at a time, and
// Unity's SQL form is likewise one statement per column. The first failure
// stops the rest — a half-tagged table is bad, but continuing past an auth or
// privilege failure just produces the same error N more times and buries the
// first one, which is the one that says what to fix.
func (c *Client) SetColumnTags(ctx context.Context, table string, cols []Column, declassified []string) (int, error) {
	tagged := 0
	for _, col := range cols {
		entity, err := EntityName(table, col.Name)
		if err != nil {
			return tagged, err
		}
		tags, err := col.Tags()
		if err != nil {
			return tagged, fmt.Errorf("column %s: %w", col.Name, err)
		}
		for _, key := range TagKeys() {
			value, present := tags[key]
			if !present {
				continue
			}
			if err := c.SetTag(ctx, entity, key, value); err != nil {
				return tagged, fmt.Errorf("tag %s on %s: %w", key, entity, err)
			}
		}
		tagged++
	}

	for _, name := range declassified {
		entity, err := EntityName(table, name)
		if err != nil {
			return tagged, err
		}
		for _, key := range TagKeys() {
			if err := c.DeleteTag(ctx, entity, key); err != nil {
				return tagged, fmt.Errorf("clear %s on %s: %w", key, entity, err)
			}
		}
	}
	return tagged, nil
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
