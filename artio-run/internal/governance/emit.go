package governance

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"strings"
)

// Emitting lineage, decoupled from Artio Orchestra.
//
// # The gap this closes
//
// OpenLineage events were only produced inside the Artio Orchestra evidence bundle, and
// that bundle was only written when -artio-orchestra-context was supplied. So an ordinary
// run emitted a run id into run.json and nothing else: no events, no datasets,
// no column lineage. The facet code was exercised only by unit tests holding
// hand-built fixtures, which proved the encoder worked and said nothing about
// whether anything ever called it.
//
// Lineage should not depend on Artio Orchestra being deployed. Artio Orchestra adds tenant and
// project identity to an event; it is not the reason the event exists. A run
// that emits no lineage cannot be looked at, and "the pipeline succeeded" is
// exactly the claim the lineage was supposed to evidence.
//
// So events are built on every run, written beside the manifest, and POSTed if
// a collector is configured.

// DefaultContext is used when no Artio Orchestra context is supplied.
//
// The identifiers say plainly that they are unset rather than inventing a tenant
// that looks real. A lineage graph labelled "local" is honest; one labelled with
// a plausible tenant id is a trap for whoever reads it later.
func DefaultContext(componentVersion string) *Context {
	if componentVersion == "" {
		componentVersion = "0.0.0-dev"
	}
	return &Context{
		TenantID: "local", ProjectID: "local", DatasetID: "local",
		CorrelationID: "local", EnvironmentID: "local",
		IdentityAuditHandle: "local", ComponentVersion: componentVersion,
		DefinitionVersion: "1", RetentionClass: "audit-7y", Classification: "INTERNAL",
	}
}

// BuildEvents returns the OpenLineage events for a run.
func BuildEvents(context *Context, run Run) []OpenLineageRunEvent {
	if context == nil {
		context = DefaultContext("")
	}
	return openLineageEvents(context, run)
}

// WriteEvents writes the events beside the run manifest.
//
// Always, whether or not a collector is reachable. A run whose lineage exists
// only in a POST that may have failed has no evidence trail — the file is the
// record, the collector is a view of it.
func WriteEvents(path string, events []OpenLineageRunEvent) error {
	data, err := json.MarshalIndent(map[string]any{
		"openlineage_events": events,
	}, "", "  ")
	if err != nil {
		return err
	}
	// 0600: a lineage event names datasets, columns and runs. See landing.go.
	return os.WriteFile(path, append(data, '\n'), 0o600)
}

// EmitError reports a collector that could not be reached, without implying the
// run failed. Lineage transmission is not part of the data path: a pipeline that
// moved its rows correctly did so whether or not Marquez was listening.
//
// The collector is the customer's, and its URL can carry a path or query
// that is itself a credential (a per-tenant path, an api_key parameter) or
// user info. Error therefore names the origin only, scheme://host[:port],
// and never the URL whole — neither from URL nor from the *url.Error that
// http.Client wraps around a transport failure, which repeats it.
type EmitError struct {
	// URL is the collector as configured. It is never printed whole.
	URL   string
	Sent  int
	Total int
	Err   error
}

func (e *EmitError) Error() string {
	return fmt.Sprintf("lineage: sent %d of %d events to %s: %v",
		e.Sent, e.Total, Origin(e.URL), withoutURL(e.Err))
}

// Origin is raw's scheme://host[:port], with no user info, path, query or
// fragment: what a log line or an error may show of a customer endpoint. An
// address that does not parse, or names no scheme or host, is not echoed.
func Origin(raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Scheme == "" || u.Host == "" {
		return "the configured endpoint"
	}
	return strings.ToLower(u.Scheme) + "://" + u.Host
}

// withoutURL drops the URL a *url.Error carries (http.Client.Do and
// http.NewRequest both return one, naming the request URL whole) and keeps
// what went wrong.
func withoutURL(err error) error {
	var ue *url.Error
	if errors.As(err, &ue) {
		return ue.Err
	}
	return err
}

// Emit POSTs events to an OpenLineage collector — Marquez, or anything else
// speaking /api/v1/lineage.
//
// Events go in order: a COMPLETE arriving before its START would leave a run
// that never began.
//
// client carries the transport and redirect policy (the runner's
// lineageClient: the proxy rule and same-origin redirects only); nil is
// refused rather than falling back to Go's defaults.
func Emit(client *http.Client, collector string, events []OpenLineageRunEvent) error {
	if collector == "" || len(events) == 0 {
		return nil
	}
	if client == nil {
		return &EmitError{URL: collector, Total: len(events), Err: errors.New("no HTTP client")}
	}
	endpoint := collector
	if !strings.HasSuffix(endpoint, "/api/v1/lineage") {
		endpoint = strings.TrimRight(collector, "/") + "/api/v1/lineage"
	}

	for i, event := range events {
		body, err := json.Marshal(event)
		if err != nil {
			return &EmitError{URL: collector, Sent: i, Total: len(events), Err: err}
		}
		req, err := http.NewRequest(http.MethodPost, endpoint, bytes.NewReader(body))
		if err != nil {
			return &EmitError{URL: collector, Sent: i, Total: len(events), Err: err}
		}
		req.Header.Set("Content-Type", "application/json")
		resp, err := client.Do(req)
		if err != nil {
			return &EmitError{URL: collector, Sent: i, Total: len(events), Err: err}
		}
		_ = resp.Body.Close()
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			return &EmitError{URL: collector, Sent: i, Total: len(events),
				Err: fmt.Errorf("collector returned %s", resp.Status)}
		}
	}
	return nil
}
