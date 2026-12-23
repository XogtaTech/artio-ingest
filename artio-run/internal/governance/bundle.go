package governance

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const (
	BundleSchemaVersion          = "1.1.0"
	OpenLineageSchemaURL         = "https://openlineage.io/spec/2-0-2/OpenLineage.json"
	OpenLineageSchemaFacetURL    = "https://openlineage.io/spec/facets/1-1-1/SchemaDatasetFacet.json"
	openLineageProducerNamespace = "https://xogtatech.com/openlineage/artio-run/"
)

type Context struct {
	TenantID            string `json:"tenant_id"`
	ProjectID           string `json:"project_id"`
	DatasetID           string `json:"dataset_id"`
	CorrelationID       string `json:"correlation_id"`
	CausationID         string `json:"causation_id,omitempty"`
	TraceID             string `json:"trace_id,omitempty"`
	EnvironmentID       string `json:"environment_id"`
	IdentityAuditHandle string `json:"identity_audit_handle"`
	ComponentVersion    string `json:"component_version"`
	DefinitionVersion   string `json:"definition_version"`

	// ContainerImageDigest is the image this ran in, and Artio Orchestra refuses a
	// bundle whose events do not carry it. Not decoration: an evidence event
	// that cannot name the image it came from cannot be tied to what was
	// actually deployed, which is the point of signing the bundle at all.
	ContainerImageDigest string `json:"container_image_digest"`

	// The attempt this run belongs to. Artio Orchestra writes these and nothing here
	// used to read them, so a retry looked like an unrelated run: same
	// correlation id, no way to tell the second attempt from the first.
	ScheduleInstanceID string `json:"schedule_instance_id,omitempty"`
	AttemptID          string `json:"attempt_id,omitempty"`
	AttemptNumber      any    `json:"attempt_number,omitempty"`
	ParentAttemptID    string `json:"parent_attempt_id,omitempty"`
	RetentionClass     string `json:"retention_class,omitempty"`
	Classification     string `json:"classification,omitempty"`

	// RunnerDigest is the sha256 of the artio-run binary the job was
	// registered for, when whoever registered it pinned one. The run checks
	// it against its own executable before it moves any data (VerifyRunner),
	// so a host with a different build refuses rather than producing
	// evidence that names a build it was not.
	RunnerDigest string `json:"runner_digest,omitempty"`
}

func LoadContext(path string) (*Context, error) {
	data, err := os.ReadFile(path) // #nosec G304 -- path is -artio-orchestra-context, the execution-context JSON the Orchestra agent writes for this job; parsed only
	if err != nil {
		return nil, fmt.Errorf("read Artio Orchestra context: %w", err)
	}
	var context Context
	if err := json.Unmarshal(data, &context); err != nil {
		return nil, fmt.Errorf("parse Artio Orchestra context: %w", err)
	}
	if err := context.Validate(); err != nil {
		return nil, err
	}
	return &context, nil
}

func (context *Context) Validate() error {
	required := map[string]string{
		"tenant_id":              context.TenantID,
		"project_id":             context.ProjectID,
		"dataset_id":             context.DatasetID,
		"correlation_id":         context.CorrelationID,
		"environment_id":         context.EnvironmentID,
		"identity_audit_handle":  context.IdentityAuditHandle,
		"component_version":      context.ComponentVersion,
		"definition_version":     context.DefinitionVersion,
		"container_image_digest": context.ContainerImageDigest,
	}
	for name, value := range required {
		if strings.TrimSpace(value) == "" {
			return fmt.Errorf("Artio Orchestra context requires %s", name)
		}
	}
	// The same rule Artio Orchestra applies when it collects the bundle. Checked here so
	// a malformed digest fails at load, naming the field, rather than after a
	// run has completed and its evidence is rejected.
	// component_version becomes the path of the OpenLineage producer URI
	// (openLineageProducerNamespace + version), and a collector refuses an
	// event whose producer is not a URI. A space or a parenthesis here would
	// otherwise surface as a 500 from Marquez after the run, with the
	// evidence written and the lineage lost.
	if !componentVersion.MatchString(context.ComponentVersion) {
		return fmt.Errorf(
			"Artio Orchestra context component_version must be a URI path such as artio-run/0.1.0 "+
				"(letters, digits, . _ ~ + - and /), got %q", context.ComponentVersion)
	}
	if !imageDigest.MatchString(context.ContainerImageDigest) {
		return fmt.Errorf(
			"Artio Orchestra context container_image_digest must be sha256:<64 lowercase hex>, got %q",
			context.ContainerImageDigest)
	}
	if context.RunnerDigest != "" && !imageDigest.MatchString(context.RunnerDigest) {
		return fmt.Errorf(
			"Artio Orchestra context runner_digest must be sha256:<64 lowercase hex>, got %q",
			context.RunnerDigest)
	}
	if context.RetentionClass == "" {
		context.RetentionClass = "audit-7y"
	}
	if context.Classification == "" {
		context.Classification = "INTERNAL"
	}
	return nil
}

// VerifyRunner checks the binary at executable against the runner_digest
// the context pins. A context that pins none passes: contexts written
// before the field, and ones Orchestra writes for a container image.
func (context *Context) VerifyRunner(executable string) error {
	if context.RunnerDigest == "" {
		return nil
	}
	f, err := os.Open(executable) // #nosec G304 -- executable is os.Executable() resolved with EvalSymlinks in main; read only to sha256 it against the context's runner_digest
	if err != nil {
		return fmt.Errorf("Artio Orchestra context pins runner %s, and this runner cannot read itself to check: %w",
			context.RunnerDigest, err)
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return fmt.Errorf("hash runner %s: %w", executable, err)
	}
	if got := "sha256:" + hex.EncodeToString(h.Sum(nil)); got != context.RunnerDigest {
		return fmt.Errorf("this artio-run (%s, %s) is not the build the job was registered for (%s); "+
			"refusing to run: install that build here, or register the job again", executable, got, context.RunnerDigest)
	}
	return nil
}

// imageDigest is Artio Orchestra's own pattern for a container image digest.
var componentVersion = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._~+/-]*$`)

var imageDigest = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)

type Step struct {
	Name         string
	ExitCode     int
	CompletedAt  string
	ManifestPath string
}

type Run struct {
	NativeRunID      string
	OpenLineageRunID string
	JobName          string
	Outcome          string
	StartedAt        string
	CompletedAt      string
	// BusinessDate is the day the run's data is for, YYYY-MM-DD: what the
	// control file or the operator said, or the run's own date. It is the
	// run's nominal window in lineage, and a field of the evidence bundle,
	// whether or not the contract used it.
	BusinessDate      string
	SchemaFingerprint string
	RunManifestPath   string
	Steps             []Step
	Inputs            []LineageDataset
	Outputs           []LineageDataset

	// Parent links this run to the orchestrator run that triggered it — an
	// Airflow DAG run, or Artio Orchestra. Optional; without it a run floats unattached
	// in the lineage UI.
	Parent *ParentRun

	// JobDescription is a one-line summary shown beside the job in the UI.
	JobDescription string

	// DQ is every data-quality verdict the run reached, with the reason when
	// a check was not a plain comparison. Carried so a reader of the bundle
	// can tell a pass from a check that did not apply or could not compare.
	DQ []DQResult

	// Delivery is the state of the run's data and checkpoint. The bundle is
	// itself the evidence, so its presence is the evidence state.
	Delivery *Delivery
}

// DQResult is one data-quality verdict: pass, warn, fail, not_applicable or
// indeterminate.
type DQResult struct {
	Check   string `json:"check"`
	Verdict string `json:"verdict"`
	Detail  string `json:"detail,omitempty"`
	Reason  string `json:"reason,omitempty"`
	OnFail  string `json:"on_fail,omitempty"`
}

// Delivery says what happened to the run's rows and its checkpoint.
type Delivery struct {
	// Data is not_committed, incomplete, committed or nothing_to_commit.
	Data string `json:"data"`
	// Checkpoint is not_applicable, pending or published.
	Checkpoint string `json:"checkpoint"`
	// RowsMustNotBeResent is true when any destination may hold the rows:
	// a caller must not send this window again.
	RowsMustNotBeResent bool `json:"rows_must_not_be_resent"`
}

type LineageDataset struct {
	Namespace string
	Name      string
	Fields    []LineageField

	// ColumnDerivations records, per output column, which input column it came
	// from and how it was carried. Set on output datasets only. See
	// columnlineage.go for why this is evidence rather than decoration.
	ColumnDerivations []ColumnDerivation
}

type LineageField struct {
	Name string
	Type string
}

type Artifact struct {
	ArtifactID        string `json:"artifact_id"`
	TenantID          string `json:"tenant_id"`
	Kind              string `json:"kind"`
	URI               string `json:"uri"`
	MediaType         string `json:"media_type"`
	DigestAlgorithm   string `json:"digest_algorithm"`
	DigestValue       string `json:"digest_value"`
	ProducerRunID     string `json:"producer_run_id"`
	RetentionClass    string `json:"retention_class"`
	CreatedAt         string `json:"created_at"`
	SizeBytes         int64  `json:"size_bytes"`
	SchemaFingerprint string `json:"schema_fingerprint,omitempty"`
	Classification    string `json:"classification"`
}

type DatasetVersion struct {
	DatasetVersionID  string `json:"dataset_version_id"`
	TenantID          string `json:"tenant_id"`
	ProducerRunID     string `json:"producer_run_id"`
	SchemaFingerprint string `json:"schema_fingerprint"`
	DefinitionVersion string `json:"definition_version"`
	CreatedAt         string `json:"created_at"`
}

type EvidenceEvent struct {
	EventID                   string   `json:"event_id"`
	TenantID                  string   `json:"tenant_id"`
	CorrelationID             string   `json:"correlation_id"`
	CausationID               string   `json:"causation_id,omitempty"`
	TraceID                   string   `json:"trace_id,omitempty"`
	ComponentName             string   `json:"component_name"`
	ComponentVersion          string   `json:"component_version"`
	NativeRunID               string   `json:"native_run_id"`
	EnvironmentID             string   `json:"environment_id"`
	IdentityAuditHandle       string   `json:"identity_audit_handle"`
	OperationType             string   `json:"operation_type"`
	Status                    string   `json:"status"`
	InputArtifactIDs          []string `json:"input_artifact_ids"`
	OutputArtifactIDs         []string `json:"output_artifact_ids"`
	ConsumedDatasetVersionIDs []string `json:"consumed_dataset_version_ids"`
	ProducedDatasetVersionIDs []string `json:"produced_dataset_version_ids"`
	NativeManifestArtifactID  string   `json:"native_manifest_artifact_id,omitempty"`
	ContainerImageDigest      string   `json:"container_image_digest"`
	ErrorCode                 string   `json:"error_code,omitempty"`
	ErrorCategory             string   `json:"error_category,omitempty"`
	Retryable                 *bool    `json:"retryable,omitempty"`
	OccurredAt                string   `json:"occurred_at"`
}

type OpenLineageRunEvent struct {
	EventTime string               `json:"eventTime"`
	EventType string               `json:"eventType"`
	Run       OpenLineageRun       `json:"run"`
	Job       OpenLineageJob       `json:"job"`
	Inputs    []OpenLineageDataset `json:"inputs"`
	Outputs   []OpenLineageDataset `json:"outputs"`
	Producer  string               `json:"producer"`
	SchemaURL string               `json:"schemaURL"`
}

type OpenLineageRun struct {
	RunID  string                     `json:"runId"`
	Facets map[string]json.RawMessage `json:"facets"`
}

type OpenLineageJob struct {
	Namespace string                     `json:"namespace"`
	Name      string                     `json:"name"`
	Facets    map[string]json.RawMessage `json:"facets"`
}

type OpenLineageDataset struct {
	Namespace string                   `json:"namespace"`
	Name      string                   `json:"name"`
	Facets    OpenLineageDatasetFacets `json:"facets"`
}

type OpenLineageDatasetFacets struct {
	Schema OpenLineageSchemaDatasetFacet `json:"schema"`

	// ColumnLineage is present on output datasets whose columns were derived
	// from a named input. Omitted rather than emitted empty: an empty facet
	// asserts "no column lineage", which is a different claim from "not
	// computed for this run".
	ColumnLineage *OpenLineageColumnLineageFacet `json:"columnLineage,omitempty"`
}

type OpenLineageSchemaDatasetFacet struct {
	Producer  string             `json:"_producer"`
	SchemaURL string             `json:"_schemaURL"`
	Fields    []OpenLineageField `json:"fields"`
}

type OpenLineageField struct {
	Name string `json:"name"`
	Type string `json:"type,omitempty"`
}

type Bundle struct {
	SchemaVersion string `json:"schema_version"`
	ProjectID     string `json:"project_id"`
	DatasetID     string `json:"dataset_id"`
	NativeRunID   string `json:"native_run_id"`
	BusinessDate  string `json:"business_date,omitempty"`
	// Delivery and DQ are additive within schema 1.x: a reader that does not
	// know them passes them through.
	Delivery          *Delivery             `json:"delivery,omitempty"`
	DQ                []DQResult            `json:"dq,omitempty"`
	Artifacts         []Artifact            `json:"artifacts"`
	DatasetVersions   []DatasetVersion      `json:"dataset_versions"`
	EvidenceEvents    []EvidenceEvent       `json:"evidence_events"`
	OpenLineageEvents []OpenLineageRunEvent `json:"openlineage_events"`
}

func Write(path string, context *Context, run Run) error {
	if err := context.Validate(); err != nil {
		return err
	}
	bundle := Bundle{
		SchemaVersion: BundleSchemaVersion,
		ProjectID:     context.ProjectID,
		DatasetID:     context.DatasetID,
		NativeRunID:   run.NativeRunID,
		BusinessDate:  run.BusinessDate,
		Delivery:      run.Delivery,
		DQ:            run.DQ,
		Artifacts:     []Artifact{}, DatasetVersions: []DatasetVersion{}, EvidenceEvents: []EvidenceEvent{},
		OpenLineageEvents: openLineageEvents(context, run),
	}

	runArtifact, err := artifactForFile(context, run.NativeRunID+":run-manifest", "run_manifest", run.RunManifestPath, run)
	if err != nil {
		return err
	}
	bundle.Artifacts = append(bundle.Artifacts, runArtifact)

	datasetVersionID := run.NativeRunID + ":dataset"
	if run.Outcome == "succeeded" {
		bundle.DatasetVersions = append(bundle.DatasetVersions, DatasetVersion{
			DatasetVersionID: datasetVersionID, TenantID: context.TenantID,
			ProducerRunID: run.NativeRunID, SchemaFingerprint: run.SchemaFingerprint,
			DefinitionVersion: context.DefinitionVersion, CreatedAt: runArtifact.CreatedAt,
		})
	}

	for _, step := range run.Steps {
		event := eventForStep(context, run.NativeRunID, step)
		if step.ManifestPath != "" {
			artifactID := run.NativeRunID + ":" + step.Name + "-manifest"
			artifact, err := artifactForFile(context, artifactID, step.Name+"_manifest", step.ManifestPath, run)
			if err != nil {
				return err
			}
			bundle.Artifacts = append(bundle.Artifacts, artifact)
			event.OutputArtifactIDs = append(event.OutputArtifactIDs, artifactID)
			event.NativeManifestArtifactID = artifactID
		}
		if step.Name == "ingest" && run.Outcome == "succeeded" {
			event.ProducedDatasetVersionIDs = append(event.ProducedDatasetVersionIDs, datasetVersionID)
			event.OutputArtifactIDs = append(event.OutputArtifactIDs, runArtifact.ArtifactID)
		}
		bundle.EvidenceEvents = append(bundle.EvidenceEvents, event)
	}

	data, err := json.MarshalIndent(bundle, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o750); err != nil {
		return err
	}
	return os.WriteFile(path, append(data, '\n'), 0o640) // #nosec G306 -- bundle at -evidence-out (the Orchestra agent's collection path) or <run dir>/artio-orchestra-evidence.json: ids, digests and lineage, no credential; 0640 so the agent's group can collect it
}

func openLineageEvents(context *Context, run Run) []OpenLineageRunEvent {
	if run.OpenLineageRunID == "" || run.JobName == "" {
		return []OpenLineageRunEvent{}
	}
	producer := openLineageProducerNamespace + context.ComponentVersion
	inputs := openLineageDatasets(run.Inputs, producer)
	outputs := openLineageDatasets(run.Outputs, producer)
	attachColumnLineage(outputs, run, producer)
	// The column lineage is contract-derived and identical between contract
	// changes, so every run carries a binding to it — fingerprint plus digest —
	// rather than relying on the repetition to mean anything. See runfacets.go.
	var lineageFacet *OpenLineageColumnLineageFacet
	for i := range outputs {
		if outputs[i].Facets.ColumnLineage != nil {
			lineageFacet = outputs[i].Facets.ColumnLineage
			break
		}
	}

	jobFacets := map[string]json.RawMessage{}
	if doc := buildDocumentationJobFacet(producer, run.JobDescription); doc != nil {
		jobFacets["documentation"] = doc
	}

	newEvent := func(eventType, eventTime string) OpenLineageRunEvent {
		runFacets := map[string]json.RawMessage{}
		// The nominal window is the business day when the run has one — a
		// feed read at 00:12 is still yesterday's — and the clock otherwise.
		nominalStart, nominalEnd := run.StartedAt, run.CompletedAt
		if bs, be, ok := businessDayWindow(run.BusinessDate); ok {
			nominalStart, nominalEnd = bs, be
		}
		if f := buildNominalTimeFacet(producer, nominalStart, nominalEnd); f != nil {
			runFacets["nominalTime"] = f
		}
		if f := buildParentRunFacet(producer, run.Parent); f != nil {
			runFacets["parent"] = f
		}
		if lineageFacet != nil {
			runFacets["artioLineage"] = buildArtioLineageFacet(producer, run.SchemaFingerprint, lineageFacet)
		}
		// Only a terminal event can carry a failure reason; a START event that
		// claimed one would be describing something that has not happened.
		if eventType == "FAIL" {
			if f := buildErrorMessageFacet(producer, run.Steps); f != nil {
				runFacets["errorMessage"] = f
			}
		}

		jf := make(map[string]json.RawMessage, len(jobFacets))
		for k, v := range jobFacets {
			jf[k] = v
		}

		return OpenLineageRunEvent{
			EventTime: eventTime, EventType: eventType,
			Run: OpenLineageRun{RunID: run.OpenLineageRunID, Facets: runFacets},
			Job: OpenLineageJob{
				Namespace: "urn:xogta:job:" + context.TenantID + ":" + context.ProjectID,
				Name:      run.JobName, Facets: jf,
			},
			Inputs: inputs, Outputs: outputs, Producer: producer, SchemaURL: OpenLineageSchemaURL,
		}
	}
	terminalType := "COMPLETE"
	if run.Outcome != "succeeded" {
		terminalType = "FAIL"
	}
	return []OpenLineageRunEvent{
		newEvent("START", run.StartedAt),
		newEvent(terminalType, run.CompletedAt),
	}
}

// attachColumnLineage adds the columnLineage facet to each output dataset that
// declared derivations. The default input is the run's sole input where there is
// exactly one, which is the shape of every ingestion run this tool drives; with
// several, each derivation must name its own dataset or it is dropped.
func attachColumnLineage(outputs []OpenLineageDataset, run Run, producer string) {
	var defaultInput LineageDataset
	if len(run.Inputs) == 1 {
		defaultInput = run.Inputs[0]
	}
	for i := range run.Outputs {
		facet := BuildColumnLineage(producer, run.Outputs[i].ColumnDerivations, defaultInput)
		if facet != nil && i < len(outputs) {
			outputs[i].Facets.ColumnLineage = facet
		}
	}
}

func openLineageDatasets(datasets []LineageDataset, producer string) []OpenLineageDataset {
	out := make([]OpenLineageDataset, 0, len(datasets))
	for _, dataset := range datasets {
		fields := make([]OpenLineageField, 0, len(dataset.Fields))
		for _, field := range dataset.Fields {
			fields = append(fields, OpenLineageField{Name: field.Name, Type: field.Type})
		}
		out = append(out, OpenLineageDataset{
			Namespace: dataset.Namespace,
			Name:      dataset.Name,
			Facets: OpenLineageDatasetFacets{Schema: OpenLineageSchemaDatasetFacet{
				Producer: producer, SchemaURL: OpenLineageSchemaFacetURL, Fields: fields,
			}},
		})
	}
	return out
}

func artifactForFile(context *Context, artifactID, kind, path string, run Run) (Artifact, error) {
	data, err := os.ReadFile(path) // #nosec G304 -- path is run.json or a step manifest (extract/transfer/ingest) in this run's directory, set by writeGovernanceBundle; read to digest it into the bundle
	if err != nil {
		return Artifact{}, fmt.Errorf("read governance artifact %s: %w", path, err)
	}
	absolutePath, err := filepath.Abs(path)
	if err != nil {
		return Artifact{}, err
	}
	info, err := os.Stat(path)
	if err != nil {
		return Artifact{}, err
	}
	digest := sha256.Sum256(data)
	return Artifact{
		ArtifactID: artifactID, TenantID: context.TenantID, Kind: kind,
		URI: "file://" + filepath.ToSlash(absolutePath), MediaType: "application/json",
		DigestAlgorithm: "SHA256", DigestValue: hex.EncodeToString(digest[:]),
		ProducerRunID: run.NativeRunID, RetentionClass: context.RetentionClass,
		CreatedAt: info.ModTime().UTC().Format(time.RFC3339Nano), SizeBytes: info.Size(),
		SchemaFingerprint: run.SchemaFingerprint, Classification: context.Classification,
	}, nil
}

// EventForStep is the evidence event for a completed step, exported so the
// live stream emits the same events the bundle will carry rather than a
// parallel vocabulary that could drift from it.
func EventForStep(context *Context, runID string, step Step) EvidenceEvent {
	return eventForStep(context, runID, step)
}

func eventForStep(context *Context, runID string, step Step) EvidenceEvent {
	status := "SUCCEEDED"
	var retryable *bool
	event := EvidenceEvent{
		EventID: runID + ":" + step.Name, TenantID: context.TenantID,
		CorrelationID: context.CorrelationID, CausationID: context.CausationID,
		TraceID: context.TraceID, ComponentName: componentForStep(step.Name),
		ComponentVersion: context.ComponentVersion, NativeRunID: runID,
		EnvironmentID: context.EnvironmentID, IdentityAuditHandle: context.IdentityAuditHandle,
		ContainerImageDigest: context.ContainerImageDigest,
		OperationType:        operationOrIngest(step.Name), InputArtifactIDs: []string{},
		OutputArtifactIDs: []string{}, ConsumedDatasetVersionIDs: []string{},
		ProducedDatasetVersionIDs: []string{}, OccurredAt: step.CompletedAt,
	}
	if step.ExitCode != 0 {
		status = "FAILED"
		value := true
		retryable = &value
		event.ErrorCode = "PARQ_STEP_FAILED"
		event.ErrorCategory = strings.ToUpper(step.Name)
	}
	event.Status = status
	event.Retryable = retryable
	return event
}

// Artio Orchestra's OperationType enum (schemas/governance/evidence_event.avsc),
// the values artio-run emits. Orchestra's importer builds each event's
// operation_type with OperationType(value) and quarantines the whole outcome,
// signed bundle and all, on a value outside the enum.
const (
	OperationExtract  = "EXTRACT"
	OperationTransfer = "TRANSFER"
	OperationIngest   = "INGEST"
)

// OperationForStep is the Orchestra operation type for a step artio-run
// records, and whether the step is one it knows.
//
// Every step name artio-run produces is listed here explicitly. The step name
// is not uppercased into an operation type: a catalogs_also step is named
// "ingest:<name>" so that its event and manifest ids are its own, and
// "INGEST:<NAME>" is not an operation Orchestra knows. Which catalog a step
// delivered to stays in the event's event_id (<run>:<step>), its manifest
// artifact id and, on failure, its error_category; the evidence event has no
// free field for it.
//
//	extract             EXTRACT   artio-extract reads the source
//	transfer            TRANSFER  artio-ship moves the landed files
//	ingest              INGEST    artio-load commits to the primary catalog
//	ingest:<name>       INGEST    artio-load commits to a catalogs_also catalog
//	replay:destination  INGEST    an unfinished batch re-offered to the primary
//	replay:<name>       INGEST    the same, to a catalogs_also catalog
//	run                 INGEST    the run as a whole (live stream only); artio-run
//	                              is an ingestion pipeline end to end
func OperationForStep(name string) (string, bool) {
	switch {
	case name == "extract":
		return OperationExtract, true
	case name == "transfer":
		return OperationTransfer, true
	case name == "ingest", isNamedStep(name, "ingest:"):
		return OperationIngest, true
	case isNamedStep(name, "replay:"):
		return OperationIngest, true
	case name == runStepName:
		return OperationIngest, true
	default:
		return "", false
	}
}

// runStepName is the step name the live stream's whole-run events use.
const runStepName = "run"

func isNamedStep(name, prefix string) bool {
	return strings.HasPrefix(name, prefix) && len(name) > len(prefix)
}

// operationOrIngest keeps an event valid for a step OperationForStep has not
// been taught: artio-run is an ingestion component, and an event Orchestra
// can import is worth more than one that gets the whole bundle quarantined.
// The tests hold every step the runner produces to the explicit list.
func operationOrIngest(name string) string {
	if operation, ok := OperationForStep(name); ok {
		return operation
	}
	return OperationIngest
}

func componentForStep(name string) string {
	switch {
	case name == "extract":
		return "artio-extract"
	case name == "transfer":
		return "artio-ship"
	case name == "ingest", isNamedStep(name, "ingest:"), isNamedStep(name, "replay:"):
		return "artio-load"
	default:
		return "artio-run"
	}
}
