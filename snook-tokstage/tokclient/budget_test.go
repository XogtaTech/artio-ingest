package tokclient

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// Concurrency is a budget on somebody else's service, and it has to hold when
// more than one caller is using the client.
//
// It did not. The gate was made inside Tokenize, one per call, which was
// indistinguishable from a client-wide gate while a single goroutine fed the
// stage. Parallel decode broke that: every range calls Tokenize concurrently,
// each got its own gate of Concurrency, and a run with eight decode workers
// put thirty-two requests on a vault that had been told four.
//
// The failure is not slowness. The vault is shared — an authorisation service
// with card traffic on it — so exceeding its budget eightfold is the bulk load
// taking capacity from payments, which is the one thing this number exists to
// prevent.
func TestConcurrencyIsABudgetAcrossCallers(t *testing.T) {
	const (
		conc    = 4
		callers = 8
	)
	var inFlight, maxSeen atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := inFlight.Add(1)
		for {
			cur := maxSeen.Load()
			if n <= cur || maxSeen.CompareAndSwap(cur, n) {
				break
			}
		}
		// Long enough that concurrent callers genuinely overlap.
		time.Sleep(25 * time.Millisecond)
		inFlight.Add(-1)

		var req batchRequest
		_ = json.NewDecoder(r.Body).Decode(&req)
		tokens := make([]string, len(req.PANs))
		for i := range tokens {
			tokens[i] = fmt.Sprintf("%016x", i)
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(batchResponse{Tokens: tokens})
	}))
	defer srv.Close()

	c, err := New(Options{Endpoint: srv.URL, Concurrency: conc})
	if err != nil {
		t.Fatal(err)
	}

	// Eight callers at once, which is what -decode-workers 8 produces.
	var wg sync.WaitGroup
	for w := 0; w < callers; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			values := make([]string, 8192)
			for i := range values {
				values[i] = fmt.Sprintf("%d-%09d", w, i)
			}
			if _, err := c.Tokenize(context.Background(), values); err != nil {
				t.Errorf("caller %d: %v", w, err)
			}
		}(w)
	}
	wg.Wait()

	if got := maxSeen.Load(); got > conc {
		t.Fatalf("%d requests were in flight at once against a budget of %d; "+
			"the gate is per call rather than per client", got, conc)
	}
	if maxSeen.Load() < 2 {
		t.Fatalf("only %d request was ever in flight; the test did not exercise "+
			"concurrency at all", maxSeen.Load())
	}
}
