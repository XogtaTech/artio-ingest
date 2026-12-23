package governance

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"sync"
	"time"
)

// Live streams evidence events as they happen, one JSON object per line.
//
// The bundle is written once, at the end, which is what Artio Orchestra collects and
// signs. That is right for evidence and useless for watching: a run that takes
// four minutes says nothing for four minutes, and a run that dies says nothing
// at all. This is the same events, written as they occur, so an operator or a
// scheduler can see where a run has got to without waiting for it to finish.
//
// The same EvidenceEvent shape as the bundle, deliberately. A second event
// vocabulary would drift from the first, and the question being answered — what
// happened, when, and was it retryable — is the same question.
//
// Line-buffered and flushed per event: a stream that batches is a stream that
// tells you nothing about the step that hung.
type Live struct {
	mu     sync.Mutex
	file   *os.File
	writer *bufio.Writer
}

// OpenLive starts a stream at path. An empty path returns nil, and every method
// on a nil Live does nothing, so callers need no conditional.
func OpenLive(path string) (*Live, error) {
	if path == "" {
		return nil, nil
	}
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o600) // #nosec G304 -- path is -events-out, where the operator or Orchestra asked for the event stream; created append-only with mode 0600
	if err != nil {
		return nil, fmt.Errorf("opening the event stream: %w", err)
	}
	return &Live{file: file, writer: bufio.NewWriter(file)}, nil
}

// Emit writes one event.
//
// A failure to write is returned but is not a reason to fail a run: the stream
// is an observation of the work, not part of it. Callers report it and carry
// on, the same way an unreachable lineage collector is reported.
func (l *Live) Emit(event EvidenceEvent) error {
	if l == nil {
		return nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	data, err := json.Marshal(event)
	if err != nil {
		return err
	}
	if _, err := l.writer.Write(append(data, '\n')); err != nil {
		return err
	}
	return l.writer.Flush()
}

// Close flushes and closes the stream.
func (l *Live) Close() error {
	if l == nil {
		return nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if err := l.writer.Flush(); err != nil {
		l.file.Close()
		return err
	}
	return l.file.Close()
}

// StepStarted is the event for a step that has begun and not yet finished.
//
// Status STARTED rather than an absent status: a reader that sees a step with
// no terminal event knows it is either running or died mid-step, and those two
// are worth being able to tell apart from a step that never began.
func StepStarted(context *Context, runID, step string) EvidenceEvent {
	event := eventForStep(context, runID, Step{
		Name: step, CompletedAt: time.Now().UTC().Format(time.RFC3339),
	})
	event.EventID = runID + ":" + step + ":started"
	event.Status = "STARTED"
	event.Retryable = nil
	event.ErrorCode = ""
	event.ErrorCategory = ""
	return event
}

// RunEvent is the event for the run as a whole, at its start and at its end.
//
// Its operation type is INGEST, from OperationForStep: the stream carries
// Orchestra's EvidenceEvent shape, whose enum has no RUN, and the run as a
// whole is an ingestion. What marks it as the run rather than a step is its
// event_id (<run>:run:<status>) and component_name artio-run.
func RunEvent(context *Context, runID, status string) EvidenceEvent {
	event := eventForStep(context, runID, Step{
		Name: runStepName, CompletedAt: time.Now().UTC().Format(time.RFC3339),
	})
	event.EventID = runID + ":" + runStepName + ":" + status
	event.Status = status
	event.Retryable = nil
	event.ErrorCode = ""
	event.ErrorCategory = ""
	return event
}
