package governance

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"sort"
	"strings"
	"time"
)

// Run and job facets, so that a lineage UI is also a pipeline-status UI.
//
// The events already carried eventType, so Marquez has always been able to show
// that a run finished or failed. What it could not show was anything useful
// about it: a failed run appeared as a red FAIL with no reason, no scheduled
// time, and no link to whatever triggered it. These are the stock OpenLineage
// facets that fill that in — no second UI required.
//
// # And why the column lineage does not need recomputing every run
//
// Column lineage here is derived from the *contract*, not from the data: which
// columns are tokenized and in which mode is a property of the job definition.
// Between contract changes the facet is byte-identical run after run. Drift in
// the source schema does not quietly change it either, because drift on a
// tokenized column aborts the run for contract review rather than re-deriving
// anything.
//
// So it is computed from the contract and pinned by the contract's fingerprint,
// not rediscovered per run. What every run *does* carry is a binding — the
// fingerprint plus a digest of the facet — which turns "we recorded the lineage"
// into "this run used exactly this lineage, and here is the number that proves
// it". A run whose digest disagrees with its contract's is a finding, which
// repeating the facet verbatim would never have surfaced.
const (
	NominalTimeRunFacetURL   = "https://openlineage.io/spec/facets/1-0-0/NominalTimeRunFacet.json"
	ErrorMessageRunFacetURL  = "https://openlineage.io/spec/facets/1-0-0/ErrorMessageRunFacet.json"
	ParentRunFacetURL        = "https://openlineage.io/spec/facets/1-0-0/ParentRunFacet.json"
	DocumentationJobFacetURL = "https://openlineage.io/spec/facets/1-0-0/DocumentationJobFacet.json"

	// ArtioLineageFacetURL is this platform's own run facet. Custom facets are
	// permitted by the spec; naming it distinctly keeps it from colliding with
	// anything OpenLineage may add later.
	ArtioLineageFacetURL = "https://xogtatech.com/openlineage/facets/1-0-0/ArtioLineageRunFacet.json"
)

// ArtioLineageRunFacet binds one run to the lineage version it ran under.
type ArtioLineageRunFacet struct {
	Producer  string `json:"_producer"`
	SchemaURL string `json:"_schemaURL"`

	// ContractFingerprint identifies the job definition this lineage came from.
	ContractFingerprint string `json:"contractFingerprint,omitempty"`

	// ColumnLineageDigest is sha256 over the canonical column lineage facet.
	// Two runs of an unmodified contract produce the same digest; a run that
	// produced different lineage cannot hide it.
	ColumnLineageDigest string `json:"columnLineageDigest,omitempty"`

	// MaskedColumns is the run's own answer to the question an assessor asks.
	// Duplicated from the dataset facet deliberately: it is the one fact worth
	// being able to read off the run without walking the dataset graph.
	MaskedColumns []string `json:"maskedColumns,omitempty"`

	// DerivedFrom records that this is contract-derived rather than observed,
	// so nobody later mistakes it for something measured from the data.
	DerivedFrom string `json:"derivedFrom"`
}

// Digest returns sha256 over the facet's canonical JSON.
//
// Marshalling a Go map is already key-sorted by encoding/json, so this is
// stable across runs and processes without a separate canonicaliser.
func (f *OpenLineageColumnLineageFacet) Digest() string {
	if f == nil {
		return ""
	}
	// _producer carries a version string and would change the digest on every
	// release, which would make an unmodified contract look modified.
	stable := struct {
		Fields map[string]OpenLineageColumnMapping `json:"fields"`
	}{Fields: f.Fields}

	data, err := json.Marshal(stable)
	if err != nil {
		return ""
	}
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// buildArtioLineageFacet describes the lineage this run ran under.
func buildArtioLineageFacet(producer, fingerprint string, facet *OpenLineageColumnLineageFacet) json.RawMessage {
	masked := facet.MaskedColumns()
	sort.Strings(masked)

	raw, err := json.Marshal(ArtioLineageRunFacet{
		Producer:            producer,
		SchemaURL:           ArtioLineageFacetURL,
		ContractFingerprint: fingerprint,
		ColumnLineageDigest: facet.Digest(),
		MaskedColumns:       masked,
		DerivedFrom:         "contract",
	})
	if err != nil {
		return nil
	}
	return raw
}

// buildNominalTimeFacet records the run's intended window. Marquez shows it in
// the run list, which is what makes a status view readable at a glance.
func buildNominalTimeFacet(producer, start, end string) json.RawMessage {
	if start == "" {
		return nil
	}
	payload := map[string]string{
		"_producer":        producer,
		"_schemaURL":       NominalTimeRunFacetURL,
		"nominalStartTime": start,
	}
	if end != "" {
		payload["nominalEndTime"] = end
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return nil
	}
	return raw
}

// buildErrorMessageFacet turns failed steps into something a status page can
// show. Without it a failed run renders as a red badge and nothing else, which
// sends the reader to the logs — the thing a status UI exists to avoid.
func buildErrorMessageFacet(producer string, steps []Step) json.RawMessage {
	var failed []string
	for _, s := range steps {
		if s.ExitCode != 0 {
			failed = append(failed, fmt.Sprintf("%s exited %d", s.Name, s.ExitCode))
		}
	}
	if len(failed) == 0 {
		return nil
	}
	raw, err := json.Marshal(map[string]string{
		"_producer":           producer,
		"_schemaURL":          ErrorMessageRunFacetURL,
		"message":             strings.Join(failed, "; "),
		"programmingLanguage": "GO",
	})
	if err != nil {
		return nil
	}
	return raw
}

// buildParentRunFacet links this run to whatever triggered it — an Airflow DAG
// run, or Artio Orchestra. Without it, artio-run runs float unattached in the UI and
// nobody can get from a failed pipeline back to the schedule that started it.
func buildParentRunFacet(producer string, parent *ParentRun) json.RawMessage {
	if parent == nil || parent.RunID == "" || parent.JobName == "" {
		return nil
	}
	raw, err := json.Marshal(map[string]any{
		"_producer":  producer,
		"_schemaURL": ParentRunFacetURL,
		"run":        map[string]string{"runId": parent.RunID},
		"job": map[string]string{
			"namespace": parent.JobNamespace,
			"name":      parent.JobName,
		},
	})
	if err != nil {
		return nil
	}
	return raw
}

// buildDocumentationJobFacet gives the job a one-line description in the UI.
func buildDocumentationJobFacet(producer, description string) json.RawMessage {
	if description == "" {
		return nil
	}
	raw, err := json.Marshal(map[string]string{
		"_producer":   producer,
		"_schemaURL":  DocumentationJobFacetURL,
		"description": description,
	})
	if err != nil {
		return nil
	}
	return raw
}

// ParentRun identifies the orchestrator run that triggered this one.
type ParentRun struct {
	RunID        string
	JobNamespace string
	JobName      string
}

// businessDayWindow is the nominal window for a run that is for a business
// day: that day, midnight to midnight UTC.
func businessDayWindow(businessDate string) (start, end string, ok bool) {
	t, err := time.Parse("2006-01-02", businessDate)
	if err != nil {
		return "", "", false
	}
	return t.Format(time.RFC3339), t.AddDate(0, 0, 1).Format(time.RFC3339), true
}
