package tokclient

import (
	"context"
	"strings"
	"sync"
	"testing"
	"time"
)

func values(n int) []string {
	out := make([]string, n)
	for i := range out {
		out[i] = "4111111111" + pad(i)
	}
	return out
}

// Concurrency has to be observable, not merely configured. Holding every
// request open until a fixed number are in flight would deadlock if the client
// were still sending them one at a time.
func TestRequestsRunConcurrently(t *testing.T) {
	r := &recorder{}
	var wg sync.WaitGroup
	wg.Add(4)
	r.hold = func() {
		wg.Done()
		wg.Wait() // returns only once four requests are in flight together
	}
	c := serve(t, r)
	c.concurrency = 4

	done := make(chan error, 1)
	go func() {
		_, err := c.Tokenize(context.Background(), values(8192))
		done <- err
	}()

	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("requests did not overlap: the client is still sending them in series")
	}
	if r.maxSeen < 4 {
		t.Errorf("at most %d requests were ever in flight, want 4", r.maxSeen)
	}
}

// A batch that fits in one window used to mean one request whatever the
// concurrency, which is exactly the case that matters: readers hand over a few
// thousand rows at a time, well under the window.
func TestASingleWindowIsStillDivided(t *testing.T) {
	c := &Client{concurrency: 4}
	bounds := c.plan(8192)
	if got := len(bounds) - 1; got != 4 {
		t.Fatalf("8192 values planned as %d requests, want 4", got)
	}
	// ...but not past the point where a request stops being worth its trip.
	if got := len(c.plan(2000)) - 1; got != 1 {
		t.Errorf("2000 values planned as %d requests; below %d each it is not "+
			"worth another round trip", got, MinPerRequest)
	}
	if got := len(c.plan(1)) - 1; got != 1 {
		t.Errorf("one value planned as %d requests", got)
	}
}

// The window is the endpoint's contract and concurrency must not breach it.
func TestPlanNeverExceedsTheWindow(t *testing.T) {
	for _, conc := range []int{1, 4, 16} {
		c := &Client{concurrency: conc}
		for _, n := range []int{1, 1023, 1024, 9999, 10_000, 10_001, 250_000} {
			bounds := c.plan(n)
			total := 0
			for i := 0; i < len(bounds)-1; i++ {
				size := bounds[i+1] - bounds[i]
				if size > Window {
					t.Fatalf("conc=%d n=%d: a request carried %d, over %d",
						conc, n, size, Window)
				}
				if size <= 0 {
					t.Fatalf("conc=%d n=%d: an empty request was planned", conc, n)
				}
				total += size
			}
			if total != n {
				t.Fatalf("conc=%d n=%d: requests carried %d values", conc, n, total)
			}
		}
	}
}

// The manifest's mint and lookup counts come from here, so they have to survive
// being accumulated across concurrent requests.
func TestStatsAccumulateAcrossRequests(t *testing.T) {
	r := &recorder{stats: true}
	c := serve(t, r)
	c.concurrency = 4

	const n = 8192
	if _, err := c.Tokenize(context.Background(), values(n)); err != nil {
		t.Fatal(err)
	}
	got := c.Stats()
	if !got.Reported {
		t.Fatal("the endpoint reported accounting and the client did not record it")
	}
	if got.Rows != n {
		t.Errorf("rows=%d, want %d", got.Rows, n)
	}
	if got.Assigned+got.Resolved != n {
		t.Errorf("assigned %d + resolved %d != %d rows",
			got.Assigned, got.Resolved, n)
	}
	if got.Assigned == 0 || got.Resolved == 0 {
		t.Errorf("the two halves were not told apart: assigned=%d resolved=%d",
			got.Assigned, got.Resolved)
	}
	if got.Requests != int64(len(r.requests)) {
		t.Errorf("counted %d requests, made %d", got.Requests, len(r.requests))
	}
}

// An endpoint that reports nothing must leave the manifest saying nothing,
// rather than confidently stating that no card was ever minted.
func TestUnreportedStatsAreNotZero(t *testing.T) {
	r := &recorder{} // no stats block, as the gateway's route returns
	c := serve(t, r)
	if _, err := c.Tokenize(context.Background(), values(2000)); err != nil {
		t.Fatal(err)
	}
	if got := c.Stats(); got.Reported {
		t.Errorf("stats marked reported when the vault sent none: %+v", got)
	}
}

// Fail closed, still: one bad request ends the call however many were in
// flight, and the error names the ambiguity rather than a transport detail.
func TestOneFailureFailsTheWholeCall(t *testing.T) {
	r := &recorder{status: 400, body: `{"error":"not a PAN"}`}
	c := serve(t, r)
	c.concurrency = 4
	_, err := c.Tokenize(context.Background(), values(8192))
	if err == nil {
		t.Fatal("a rejected batch was accepted")
	}
	if !strings.Contains(err.Error(), "400") {
		t.Errorf("error should carry the vault's rejection: %v", err)
	}
}
