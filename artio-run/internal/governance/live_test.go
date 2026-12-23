package governance

import (
	"bufio"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func liveContext() *Context {
	return &Context{
		TenantID: "xogta", ProjectID: "finance", DatasetID: "raw.customer",
		CorrelationID: "correlation-1", EnvironmentID: "onprem-prod",
		IdentityAuditHandle: "svc-artio-run", ComponentVersion: "0.1.0",
		ContainerImageDigest: "sha256:" + strings.Repeat("ab", 32),
		DefinitionVersion:    "git:abc123",
	}
}

func readEvents(t *testing.T, path string) []EvidenceEvent {
	t.Helper()
	file, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	var events []EvidenceEvent
	scanner := bufio.NewScanner(file)
	for scanner.Scan() {
		var event EvidenceEvent
		if err := json.Unmarshal(scanner.Bytes(), &event); err != nil {
			t.Fatalf("line is not an evidence event: %v\n%s", err, scanner.Text())
		}
		events = append(events, event)
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
	return events
}

// The point of the stream is that it is readable before the run ends. If it
// buffered, a hung step would look identical to a step that had not started.
func TestEventsAreReadableBeforeTheStreamIsClosed(t *testing.T) {
	path := filepath.Join(t.TempDir(), "events.jsonl")
	live, err := OpenLive(path)
	if err != nil {
		t.Fatal(err)
	}
	defer live.Close()
	context := liveContext()

	if err := live.Emit(RunEvent(context, "run-1", "STARTED")); err != nil {
		t.Fatal(err)
	}
	if err := live.Emit(StepStarted(context, "run-1", "extract")); err != nil {
		t.Fatal(err)
	}

	// Read while the stream is still open, as a watcher would.
	events := readEvents(t, path)
	if len(events) != 2 {
		t.Fatalf("got %d events before close, want 2", len(events))
	}
	if events[0].OperationType != "INGEST" || events[0].EventID != "run-1:run:STARTED" {
		t.Errorf("first event = %s/%s, want INGEST, the run (run-1:run:STARTED)", events[0].OperationType, events[0].Status)
	}
	if events[1].Status != "STARTED" || events[1].OperationType != "EXTRACT" {
		t.Errorf("second event = %s/%s, want EXTRACT/STARTED",
			events[1].OperationType, events[1].Status)
	}
}

// A started step and a finished one are distinguishable, which is the whole
// reason a start event exists: a step with no terminal event either is running
// or died, and both differ from one that never began.
func TestAStartedStepIsDistinguishableFromAFinishedOne(t *testing.T) {
	path := filepath.Join(t.TempDir(), "events.jsonl")
	live, _ := OpenLive(path)
	context := liveContext()
	_ = live.Emit(StepStarted(context, "run-1", "extract"))
	_ = live.Emit(EventForStep(context, "run-1", Step{
		Name: "extract", ExitCode: 0, CompletedAt: "2026-08-01T10:00:01Z",
	}))
	_ = live.Emit(EventForStep(context, "run-1", Step{
		Name: "ingest", ExitCode: 2, CompletedAt: "2026-08-01T10:00:02Z",
	}))
	live.Close()

	events := readEvents(t, path)
	if len(events) != 3 {
		t.Fatalf("got %d events, want 3", len(events))
	}
	if events[0].EventID == events[1].EventID {
		t.Error("the start and the finish of one step share an event id")
	}
	if events[1].Status != "SUCCEEDED" {
		t.Errorf("finished step status = %q, want SUCCEEDED", events[1].Status)
	}
	if events[2].Status != "FAILED" {
		t.Errorf("failed step status = %q, want FAILED", events[2].Status)
	}
	if events[2].Retryable == nil || !*events[2].Retryable {
		t.Error("a failed step must say whether it is retryable")
	}
	if events[0].Retryable != nil {
		t.Error("a started step must not claim to be retryable; it has not failed")
	}
}

// Every streamed event carries what the bundle's events carry, including the
// image digest Artio Orchestra requires. A stream that could not be collected later is a
// second vocabulary, which is what this deliberately is not.
func TestStreamedEventsCarryWhatTheBundleCarries(t *testing.T) {
	path := filepath.Join(t.TempDir(), "events.jsonl")
	live, _ := OpenLive(path)
	context := liveContext()
	_ = live.Emit(RunEvent(context, "run-1", "STARTED"))
	_ = live.Emit(StepStarted(context, "run-1", "extract"))
	live.Close()

	for i, event := range readEvents(t, path) {
		if event.ContainerImageDigest != context.ContainerImageDigest {
			t.Errorf("event %d carries digest %q, want %q",
				i, event.ContainerImageDigest, context.ContainerImageDigest)
		}
		for name, value := range map[string]string{
			"tenant_id": event.TenantID, "correlation_id": event.CorrelationID,
			"native_run_id": event.NativeRunID, "occurred_at": event.OccurredAt,
			"event_id": event.EventID,
		} {
			if strings.TrimSpace(value) == "" {
				t.Errorf("event %d has no %s", i, name)
			}
		}
	}
}

// No stream configured is not a special case for the caller.
func TestANilStreamIsSafeToUse(t *testing.T) {
	live, err := OpenLive("")
	if err != nil {
		t.Fatal(err)
	}
	if live != nil {
		t.Fatal("an empty path should produce no stream")
	}
	if err := live.Emit(RunEvent(liveContext(), "run-1", "STARTED")); err != nil {
		t.Errorf("emitting to no stream: %v", err)
	}
	if err := live.Close(); err != nil {
		t.Errorf("closing no stream: %v", err)
	}
}
