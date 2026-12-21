package secrets

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// AWS reads AWS Secrets Manager.
//
// A reference is awssm:<name or ARN>#<key>. The secret's string is parsed
// as JSON when the reference names a key (the console's default layout);
// with no key the whole string is the value. The previous version is the
// AWSPREVIOUS staging label, which Secrets Manager moves on every rotation
// — again exactly the history a grace period needs.
//
// Requests are signed with Signature Version 4 here rather than through
// the SDK. Credentials come, in order, from the environment, the ECS or
// EKS container credential endpoint, and the EC2 instance metadata
// service (IMDSv2).
type AWS struct {
	Region string
	// Endpoint overrides the service URL; tests and local emulators. It is
	// held to the rule for Artio's own links (endpoint.go): https, or plain
	// http to loopback only under ARTIO_ALLOW_LOOPBACK_HTTP=1.
	Endpoint string
	// AccessKeyID, SecretAccessKey and SessionToken are static credentials.
	// Empty means discover them.
	AccessKeyID, SecretAccessKey, SessionToken string
	Timeout                                    time.Duration

	client *http.Client
	mu     sync.Mutex
	creds  awsCreds

	// envErr is a secret AWSFromEnv could not read; every request fails with
	// it rather than fall through to a different identity.
	envErr error
}

type awsCreds struct {
	key, secret, token string
	expiry             time.Time
}

// AWSFromEnv reads AWS_REGION (or AWS_DEFAULT_REGION), the AWS_ACCESS_KEY_ID
// family, and AWS_ENDPOINT_URL_SECRETS_MANAGER. The secret key and the
// session token are read through package secretenv: from
// AWS_SECRET_ACCESS_KEY_FILE and AWS_SESSION_TOKEN_FILE, and from the plain
// variables only under -allow-env-secrets or ARTIO_ALLOW_ENV_SECRETS=1. A task
// or instance role needs neither.
func AWSFromEnv() *AWS {
	region := os.Getenv("AWS_REGION")
	if region == "" {
		region = os.Getenv("AWS_DEFAULT_REGION")
	}
	a := &AWS{
		Region:      region,
		Endpoint:    os.Getenv("AWS_ENDPOINT_URL_SECRETS_MANAGER"),
		AccessKeyID: os.Getenv("AWS_ACCESS_KEY_ID"),
	}
	var err error
	if a.SecretAccessKey, err = secretenv.Get("AWS_SECRET_ACCESS_KEY"); err != nil {
		a.envErr = fmt.Errorf("aws: %w", err)
	}
	if a.SessionToken, err = secretenv.Get("AWS_SESSION_TOKEN"); err != nil && a.envErr == nil {
		a.envErr = fmt.Errorf("aws: %w", err)
	}
	return a
}

func (a *AWS) httpClient() *http.Client {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.client == nil {
		t := a.Timeout
		if t <= 0 {
			t = 15 * time.Second
		}
		// A redirect would replay the signed headers, the session token
		// among them, and the body: followed only within one origin.
		a.client = &http.Client{Timeout: t, Transport: proxiedTransport("aws"), CheckRedirect: SameOrigin}
	}
	return a.client
}

// proxiedTransport is the transport for the cloud secret stores: the proxy
// rule (proxy.go), which also keeps instance metadata direct. A malformed
// proxy variable fails every request with the variable named.
func proxiedTransport(what string) http.RoundTripper {
	tr, err := ProxyTransport()
	if err != nil {
		return failingTransport{fmt.Errorf("%s: %w", what, err)}
	}
	return tr
}

type failingTransport struct{ err error }

func (f failingTransport) RoundTrip(*http.Request) (*http.Response, error) { return nil, f.err }

// credentials returns usable credentials, discovering them once.
func (a *AWS) credentials(ctx context.Context) (awsCreds, error) {
	if a.envErr != nil {
		return awsCreds{}, a.envErr
	}
	if a.AccessKeyID != "" && a.SecretAccessKey != "" {
		return awsCreds{key: a.AccessKeyID, secret: a.SecretAccessKey, token: a.SessionToken}, nil
	}
	a.mu.Lock()
	c := a.creds
	a.mu.Unlock()
	if c.key != "" && time.Now().Add(time.Minute).Before(c.expiry) {
		return c, nil
	}
	c, err := a.discover(ctx)
	if err != nil {
		return awsCreds{}, err
	}
	a.mu.Lock()
	a.creds = c
	a.mu.Unlock()
	return c, nil
}

// discover tries the container endpoint, then IMDSv2.
func (a *AWS) discover(ctx context.Context) (awsCreds, error) {
	client := a.httpClient()
	// ECS and EKS Pod Identity hand a relative or full URI to a local agent.
	if rel := os.Getenv("AWS_CONTAINER_CREDENTIALS_RELATIVE_URI"); rel != "" {
		return a.fetchCreds(ctx, client, "http://169.254.170.2"+rel, "")
	}
	if full := os.Getenv("AWS_CONTAINER_CREDENTIALS_FULL_URI"); full != "" {
		// Put there by the platform, not the operator (EKS Pod Identity
		// writes the _FILE form, other agents the variable), so it is read
		// as it is rather than through secretenv.
		auth := os.Getenv("AWS_CONTAINER_AUTHORIZATION_TOKEN")
		if f := os.Getenv("AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE"); f != "" && auth == "" {
			if b, err := os.ReadFile(f); err == nil { // #nosec G304 G703 -- f is AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE, which the ECS/EKS Pod Identity agent sets in the container's environment; read only when AWS_CONTAINER_CREDENTIALS_FULL_URI is set and the token variable is not
				auth = strings.TrimSpace(string(b))
			}
		}
		return a.fetchCreds(ctx, client, full, auth)
	}
	// IMDSv2: a session token first, then the role's credentials.
	imds := os.Getenv("AWS_EC2_METADATA_SERVICE_ENDPOINT")
	if imds == "" {
		imds = "http://169.254.169.254"
	}
	if strings.EqualFold(os.Getenv("AWS_EC2_METADATA_DISABLED"), "true") {
		return awsCreds{}, errors.New("aws: no credentials: set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY, or run with a task or instance role")
	}
	short, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(short, http.MethodPut, imds+"/latest/api/token", nil) // #nosec G704 -- URL is the IMDS base (AWS_EC2_METADATA_SERVICE_ENDPOINT from the process environment, default http://169.254.169.254) plus the constant /latest/api/token
	req.Header.Set("X-aws-ec2-metadata-token-ttl-seconds", "300")
	resp, err := client.Do(req) // #nosec G704 -- sends the IMDSv2 token PUT built just above on the IMDS base (AWS_EC2_METADATA_SERVICE_ENDPOINT or 169.254.169.254); no request data reaches the URL
	if err != nil {
		return awsCreds{}, fmt.Errorf("aws: no credentials in the environment and no instance metadata: %w", err)
	}
	tok, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	hdr := http.Header{"X-aws-ec2-metadata-token": {string(tok)}}
	roleList, err := a.get(short, client, imds+"/latest/meta-data/iam/security-credentials/", hdr)
	if err != nil {
		return awsCreds{}, fmt.Errorf("aws: instance role: %w", err)
	}
	role := strings.TrimSpace(strings.SplitN(string(roleList), "\n", 2)[0])
	return a.fetchCreds(ctx, client, imds+"/latest/meta-data/iam/security-credentials/"+role, string(tok))
}

func (a *AWS) get(ctx context.Context, client *http.Client, url string, hdr http.Header) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil) // #nosec G704 -- url comes only from discover: 169.254.170.2 + AWS_CONTAINER_CREDENTIALS_RELATIVE_URI, AWS_CONTAINER_CREDENTIALS_FULL_URI, or the IMDS base, all from the platform-set process environment
	if err != nil {
		return nil, err
	}
	for k, v := range hdr {
		req.Header[k] = v
	}
	resp, err := client.Do(req) // #nosec G704 -- sends the GET built above for a discover URL (container-credentials endpoint or IMDS, from the platform-set environment); the body read is capped at 1 MiB
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode/100 != 2 {
		return nil, fmt.Errorf("%s answered %d", url, resp.StatusCode)
	}
	return b, nil
}

func (a *AWS) fetchCreds(ctx context.Context, client *http.Client, url, auth string) (awsCreds, error) {
	hdr := http.Header{}
	if auth != "" {
		hdr.Set("Authorization", auth)
		hdr.Set("X-aws-ec2-metadata-token", auth)
	}
	b, err := a.get(ctx, client, url, hdr)
	if err != nil {
		return awsCreds{}, fmt.Errorf("aws: credentials: %w", err)
	}
	var c struct {
		AccessKeyID     string `json:"AccessKeyId"`
		SecretAccessKey string `json:"SecretAccessKey"`
		Token           string `json:"Token"`
		Expiration      string `json:"Expiration"`
	}
	if err := json.Unmarshal(b, &c); err != nil || c.AccessKeyID == "" {
		return awsCreds{}, errors.New("aws: credential endpoint returned no key")
	}
	exp, _ := time.Parse(time.RFC3339, c.Expiration)
	if exp.IsZero() {
		exp = time.Now().Add(time.Hour)
	}
	return awsCreds{key: c.AccessKeyID, secret: c.SecretAccessKey, token: c.Token, expiry: exp}, nil
}

// Resolve reads AWSCURRENT and, when present, AWSPREVIOUS.
func (a *AWS) Resolve(ctx context.Context, ref Ref) (Secret, error) {
	if a.Region == "" {
		return Secret{}, fmt.Errorf("%w: AWS_REGION", ErrNotConfigured)
	}
	cur, curVer, err := a.getValue(ctx, ref, "AWSCURRENT")
	if err != nil {
		return Secret{}, err
	}
	s := Secret{Value: cur, Version: curVer}
	if prev, prevVer, err := a.getValue(ctx, ref, "AWSPREVIOUS"); err == nil && prevVer != curVer {
		s.Previous, s.PreviousVersion = prev, prevVer
	}
	return s, nil
}

func (a *AWS) getValue(ctx context.Context, ref Ref, stage string) (string, string, error) {
	body, _ := json.Marshal(map[string]string{"SecretId": ref.Path, "VersionStage": stage})
	raw, err := a.call(ctx, "secretsmanager.GetSecretValue", body)
	if err != nil {
		return "", "", err
	}
	var resp struct {
		SecretString string `json:"SecretString"`
		VersionID    string `json:"VersionId"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return "", "", fmt.Errorf("aws: decoding %s: %w", ref.Raw, err)
	}
	if ref.Key == "" {
		return resp.SecretString, resp.VersionID, nil
	}
	var data map[string]any
	if err := json.Unmarshal([]byte(resp.SecretString), &data); err != nil {
		return "", "", fmt.Errorf("aws: %s is not a JSON secret, so #%s names nothing", ref.Raw, ref.Key)
	}
	val, err := pick(data, ref.Key, ref.Raw)
	return val, resp.VersionID, err
}

// call signs and sends one JSON API request.
func (a *AWS) call(ctx context.Context, target string, body []byte) ([]byte, error) {
	if a.Endpoint != "" {
		if err := CheckArtioEndpoint("AWS_ENDPOINT_URL_SECRETS_MANAGER", a.Endpoint); err != nil {
			return nil, fmt.Errorf("aws: %w", err)
		}
	}
	creds, err := a.credentials(ctx)
	if err != nil {
		return nil, err
	}
	endpoint := a.Endpoint
	if endpoint == "" {
		endpoint = "https://secretsmanager." + a.Region + ".amazonaws.com"
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint+"/", bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/x-amz-json-1.1")
	req.Header.Set("X-Amz-Target", target)
	signV4(req, body, creds, a.Region, "secretsmanager", time.Now().UTC())

	resp, err := a.httpClient().Do(req)
	if err != nil {
		return nil, fmt.Errorf("aws: %w", err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode/100 != 2 {
		var e struct {
			Type    string `json:"__type"`
			Message string `json:"message"`
		}
		json.Unmarshal(raw, &e)
		if strings.Contains(e.Type, "ResourceNotFound") {
			return nil, fmt.Errorf("%w: %s", ErrNotFound, e.Message)
		}
		return nil, fmt.Errorf("aws: secrets manager answered %d %s: %s", resp.StatusCode, e.Type, e.Message)
	}
	return raw, nil
}

// signV4 adds an AWS Signature Version 4 authorization to req.
func signV4(req *http.Request, body []byte, c awsCreds, region, service string, now time.Time) {
	amzDate := now.Format("20060102T150405Z")
	date := now.Format("20060102")
	payloadHash := sha256hex(body)
	req.Header.Set("X-Amz-Date", amzDate)
	req.Header.Set("Host", req.URL.Host)
	if c.token != "" {
		req.Header.Set("X-Amz-Security-Token", c.token)
	}
	// Signed headers: every one of these that is present, lowercase and
	// sorted, which the fixed order below already is.
	var signed []string
	for _, h := range []string{"content-type", "host", "x-amz-date", "x-amz-security-token", "x-amz-target"} {
		if h == "host" || req.Header.Get(h) != "" {
			signed = append(signed, h)
		}
	}
	var canonHeaders strings.Builder
	for _, h := range signed {
		v := req.Header.Get(h)
		if h == "host" {
			v = req.URL.Host
		}
		canonHeaders.WriteString(h + ":" + strings.TrimSpace(v) + "\n")
	}
	signedHeaders := strings.Join(signed, ";")
	path := req.URL.EscapedPath()
	if path == "" {
		path = "/"
	}
	canonical := strings.Join([]string{
		req.Method, path, req.URL.RawQuery, canonHeaders.String(), signedHeaders, payloadHash,
	}, "\n")
	scope := date + "/" + region + "/" + service + "/aws4_request"
	toSign := strings.Join([]string{"AWS4-HMAC-SHA256", amzDate, scope, sha256hex([]byte(canonical))}, "\n")
	k := hmacSHA256([]byte("AWS4"+c.secret), date)
	k = hmacSHA256(k, region)
	k = hmacSHA256(k, service)
	k = hmacSHA256(k, "aws4_request")
	sig := hex.EncodeToString(hmacSHA256(k, toSign))
	req.Header.Set("Authorization", "AWS4-HMAC-SHA256 Credential="+c.key+"/"+scope+
		", SignedHeaders="+signedHeaders+", Signature="+sig)
}

func sha256hex(b []byte) string {
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}

func hmacSHA256(key []byte, msg string) []byte {
	m := hmac.New(sha256.New, key)
	m.Write([]byte(msg))
	return m.Sum(nil)
}
