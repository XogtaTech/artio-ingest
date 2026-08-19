package tokclient

import "testing"

// The window is the commit granularity of the whole assign path.
//
// One request is one transaction at the engine, and one transaction is one
// synchronous replication round trip, so how many values a request carries
// decides how often the vault's primary stops to wait for its standby. The
// default of 10k is §4.1's suggestion; the endpoint itself bounds a body by
// bytes, 64MiB against a PAN of about twenty characters, so a caller with a
// different trade to make is allowed to make it.
func TestTheWindowIsConfigurable(t *testing.T) {
	c, err := New(Options{Endpoint: "http://vault", Window: 100_000, Concurrency: 1})
	if err != nil {
		t.Fatal(err)
	}
	bounds := c.plan(100_000)
	if got := len(bounds) - 1; got != 1 {
		t.Fatalf("100k values at a 100k window planned as %d requests, want 1", got)
	}
	if bounds[1]-bounds[0] != 100_000 {
		t.Fatalf("request carried %d values, want 100000", bounds[1]-bounds[0])
	}
}

// Zero means the default, so nothing changes for a caller that never asked.
func TestAnUnsetWindowIsTheDefault(t *testing.T) {
	c, err := New(Options{Endpoint: "http://vault", Concurrency: 4})
	if err != nil {
		t.Fatal(err)
	}
	if c.window != Window {
		t.Fatalf("window is %d, want the default %d", c.window, Window)
	}
	// The behaviour the existing tests pin: 8192 divided to use the concurrency.
	if got := len(c.plan(8192)) - 1; got != 4 {
		t.Fatalf("8192 planned as %d requests, want the unchanged 4", got)
	}
}

// Whatever the window, the requests still carry every value exactly once and
// none of them exceeds it. A gap loses PANs and an overlap tokenizes one twice,
// and neither shows up as an error.
func TestAConfiguredWindowIsStillRespected(t *testing.T) {
	for _, win := range []int{1024, 10_000, 100_000, 250_000} {
		for _, conc := range []int{1, 4, 16} {
			c := &Client{concurrency: conc, window: win}
			for _, n := range []int{1, 1023, 8192, 100_000, 1_000_000} {
				bounds := c.plan(n)
				total := 0
				for i := 0; i < len(bounds)-1; i++ {
					size := bounds[i+1] - bounds[i]
					if size > win {
						t.Fatalf("win=%d conc=%d n=%d: a request carried %d",
							win, conc, n, size)
					}
					if size <= 0 {
						t.Fatalf("win=%d conc=%d n=%d: an empty request", win, conc, n)
					}
					total += size
				}
				if total != n {
					t.Fatalf("win=%d conc=%d n=%d: requests carried %d values",
						win, conc, n, total)
				}
			}
		}
	}
}
