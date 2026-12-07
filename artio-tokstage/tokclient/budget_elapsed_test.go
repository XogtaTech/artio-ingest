package tokclient

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

// How long a failing vault may hold a run, when it fails by hanging.
//
// The waits between attempts were taken for the patience of this client, and
// they are not it. A vault that is *gone* refuses the connection, every
// attempt fails at once, and six attempts cost only the 15.5s of backoff — the
// reasoning that was written here. A vault that is *hung* — listening,
// accepting, never answering — is the commoner failure of an overloaded
// service, and there each attempt costs the whole request timeout. Six of
// those was six minutes, while this file said "inside a minute", and for all
// of it the stage held a run that had already decided to fail.
//
// So the budget covers the attempts as well as the waits. What is asserted is
// the bound, not the exact duration: the point is that it is bounded by
// something this package states, rather than by a multiplication nobody did.
func TestAHungVaultIsBoundedByTheStatedBudget(t *testing.T) {
	hung := hungVault(t)

	const budget = 300 * time.Millisecond
	c, err := New(Options{
		Endpoint: hung.URL,
		// Longer than the budget on purpose: without an overall bound this is
		// what each of the six attempts would cost.
		Timeout:    10 * time.Second,
		MaxElapsed: budget,
	})
	if err != nil {
		t.Fatal(err)
	}

	start := time.Now()
	_, err = c.Tokenize(context.Background(), []string{"4111111111111111"})
	took := time.Since(start)

	if err == nil {
		t.Fatal("a vault that never answered returned tokens")
	}
	// Generous, because a CI machine is not a stopwatch — but far below the
	// six attempts at ten seconds this would have been.
	if took > 3*time.Second {
		t.Errorf("a hung vault held the client for %s against a stated budget of %s", took, budget)
	}
}

// The caller's own deadline still wins where it is shorter. The budget is a
// floor under a caller that set none, not a ceiling over one that did.
func TestACallersDeadlineStillWins(t *testing.T) {
	hung := hungVault(t)

	c, err := New(Options{Endpoint: hung.URL, Timeout: 10 * time.Second, MaxElapsed: 30 * time.Second})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()

	start := time.Now()
	if _, err := c.Tokenize(ctx, []string{"4111111111111111"}); err == nil {
		t.Fatal("a cancelled call returned tokens")
	}
	if took := time.Since(start); took > 3*time.Second {
		t.Errorf("the caller's 200ms deadline was not honoured: took %s", took)
	}
}

// And the stage still fails closed: a vault that cannot be reached produces an
// error, never a value. This is the property everything else here is in
// service of — a bounded wait that ended in a clear card number would be a
// worse outcome than an unbounded one.
func TestTheBudgetExpiringStillFailsClosed(t *testing.T) {
	hung := hungVault(t)

	c, err := New(Options{Endpoint: hung.URL, Timeout: time.Second, MaxElapsed: 200 * time.Millisecond})
	if err != nil {
		t.Fatal(err)
	}
	tokens, err := c.Tokenize(context.Background(), []string{"4111111111111111", "4222222222222222"})
	if err == nil {
		t.Fatal("the budget expired and the client returned tokens")
	}
	if tokens != nil {
		t.Errorf("the client returned %d values alongside an error", len(tokens))
	}
	if errors.Is(err, context.Canceled) && !errors.Is(err, context.DeadlineExceeded) {
		t.Logf("ended as %v", err)
	}
}

// hungVault accepts a request and never answers it — listening, reading, and
// silent, which is how an overloaded service fails and the case a per-request
// timeout alone does not bound.
//
// The handler cannot wait on the request's own context: a client that gives up
// leaves the connection in its pool, so the server never sees a disconnect and
// the context is not cancelled. It waits on the test instead, and the cleanups
// are ordered so that release runs before Close — cleanups are LIFO, so the
// one registered last runs first.
func hungVault(t *testing.T) *httptest.Server {
	t.Helper()
	release := make(chan struct{})
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-release:
		case <-r.Context().Done():
		}
	}))
	t.Cleanup(s.Close)
	t.Cleanup(func() { close(release) })

	return s
}
