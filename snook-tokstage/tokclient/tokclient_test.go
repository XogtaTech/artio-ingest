package tokclient

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

type recorder struct {
	requests [][]string
	batchIDs []int64
	status   int
	body     string
	failures int // fail this many times before succeeding
}

func serve(t *testing.T, r *recorder) *Client {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		var in batchRequest
		if err := json.NewDecoder(req.Body).Decode(&in); err != nil {
			w.WriteHeader(400)
			return
		}
		r.requests = append(r.requests, in.PANs)
		r.batchIDs = append(r.batchIDs, in.BatchID)

		if r.failures > 0 {
			r.failures--
			w.WriteHeader(503)
			_, _ = w.Write([]byte(`{"error":"no confirmed standby"}`))
			return
		}
		if r.status != 0 && r.status != 200 {
			w.WriteHeader(r.status)
			_, _ = w.Write([]byte(r.body))
			return
		}
		tokens := make([]string, len(in.PANs))
		for i, p := range in.PANs {
			tokens[i] = "tok" + p[len(p)-4:]
		}
		_ = json.NewEncoder(w).Encode(batchResponse{Tokens: tokens})
	}))
	t.Cleanup(srv.Close)
	c, err := New(Options{Endpoint: srv.URL})
	if err != nil {
		t.Fatal(err)
	}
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
	if len(r.requests) != 2 {
		t.Fatalf("%d requests for %d values, want 2 windows", len(r.requests), len(values))
	}
	if r.batchIDs[0] == r.batchIDs[1] {
		t.Errorf("windows shared a batch id: %v", r.batchIDs)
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
