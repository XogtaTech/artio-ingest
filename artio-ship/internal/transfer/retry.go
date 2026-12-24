package transfer

import (
	"errors"
	"fmt"
	"net/http"
	"time"

	"github.com/Azure/azure-sdk-for-go/sdk/azcore"
)

// SleepFn is an injectable sleep function — replaced in tests with a no-op.
type SleepFn func(time.Duration)

// RetryPolicy executes operations with exponential backoff.
type RetryPolicy struct {
	maxAttempts int
	initialWait time.Duration
	sleep       SleepFn
}

// NewRetryPolicy creates a policy. maxRetries=0 means one attempt total.
func NewRetryPolicy(maxRetries int, initialDelaySec int64) *RetryPolicy {
	return &RetryPolicy{
		maxAttempts: maxRetries + 1,
		initialWait: time.Duration(initialDelaySec) * time.Second,
		sleep:       time.Sleep,
	}
}

// StatusError is a backend's failure with the HTTP status the store answered, 0
// when it is not known.
type StatusError struct {
	Code int
	Msg  string
}

func (e *StatusError) Error() string       { return e.Msg }
func (e *StatusError) HTTPStatusCode() int { return e.Code }

// permanent reports whether the store gave an answer that asking again will not
// change: the credential is not known or not allowed, there is no such bucket,
// or the store has no such operation. Anything else may pass, a 400 included:
// it is how S3 reports a body damaged on the way.
func permanent(err error) bool {
	code := 0
	var status interface{ HTTPStatusCode() int }
	var azure *azcore.ResponseError
	switch {
	case errors.As(err, &status):
		code = status.HTTPStatusCode()
	case errors.As(err, &azure):
		code = azure.StatusCode
	}
	switch code {
	case http.StatusUnauthorized, http.StatusForbidden, http.StatusNotFound,
		http.StatusMethodNotAllowed, http.StatusNotImplemented:
		return true
	}
	return false
}

// Execute calls op repeatedly until it succeeds, attempts are exhausted, or the
// store has given an answer that will not change.
// op receives the current attempt number (1-based).
func (p *RetryPolicy) Execute(op func(attempt int) error) error {
	wait := p.initialWait
	var lastErr error
	for attempt := 1; attempt <= p.maxAttempts; attempt++ {
		lastErr = op(attempt)
		if lastErr == nil {
			return nil
		}
		if permanent(lastErr) {
			return fmt.Errorf("attempt %d failed, and another would too: %w", attempt, lastErr)
		}
		if attempt < p.maxAttempts {
			p.sleep(wait)
			wait *= 2
			if wait > 5*time.Minute {
				wait = 5 * time.Minute // cap
			}
		}
	}
	return fmt.Errorf("all %d attempt(s) failed: %w", p.maxAttempts, lastErr)
}
