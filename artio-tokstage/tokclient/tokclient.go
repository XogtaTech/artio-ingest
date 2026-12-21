// Package tokclient talks to artio-custody's batch tokenize endpoint.
//
// It ships in every build even though the vault it calls is a separate
// product (§8.1): the client is how `vault-token` mode activates when a Custody
// endpoint is configured, and leaving it out would mean the builds without
// Custody could not be the same binaries.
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
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"
)

// Window is the most values that go in one request. §4.1 suggests 10k.
const Window = 10_000

// MinPerRequest is the least work worth its own round trip. A request costs
// something fixed — a connection, a body, a response — and below this the trip
// costs more than the tokens it fetches.
const MinPerRequest = 1024

// DefaultConcurrency is how many requests are in flight at once.
//
// Two rather than more: this runs on the source system, and the vault is a shared service
// that other callers are also using. It is a default to raise deliberately, not
// a number to maximise.
const DefaultConcurrency = 2

// MaxAttempts bounds retries. Retrying is safe — the engine assigns a token
// once per value for life — but an unbounded loop never fails and never
// finishes. Six, because the engine takes 7.3s to restart and the stage fails
// closed. See docs/design-decisions.md.
const MaxAttempts = 6

// RetryBase and RetryMax bound the wait between attempts. Six attempts have
// five waits between them, doubling from 500ms and capped at 8s: 0.5+1+2+4+8,
// 15.5s of waiting in all. There is no wait after the last attempt.
const (
	RetryBase = 500 * time.Millisecond
	RetryMax  = 8 * time.Second
)

// MaxElapsed bounds the whole of a batch: every attempt, every wait, together.
//
// The waits alone were taken for the patience, and they are not it. A vault
// that is gone refuses the connection and each attempt fails at once, so six
// attempts cost the 15.5s of backoff and the reasoning held. A vault that is
// *hung* — listening, accepting, not answering — is the commoner failure of an
// overloaded service, and there each attempt costs the full request timeout.
// Six of those is six minutes, not the "inside a minute" this file claimed,
// and for that whole time the stage holds a run that has already decided to
// fail.
//
// So the budget is stated once and enforced once. Ninety seconds is three
// restarts of an engine that takes 7.3s to come back, and a bound that holds
// whether the failure is fast or slow.
const MaxElapsed = 90 * time.Second

// Stats is what the vault reported doing, accumulated over a run.
//
// Assigned and Resolved are the two halves that matter: assignment mints a new
// surrogate and writes it, resolution reads one that already existed, and they
// differ by more than an order of magnitude. A manifest that collapses them
// says nothing useful about what a load actually cost.
//
// Reported records whether the endpoint returned this accounting at all. The
// gateway's interactive route does not, deliberately, so the alternative to
// this flag is a manifest confidently stating that nothing was minted.
type Stats struct {
	Requests   int64
	Rows       int64
	UniquePANs int64
	Assigned   int64
	Resolved   int64
	Reported   bool
}

// Client is a connection to one vault endpoint. Safe for concurrent use.
type Client struct {
	endpoint    string
	path        string
	http        *http.Client
	auth        string
	concurrency int
	window      int
	// minPerRequest is the floor on a divided part. Zero means MinPerRequest.
	minPerRequest int
	// sem bounds requests in flight across the client, not per call.
	sem chan struct{}
	// Fields rather than the constants, so a test can walk the ladder fast.
	retryBase, retryMax time.Duration
	// after is the wait between attempts; nil means time.After. A test
	// replaces it to count the waits without taking them.
	after func(time.Duration) <-chan time.Time
	// maxElapsed bounds a whole batch. Zero means MaxElapsed.
	maxElapsed time.Duration

	mu       sync.Mutex
	batchSeq int64
	stats    Stats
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
	// MaxElapsed bounds a whole batch — every attempt and every wait. Zero
	// means the package's MaxElapsed, which is what the reasoning there is
	// written against; a caller with its own deadline needs neither.
	MaxElapsed time.Duration
	// Path overrides the endpoint path. Empty means DefaultPath.
	Path string
	// Concurrency is how many requests may be in flight at once. Zero means
	// DefaultConcurrency.
	Concurrency int

	// MinPerRequest is the least work a divided part may carry. Zero means
	// MinPerRequest.
	//
	// It is the real ceiling on concurrency, and it was a constant until a
	// 100M-row load made that visible: plan() will not create more parts than
	// n/MinPerRequest, so a reader handing over 8192 values could never have
	// more than eight requests in flight however high Concurrency was set,
	// and the vaults sat at 5-9% CPU while the client waited. A caller that
	// knows its vault is dedicated and near can afford smaller parts; the
	// default stays where it was for one that does not.
	MinPerRequest int
	// Window overrides the values carried by one request; zero means Window.
	// One request is one transaction, so this sets how often the vault's
	// primary waits for its standby.
	Window int
	// HTTPClient overrides the transport, for tests and for mTLS.
	HTTPClient *http.Client
}

var errRedirect = errors.New("tokclient: vault redirects are not permitted")

// New returns a client, or an error if there is no endpoint to talk to.
func New(o Options) (*Client, error) {
	ep := strings.TrimRight(strings.TrimSpace(o.Endpoint), "/")
	if ep == "" {
		return nil, fmt.Errorf("tokclient: no vault endpoint configured")
	}
	// Values to tokenize and the bearer go over this link: https, or plain
	// http to loopback only under ARTIO_ALLOW_LOOPBACK_HTTP=1 (endpoint.go).
	// Checked here, not only by the programs that call New, so no caller can
	// build a client that sends them in clear.
	if err := CheckArtioEndpoint("tokclient endpoint", ep); err != nil {
		return nil, fmt.Errorf("tokclient: %w", err)
	}
	hc := o.HTTPClient
	if hc == nil {
		timeout := o.Timeout
		if timeout == 0 {
			timeout = 60 * time.Second
		}
		// The default transport keeps two idle connections per host, which
		// would have concurrent requests reconnecting instead of running.
		// The proxy rule is proxy.go's.
		tr, err := ProxyTransport()
		if err != nil {
			return nil, fmt.Errorf("tokclient: %w", err)
		}
		conc := o.Concurrency
		if conc <= 0 {
			conc = DefaultConcurrency
		}
		tr.MaxIdleConnsPerHost = conc
		hc = &http.Client{Timeout: timeout, Transport: tr}
	}
	// A redirect is not permission to export PANs or authentication headers
	// to another endpoint. Preserve custom/mTLS transports, not redirect policy.
	privateClient := *hc
	privateClient.CheckRedirect = func(*http.Request, []*http.Request) error { return errRedirect }
	hc = &privateClient
	path := strings.TrimSpace(o.Path)
	if path == "" {
		path = DefaultPath
	}
	if !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	conc := o.Concurrency
	if conc <= 0 {
		conc = DefaultConcurrency
	}
	win := o.Window
	if win <= 0 {
		win = Window
	}
	minPer := o.MinPerRequest
	if minPer <= 0 {
		minPer = MinPerRequest
	}
	return &Client{endpoint: ep, path: path, http: hc,
		auth: strings.TrimSpace(o.Auth), concurrency: conc, window: win,
		minPerRequest: minPer,
		sem:           make(chan struct{}, conc),
		maxElapsed:    o.MaxElapsed,
		retryBase:     RetryBase, retryMax: RetryMax}, nil
}

// Stats returns what the vault reported over this client's lifetime.
func (c *Client) Stats() Stats {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.stats
}

// VaultCounts is the run manifest's view of the same thing, in the shape
// tokstage asks for so that package can stay free of this one. reported is
// false when the endpoint returned no accounting, which the manifest must show
// as unknown rather than as zero.
func (c *Client) VaultCounts() (minted, lookedUp int64, reported bool) {
	s := c.Stats()
	return s.Assigned, s.Resolved, s.Reported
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
	Stats  *struct {
		Rows       int `json:"rows"`
		UniquePANs int `json:"unique_pans"`
		Assigned   int `json:"assigned"`
		Resolved   int `json:"resolved"`
	} `json:"stats"`
}

// plan divides n distinct values into the requests that will carry them.
//
// Two rules, in order. No request may exceed Window, which is the endpoint's
// contract. Then, if that leaves fewer requests than we are allowed to have in
// flight, divide further — but only while each part still holds MinPerRequest,
// because past that the round trip costs more than the work it carries.
//
// The second rule is what makes concurrency reach the callers that need it.
// A reader handing over 8192 rows at a time is one window and would otherwise
// never use more than a single connection, however much concurrency was
// configured.
func (c *Client) plan(n int) []int {
	if n <= 0 {
		return nil
	}
	window := c.window
	if window <= 0 {
		window = Window
	}
	parts := (n + window - 1) / window
	limit := c.concurrencyLimit()
	if parts < limit {
		minPer := c.minPerRequest
		if minPer <= 0 {
			minPer = MinPerRequest
		}
		if want := n / minPer; want > parts {
			parts = want
		}
		if parts > limit {
			parts = limit
		}
	}
	if parts < 1 {
		parts = 1
	}
	// Boundaries, front-loaded so the last part is never the largest.
	size := (n + parts - 1) / parts
	var bounds []int
	for start := 0; start < n; start += size {
		bounds = append(bounds, start)
	}
	return append(bounds, n)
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
	bounds := c.plan(len(distinct))
	parts := len(bounds) - 1

	// Batch ids are taken up front so they stay dense and reproducible however
	// the requests interleave, and under a lock because one stage is shared by
	// every partition of a parallel extract.
	c.mu.Lock()
	first := c.batchSeq + 1
	c.batchSeq += int64(parts)
	c.mu.Unlock()

	errs := make([]error, parts)
	var wg sync.WaitGroup
	// Cancel the rest as soon as one request fails: the run is over either way,
	// and every request still in flight is minting tokens for a file that will
	// not be written.
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()

	// Client-wide, not per call: parallel decode calls this concurrently, and a
	// gate per call meant eight workers put 32 requests on a vault told four.
	sem := c.sem
	if sem == nil {
		// A Client assembled without New — only tests do this. Falling back
		// keeps them working; a nil channel would block forever.
		sem = make(chan struct{}, c.concurrencyLimit())
	}
	for p := 0; p < parts; p++ {
		start, end := bounds[p], bounds[p+1]
		id := int64(0)
		if c.path == DefaultPath {
			id = first + int64(p)
		}
		wg.Add(1)
		go func(p, start, end int, id int64) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			if ctx.Err() != nil {
				errs[p] = ctx.Err()
				return
			}
			got, err := c.batch(ctx, distinct[start:end], id)
			if err != nil {
				errs[p] = err
				cancel()
				return
			}
			if len(got) != end-start {
				// Partial-batch ambiguity: §4.1 names this exactly, because a
				// short response cannot be aligned with its request and guessing
				// which value got which token would assign the wrong card the
				// wrong token for life.
				errs[p] = fmt.Errorf(
					"tokclient: vault returned %d tokens for %d values; positional "+
						"alignment is lost and the run cannot continue safely",
					len(got), end-start)
				cancel()
				return
			}
			copy(tokens[start:end], got)
		}(p, start, end, id)
	}
	wg.Wait()

	// The first request's error, not the first to arrive, so the same bad batch
	// reports itself the same way run to run.
	//
	// A cancellation is what the *other* requests saw when one of them failed,
	// not the reason any of this happened, so it only stands if nothing else
	// went wrong — otherwise a rejected card number surfaces to the operator as
	// "context canceled" and the message naming the actual problem is thrown
	// away in favour of the one describing the cleanup.
	var cancelled error
	for _, err := range errs {
		if err == nil {
			continue
		}
		if errors.Is(err, context.Canceled) {
			if cancelled == nil {
				cancelled = err
			}
			continue
		}
		return nil, err
	}
	if cancelled != nil {
		return nil, cancelled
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
	wait, ceiling := c.retryBase, c.retryMax
	if wait <= 0 {
		wait, ceiling = RetryBase, RetryMax
	}
	// The budget covers the attempts as well as the waits, so a hung vault
	// costs what this file says it costs. The caller's own deadline still
	// wins where it is shorter — this bounds the case where there is none.
	elapsed := c.maxElapsed
	if elapsed <= 0 {
		elapsed = MaxElapsed
	}
	ctx, cancel := context.WithTimeout(ctx, elapsed)
	defer cancel()

	for attempt := 1; attempt <= MaxAttempts; attempt++ {
		tokens, retryable, err := c.post(ctx, body)
		if err == nil {
			return tokens, nil
		}
		lastErr = err
		if !retryable {
			return nil, err
		}
		if attempt == MaxAttempts {
			// Nothing follows the last attempt, so there is nothing to wait
			// for: waiting here only delays the failure.
			break
		}
		after := c.after
		if after == nil {
			after = time.After
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-after(wait):
		}
		if wait *= 2; wait > ceiling {
			wait = ceiling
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
		if errors.Is(err, errRedirect) {
			return nil, false, errRedirect
		}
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
		return nil, true, fmt.Errorf("tokclient: vault refused assignment (503)")
	case resp.StatusCode >= 500:
		return nil, true, fmt.Errorf("tokclient: vault error %d", resp.StatusCode)
	case resp.StatusCode == http.StatusNotFound:
		return nil, false, fmt.Errorf(
			"tokclient: %s%s is not served (404). tokenizesvc exposes %s; the "+
				"gateway proxies /v1/tokenize — set the path to whichever this "+
				"endpoint is", c.endpoint, c.path, DefaultPath)
	case resp.StatusCode == http.StatusBadRequest:
		// A 400 is not always about the values: a plain-http request to an
		// https listener ("Client sent an HTTP request to an HTTPS server")
		// or a body the server cannot read is one too. So the server's own
		// reason is reported, bounded and with anything that could be a
		// value masked (rejectionReason), and the card-number guidance is
		// added only when that reason says a PAN was malformed.
		reason := rejectionReason(raw, body, c.auth)
		if strings.Contains(strings.ToLower(reason), "malformed pan") {
			return nil, false, fmt.Errorf(
				"tokclient: vault rejected the batch (400: %s). vault-token is for "+
					"card numbers — 13 to 19 digits, no separators. A column that "+
					"holds anything else wants fpe or none", reason)
		}
		return nil, false, fmt.Errorf("tokclient: vault rejected the request (400: %s)", reason)
	default:
		return nil, false, fmt.Errorf("tokclient: vault error %d", resp.StatusCode)
	}

	var out batchResponse
	if err := json.Unmarshal(raw, &out); err != nil {
		return nil, false, fmt.Errorf("tokclient: unreadable vault response: %w", err)
	}

	c.mu.Lock()
	c.stats.Requests++
	if s := out.Stats; s != nil {
		c.stats.Reported = true
		c.stats.Rows += int64(s.Rows)
		c.stats.UniquePANs += int64(s.UniquePANs)
		c.stats.Assigned += int64(s.Assigned)
		c.stats.Resolved += int64(s.Resolved)
	}
	c.mu.Unlock()

	return out.Tokens, false, nil
}

// concurrencyLimit is the one number that governs how many requests overlap.
//
// The semaphore is authoritative wherever it exists, because it is the thing
// that actually gates them; the field is only for a Client assembled without
// New. They used to be read independently, so a caller that changed one got a
// plan for four requests and a gate that admitted two — which does not fail,
// it just quietly runs at half the configured rate.
func (c *Client) concurrencyLimit() int {
	if c.sem != nil {
		return cap(c.sem)
	}
	return c.concurrency
}

// rejectionReason is what a 4xx body says, safe to print: the "error" field
// when the body is the vault's JSON, otherwise the text; at most 200
// characters, control characters dropped. Only plain words survive: a word
// with four or more digits, with a joining character inside it (- _ / + . @
// as tokens, keys and hostnames have), longer than 20 characters, or found
// in the request or the bearer (a value or credential echoed back by a
// backend or a proxy) becomes "<redacted>". Never a value.
func rejectionReason(raw, request []byte, bearer string) string {
	text := strings.TrimSpace(string(raw))
	var e struct {
		Error string `json:"error"`
	}
	if json.Unmarshal(raw, &e) == nil && e.Error != "" {
		text = e.Error
	}
	text = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return ' '
		}
		return r
	}, text)
	isSep := func(r rune) bool {
		return r == ' ' || strings.ContainsRune("\"'`,;:{}[]()<>=", r)
	}
	var b strings.Builder
	word := []rune{}
	flush := func() {
		if len(word) == 0 {
			return
		}
		w := string(word)
		end := ""
		for strings.HasSuffix(w, ".") || strings.HasSuffix(w, "!") || strings.HasSuffix(w, "?") {
			end = w[len(w)-1:] + end
			w = w[:len(w)-1]
		}
		digits := 0
		for _, r := range w {
			if r >= '0' && r <= '9' {
				digits++
			}
		}
		if digits >= 4 || strings.ContainsAny(w, "-_/+.@") || len([]rune(w)) > 20 ||
			(len(w) >= 4 && (bytes.Contains(request, []byte(w)) || (bearer != "" && strings.Contains(bearer, w)))) {
			w = "<redacted>"
		}
		b.WriteString(w + end)
		word = word[:0]
	}
	for _, r := range text {
		if isSep(r) {
			flush()
			b.WriteRune(r)
			continue
		}
		word = append(word, r)
	}
	flush()
	out := strings.Join(strings.Fields(b.String()), " ")
	if out == "" {
		return "no reason given"
	}
	if r := []rune(out); len(r) > 200 {
		out = string(r[:200]) + "..."
	}
	return out
}
