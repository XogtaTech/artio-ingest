// Package tokclient talks to snook-custody's batch tokenize endpoint.
//
// It ships in the OSS core (§8.1) even though the vault it calls is the paid
// add-on: the client is how `vault-token` mode activates when a licensed
// endpoint is configured, and putting it behind the licence would mean the free
// binaries could not be the same binaries.
//
// Everything here is shaped by one rule from §4.1 — "vault unreachable, batch
// timeout, or partial-batch ambiguity ⇒ abort the run (fail closed)". A
// tokenization client that degrades gracefully is a client that writes card
// numbers to a lakehouse.
package tokclient

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

// Window is how many values go in one request. §4.1 suggests 10k.
const Window = 10_000

// MaxAttempts bounds retries. A retry is safe because the engine assigns a
// token once per value for life — asking twice returns the same token — but an
// unbounded retry loop is a run that never fails and never finishes.
const MaxAttempts = 3

// Client is a connection to one vault endpoint.
type Client struct {
	endpoint string
	path     string
	http     *http.Client
	auth     string
	batchSeq int64
}

// DefaultPath is the bulk endpoint §4.1 names.
//
// It is configurable because the two are not always the same door. tokenizesvc
// serves /v1/batch/tokenize, but the gateway — the mTLS front door, and the
// only thing a source system should be able to reach — proxies /v1/tokenize.
// Both take an array of values and return positional tokens; pointing at the
// wrong one is a 404, so it is a setting rather than a guess.
const DefaultPath = "/v1/batch/tokenize"

// Options configure a Client.
type Options struct {
	// Endpoint is the vault's base URL, e.g. https://vault.internal:8443.
	Endpoint string
	// Auth is an optional bearer credential. The design's identity model is
	// mTLS; this covers deployments that front the service differently, and is
	// never logged or recorded in a manifest.
	Auth string
	// Timeout bounds one request. A batch that hangs is a run that hangs.
	Timeout time.Duration
	// Path overrides the endpoint path. Empty means DefaultPath.
	Path string
	// HTTPClient overrides the transport, for tests and for mTLS.
	HTTPClient *http.Client
}

// New returns a client, or an error if there is no endpoint to talk to.
func New(o Options) (*Client, error) {
	ep := strings.TrimRight(strings.TrimSpace(o.Endpoint), "/")
	if ep == "" {
		return nil, fmt.Errorf("tokclient: no vault endpoint configured")
	}
	hc := o.HTTPClient
	if hc == nil {
		timeout := o.Timeout
		if timeout == 0 {
			timeout = 60 * time.Second
		}
		hc = &http.Client{Timeout: timeout}
	}
	path := strings.TrimSpace(o.Path)
	if path == "" {
		path = DefaultPath
	}
	if !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	return &Client{endpoint: ep, path: path, http: hc,
		auth: strings.TrimSpace(o.Auth)}, nil
}

// batchRequest is both endpoints' body. batch_id is omitted when empty because
// the two do not accept the same fields: /v1/batch/tokenize takes an id, and
// /v1/tokenize refuses unknown fields outright — so sending one to the other
// returns a 400 that reads as malformed data when it is really a wrong door.
type batchRequest struct {
	PANs    []string `json:"pans"`
	BatchID int64    `json:"batch_id,omitempty"`
}

type batchResponse struct {
	Tokens []string `json:"tokens"`
}

// Tokenize returns a token for every value, in the order given.
//
// Values are deduplicated before they go out and mapped back afterwards. The
// engine deduplicates too, but a column of a million rows over a few thousand
// distinct cards should not put a million values on the wire — and the vault
// returns the same token for the same value either way, which is what makes
// the mapping safe.
func (c *Client) Tokenize(ctx context.Context, values []string) ([]string, error) {
	if len(values) == 0 {
		return nil, nil
	}
	// Distinct values, first-seen order, so a request is reproducible.
	index := make(map[string]int, len(values))
	var distinct []string
	for _, v := range values {
		if _, seen := index[v]; !seen {
			index[v] = len(distinct)
			distinct = append(distinct, v)
		}
	}

	tokens := make([]string, len(distinct))
	for start := 0; start < len(distinct); start += Window {
		end := start + Window
		if end > len(distinct) {
			end = len(distinct)
		}
		c.batchSeq++
		id := int64(0)
		if c.path == DefaultPath {
			id = c.batchSeq
		}
		got, err := c.batch(ctx, distinct[start:end], id)
		if err != nil {
			return nil, err
		}
		if len(got) != end-start {
			// Partial-batch ambiguity: §4.1 names this exactly, because a short
			// response cannot be aligned with its request and guessing which
			// value got which token would assign the wrong card the wrong token
			// for life.
			return nil, fmt.Errorf(
				"tokclient: vault returned %d tokens for %d values; positional "+
					"alignment is lost and the run cannot continue safely",
				len(got), end-start)
		}
		copy(tokens[start:end], got)
	}

	out := make([]string, len(values))
	for i, v := range values {
		out[i] = tokens[index[v]]
	}
	return out, nil
}

func (c *Client) batch(ctx context.Context, values []string, id int64) ([]string, error) {
	body, err := json.Marshal(batchRequest{PANs: values, BatchID: id})
	if err != nil {
		return nil, err
	}
	var lastErr error
	for attempt := 1; attempt <= MaxAttempts; attempt++ {
		tokens, retryable, err := c.post(ctx, body)
		if err == nil {
			return tokens, nil
		}
		lastErr = err
		if !retryable {
			return nil, err
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(time.Duration(attempt) * 250 * time.Millisecond):
		}
	}
	return nil, fmt.Errorf("tokclient: %d attempts: %w", MaxAttempts, lastErr)
}

// post returns (tokens, retryable, error).
func (c *Client) post(ctx context.Context, body []byte) ([]string, bool, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost,
		c.endpoint+c.path, bytes.NewReader(body))
	if err != nil {
		return nil, false, err
	}
	req.Header.Set("content-type", "application/json")
	if c.auth != "" {
		req.Header.Set("authorization", "Bearer "+c.auth)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		// Unreachable is retryable, then fatal. Never a reason to continue.
		return nil, true, fmt.Errorf("tokclient: vault unreachable: %w", err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<22))

	switch {
	case resp.StatusCode == http.StatusOK:
	case resp.StatusCode == http.StatusServiceUnavailable:
		// The engine suspends assignment when no standby is confirmed — a
		// durability guarantee, not a transient blip. Retrying briefly is
		// reasonable; carrying on without a token is not.
		return nil, true, fmt.Errorf(
			"tokclient: vault refused assignment (503): %s", trim(raw))
	case resp.StatusCode >= 500:
		return nil, true, fmt.Errorf("tokclient: vault error %d: %s",
			resp.StatusCode, trim(raw))
	case resp.StatusCode == http.StatusNotFound:
		return nil, false, fmt.Errorf(
			"tokclient: %s%s is not served (404). tokenizesvc exposes %s; the "+
				"gateway proxies /v1/tokenize — set the path to whichever this "+
				"endpoint is", c.endpoint, c.path, DefaultPath)
	case resp.StatusCode == http.StatusBadRequest:
		// The vault validates that every value is PAN-shaped. Say so, because
		// the response deliberately reports a position and not the content.
		return nil, false, fmt.Errorf(
			"tokclient: vault rejected the batch (400): %s. vault-token is for "+
				"card numbers — 13 to 19 digits, no separators. A column that "+
				"holds anything else wants fpe or none", trim(raw))
	default:
		return nil, false, fmt.Errorf("tokclient: vault error %d: %s",
			resp.StatusCode, trim(raw))
	}

	var out batchResponse
	if err := json.Unmarshal(raw, &out); err != nil {
		return nil, false, fmt.Errorf("tokclient: unreadable vault response: %w", err)
	}
	return out.Tokens, false, nil
}

func trim(b []byte) string {
	s := strings.TrimSpace(string(b))
	if len(s) > 200 {
		return s[:200] + "…"
	}
	return s
}
