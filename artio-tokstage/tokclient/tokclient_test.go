package tokclient

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

type recorder struct {
	mu       sync.Mutex
	requests [][]string
	batchIDs []int64
	inFlight int
	maxSeen  int
	status   int
	body     string
	failures int    // fail this many times before succeeding
	stats    bool   // report engine accounting, as the bulk endpoint does
	hold     func() // called while holding a request open, to observe overlap
}

func serve(t *testing.T, r *recorder) *Client {
	t.Helper()
	return serveConc(t, r, 0)
}

// serveConc is serve with an explicit concurrency. Explicit because the gate
// is sized when the client is built: setting the field afterwards changes the
// plan and not the semaphore.
func serveConc(t *testing.T, r *recorder, conc int) *Client {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		var in batchRequest
		if err := json.NewDecoder(req.Body).Decode(&in); err != nil {
			w.WriteHeader(400)
			return
		}
		r.mu.Lock()
		r.requests = append(r.requests, in.PANs)
		r.batchIDs = append(r.batchIDs, in.BatchID)
		r.inFlight++
		if r.inFlight > r.maxSeen {
			r.maxSeen = r.inFlight
		}
		hold := r.hold
		r.mu.Unlock()
		if hold != nil {
			hold()
		}
		defer func() {
			r.mu.Lock()
			r.inFlight--
			r.mu.Unlock()
		}()

		r.mu.Lock()
		if r.failures > 0 {
			r.failures--
			r.mu.Unlock()
			w.WriteHeader(503)
			_, _ = w.Write([]byte(`{"error":"no confirmed standby"}`))
			return
		}
		r.mu.Unlock()
		if r.status != 0 && r.status != 200 {
			w.WriteHeader(r.status)
			// nosemgrep: go.lang.security.audit.xss.no-direct-write-to-responsewriter.no-direct-write-to-responsewriter -- test-only: fake vault handler in tokclient_test.go writes r.body, a JSON literal each test case sets, never request data
			_, _ = w.Write([]byte(r.body))
			return
		}
		tokens := make([]string, len(in.PANs))
		for i, p := range in.PANs {
			tokens[i] = "tok" + p[len(p)-4:]
		}
		resp := batchResponse{Tokens: tokens}
		if r.stats {
			// Half new, half already held, so the two are told apart.
			assigned := len(in.PANs) / 2
			resp.Stats = &struct {
				Rows       int `json:"rows"`
				UniquePANs int `json:"unique_pans"`
				Assigned   int `json:"assigned"`
				Resolved   int `json:"resolved"`
			}{Rows: len(in.PANs), UniquePANs: len(in.PANs),
				Assigned: assigned, Resolved: len(in.PANs) - assigned}
		}
		_ = json.NewEncoder(w).Encode(resp)
	}))
	t.Cleanup(srv.Close)
	c, err := New(Options{Endpoint: srv.URL, Concurrency: conc})
	if err != nil {
		t.Fatal(err)
	}
	// The shipped ladder waits 15.5 seconds before giving up, which is the
	// whole point of it: an engine restart takes eight. A test that walks
	// the ladder should still finish in milliseconds, so the waits are the only
	// thing shortened here — the number of attempts is not.
	c.retryBase, c.retryMax = time.Millisecond, 2*time.Millisecond
	return c
}

func TestTokensComeBackInRequestOrder(t *testing.T) {
	r := &recorder{}
	c := serve(t, r)
	got, err := c.Tokenize(context.Background(),
		[]string{"4111111111111111", "5555555555554444", "4111111111111111"})
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"tok1111", "tok4444", "tok1111"}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("position %d = %q, want %q (whole: %v)", i, got[i], want[i], got)
		}
	}
}

// Deduplication is the client's job: a column of a million rows over a few
// thousand distinct cards should not put a million values on the wire.
func TestRepeatsAreSentOnce(t *testing.T) {
	r := &recorder{}
	c := serve(t, r)
	if _, err := c.Tokenize(context.Background(), []string{
		"4111111111111111", "4111111111111111", "4111111111111111",
		"5555555555554444"}); err != nil {
		t.Fatal(err)
	}
	if len(r.requests) != 1 {
		t.Fatalf("made %d requests, want 1", len(r.requests))
	}
	if len(r.requests[0]) != 2 {
		t.Fatalf("sent %d values, want the 2 distinct ones", len(r.requests[0]))
	}
}

// A 503 means assignment is suspended because no standby is confirmed — a
// durability guarantee. Worth retrying briefly; never worth continuing without.
func TestASuspendedVaultIsRetriedThenFails(t *testing.T) {
	r := &recorder{failures: 1}
	c := serve(t, r)
	got, err := c.Tokenize(context.Background(), []string{"4111111111111111"})
	if err != nil {
		t.Fatalf("one 503 should be retried: %v", err)
	}
	if got[0] != "tok1111" {
		t.Fatalf("got %v", got)
	}

	r2 := &recorder{failures: MaxAttempts + 1}
	c2 := serve(t, r2)
	if _, err := c2.Tokenize(context.Background(), []string{"4111111111111111"}); err == nil {
		t.Fatal("a vault that never recovers was survived")
	}
}

// Six attempts have five gaps between them. The loop used to wait once more
// after the sixth had failed, which delayed the failure by the longest step
// of the ladder (8s as shipped) and bought nothing.
func TestNoWaitAfterTheLastAttempt(t *testing.T) {
	r := &recorder{failures: MaxAttempts + 1}
	c := serve(t, r)
	var waits []time.Duration
	c.after = func(d time.Duration) <-chan time.Time {
		waits = append(waits, d)
		ch := make(chan time.Time, 1)
		ch <- time.Time{}
		return ch
	}
	c.retryBase, c.retryMax = RetryBase, RetryMax
	if _, err := c.Tokenize(context.Background(), []string{"4111111111111111"}); err == nil {
		t.Fatal("a vault that never recovers was survived")
	}
	r.mu.Lock()
	attempts := len(r.requests)
	r.mu.Unlock()
	if attempts != MaxAttempts {
		t.Fatalf("%d attempts, want %d", attempts, MaxAttempts)
	}
	if len(waits) != MaxAttempts-1 {
		t.Fatalf("%d waits for %d attempts (%v); want %d, none after the last",
			len(waits), attempts, waits, MaxAttempts-1)
	}
	var total time.Duration
	for _, w := range waits {
		total += w
	}
	if total != 15500*time.Millisecond {
		t.Fatalf("the shipped ladder waits %v in all; the comments say 15.5s", total)
	}
}

// The vault validates PAN shape and reports a position, not the content. The
// client has to explain what that means without echoing a card number.
func TestARejectedBatchExplainsItselfWithoutEchoingData(t *testing.T) {
	r := &recorder{status: 400, body: `{"error":"malformed PAN at index 2"}`}
	c := serve(t, r)
	_, err := c.Tokenize(context.Background(), []string{"not-a-card"})
	if err == nil {
		t.Fatal("a malformed batch was accepted")
	}
	msg := err.Error()
	if !strings.Contains(msg, "card numbers") || !strings.Contains(msg, "fpe") {
		t.Errorf("error should say what vault-token is for: %v", err)
	}
	if strings.Contains(msg, "not-a-card") {
		t.Errorf("the error echoed the value: %v", err)
	}
}

// A 400 is the caller's fault and will not fix itself; retrying is noise.
func TestAClientErrorIsNotRetried(t *testing.T) {
	r := &recorder{status: 400, body: `{"error":"malformed PAN at index 0"}`}
	c := serve(t, r)
	_, _ = c.Tokenize(context.Background(), []string{"nope"})
	if len(r.requests) != 1 {
		t.Fatalf("retried a 400 %d times", len(r.requests))
	}
}

func TestBatchIDsAreDistinctPerWindow(t *testing.T) {
	r := &recorder{}
	c := serve(t, r)
	values := make([]string, Window+5)
	for i := range values {
		// Distinct so nothing is deduplicated away.
		values[i] = "4111111111" + pad(i)
	}
	if _, err := c.Tokenize(context.Background(), values); err != nil {
		t.Fatal(err)
	}
	// The split is planned rather than fixed, so what matters is not how many
	// requests there were but that each is inside the endpoint's contract, that
	// every value was carried exactly once, and that no two requests claimed the
	// same batch id.
	seen := map[string]int{}
	for _, req := range r.requests {
		if len(req) > Window {
			t.Errorf("a request carried %d values, over the %d ceiling",
				len(req), Window)
		}
		for _, v := range req {
			seen[v]++
		}
	}
	if len(seen) != len(values) {
		t.Errorf("%d distinct values reached the vault, sent %d", len(seen), len(values))
	}
	for v, n := range seen {
		if n != 1 {
			t.Errorf("value %s was sent %d times", v, n)
			break
		}
	}
	ids := map[int64]bool{}
	for _, id := range r.batchIDs {
		if ids[id] {
			t.Errorf("two requests shared batch id %d: %v", id, r.batchIDs)
			break
		}
		ids[id] = true
	}
}

func TestNoEndpointIsRefused(t *testing.T) {
	if _, err := New(Options{Endpoint: "  "}); err == nil {
		t.Fatal("a client with nowhere to talk to was created")
	}
}

func pad(i int) string {
	s := "000000"
	d := []byte(s)
	for k := len(d) - 1; k >= 0 && i > 0; k-- {
		d[k] = byte('0' + i%10)
		i /= 10
	}
	return string(d)
}

// A 400 that is not about the values (here, a plain-http request to an https
// listener) reports the server's reason and does not send the operator to
// look at card numbers.
func TestANonFormat400ReportsTheServersReason(t *testing.T) {
	r := &recorder{status: 400, body: "Client sent an HTTP request to an HTTPS server.\n"}
	c := serve(t, r)
	_, err := c.Tokenize(context.Background(), []string{"4111111111111111"})
	if err == nil {
		t.Fatal("a rejected request was accepted")
	}
	msg := err.Error()
	if !strings.Contains(msg, "Client sent an HTTP request to an HTTPS server") || !strings.Contains(msg, "400") {
		t.Fatalf("error should carry the server's reason: %v", err)
	}
	if strings.Contains(msg, "card numbers") {
		t.Fatalf("a transport 400 was blamed on the values: %v", err)
	}
}

// A body that echoes the values back never reaches the error.
func TestA400BodyEchoingValuesIsMasked(t *testing.T) {
	r := &recorder{status: 400, body: `{"error":"malformed PAN 4111111111111111 near secret-value-x at index 2"}`}
	c := serve(t, r)
	_, err := c.Tokenize(context.Background(), []string{"4111111111111111", "secret-value-x"})
	if err == nil {
		t.Fatal("a malformed batch was accepted")
	}
	msg := err.Error()
	if strings.Contains(msg, "4111") || strings.Contains(msg, "secret-value-x") {
		t.Fatalf("the error echoed a value: %v", err)
	}
	if !strings.Contains(msg, "malformed PAN") || !strings.Contains(msg, "card numbers") {
		t.Fatalf("a format 400 should keep its guidance: %v", err)
	}
}
