package reverse

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/csv"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-run/internal/runstate"
)

// Options for a reverse run.
type Options struct {
	StateDir        string
	BinDir          string
	CatalogsFile    string
	ConnectionsFile string
	// Egress is the run's -egress; in reverse it can only tighten.
	Egress       string
	TokenFile    string
	BusinessDate string
	// Orchestra is the Artio Orchestra execution context file, recorded as
	// given.
	OrchestraContext string
	Log              *slog.Logger
}

// Checked is what validate established before any row is read.
type Checked struct {
	Egress   EgressDecision `json:"egress"`
	Identity *Identity      `json:"identity,omitempty"`
	Grants   []Grant        `json:"grants,omitempty"`
}

// Validate checks the contract against its environment: egress in reverse
// (and, for a Kafka destination, records its transport), then the grants.
// With no workload token the grants are not asked for, and Checked.Grants
// is empty; Run always asks.
func Validate(ctx context.Context, c *Contract, opts Options, requireGrants bool) (*Checked, error) {
	if opts.ConnectionsFile == "" {
		return nil, fmt.Errorf("a reverse contract needs the connections file its destination is named in (-connections-file or $%s)", ConnectionsFileEnv)
	}
	conns, err := LoadConnections(opts.ConnectionsFile)
	if err != nil {
		return nil, err
	}
	dec, err := c.Egress(conns, opts.Egress)
	if err != nil {
		return nil, err
	}
	if err := c.CheckEgress(dec); err != nil {
		return &Checked{Egress: dec}, err
	}
	if err := c.CheckTransport(conns, &dec); err != nil {
		return &Checked{Egress: dec}, err
	}
	out := &Checked{Egress: dec}
	if c.Sealed != nil {
		if dec.Driver != "file" || !localDir(dec.BaseDir) {
			return out, errors.New("sealed_export: the sealed file is written to a local directory connection (driver file)")
		}
		if _, err := readRecipientKey(c.Sealed.RecipientKey); err != nil {
			return out, err
		}
	}
	vaults, err := VaultsFromEnv(opts.TokenFile)
	if err != nil {
		return out, err
	}
	if vaults.TokenFile == "" && !requireGrants {
		return out, nil
	}
	id, err := vaults.Identity()
	if err != nil {
		return out, err
	}
	out.Identity = &id
	for _, col := range c.Columns {
		if col.Reveal == nil {
			continue
		}
		g, err := vaults.Check(ctx, c.Purpose, c.GrantColumn(col), col)
		if err != nil {
			return out, err
		}
		out.Grants = append(out.Grants, g)
	}
	return out, nil
}

// Manifest is a reverse run's run.json.
type Manifest struct {
	Tool string `json:"tool"`

	// Proxy is the outbound HTTP(S) proxy this run used (HTTPS_PROXY), with
	// any credentials replaced by REDACTED; null when it connected directly.
	// Through a proxy the address actually connected to is the proxy's
	// choice, so the record says one was there.
	Proxy *string `json:"proxy"`

	Kind         string            `json:"kind"`
	RunID        string            `json:"native_run_id"`
	Contract     string            `json:"contract"`
	ContractSHA  string            `json:"contract_sha256"`
	Labels       map[string]string `json:"labels,omitempty"`
	StartedAt    string            `json:"started_at"`
	CompletedAt  string            `json:"completed_at,omitempty"`
	Outcome      string            `json:"outcome"`
	Failure      string            `json:"failure,omitempty"`
	BusinessDate string            `json:"business_date,omitempty"`
	Orchestra    json.RawMessage   `json:"artio_orchestra,omitempty"`

	// Who asked, why, under which grants: the identity the vault saw and
	// the grant each column was checked against.
	Principal *Identity `json:"identity,omitempty"`
	Purpose   string    `json:"purpose"`
	Grants    []Grant   `json:"grants,omitempty"`

	Source      SourceRecord      `json:"source"`
	Columns     []ColumnRecord    `json:"columns"`
	Destination DestinationRecord `json:"destination"`
	Sealed      *SealedRecord     `json:"sealed_export,omitempty"`
	Rows        RowsRecord        `json:"rows"`
	Steps       []StepRecord      `json:"steps"`
	// AuditJoin says how an auditor joins this run to the vaults' reveal
	// lines: by these request ids (one per vault request) and by the engine
	// run ids, which the vaults record as query_id.
	AuditJoin AuditJoin `json:"audit_join"`
	SelfSHA   string    `json:"self_sha256,omitempty"`
}

// SourceRecord is the table read.
type SourceRecord struct {
	Catalog string `json:"catalog"`
	Table   string `json:"table"`
	Filter  string `json:"filter,omitempty"`
}

// ColumnRecord is one delivered column and what revealed it.
type ColumnRecord struct {
	Name        string   `json:"name"`
	Delivered   string   `json:"delivered"` // clear | sealed | as-stored
	Protection  string   `json:"protection,omitempty"`
	Class       string   `json:"class,omitempty"`
	GrantColumn string   `json:"grant_column,omitempty"`
	Grant       string   `json:"grant,omitempty"`
	Requests    int64    `json:"vault_requests,omitempty"`
	Values      int64    `json:"values_revealed,omitempty"`
	RequestIDs  []string `json:"vault_request_ids,omitempty"`
	Truncated   bool     `json:"vault_request_ids_truncated,omitempty"`
	// Refused is the vault's refusal of this column, when there was one.
	Refused *RefusedRecord `json:"refused,omitempty"`
}

// RefusedRecord is a vault refusal, by its audit request id.
type RefusedRecord struct {
	Code      string `json:"code"`
	Status    int    `json:"status,omitempty"`
	Reason    string `json:"reason,omitempty"`
	RequestID string `json:"request_id,omitempty"`
}

// DestinationRecord is where the values went and whether they are there.
type DestinationRecord struct {
	EgressDecision
	Kind      string `json:"kind"`
	Target    string `json:"target"`
	Mode      string `json:"mode,omitempty"`
	Committed bool   `json:"committed"`
}

// SealedRecord is the sealed export.
type SealedRecord struct {
	Refused   *RefusedRecord `json:"refused,omitempty"`
	Recipient string         `json:"recipient"`
	Path      string         `json:"path"`
	Column    string         `json:"column"`
	ExportResult
	Committed bool `json:"committed"`
}

// RowsRecord counts rows.
type RowsRecord struct {
	Read      int64 `json:"read"`
	Delivered int64 `json:"delivered"`
}

// StepRecord is one tool invocation.
type StepRecord struct {
	Name        string   `json:"name"`
	Argv        []string `json:"argv"`
	ExitCode    int      `json:"exit_code"`
	Seconds     float64  `json:"seconds"`
	EngineRunID string   `json:"engine_run_id,omitempty"`
	Result      string   `json:"result,omitempty"`
}

// AuditJoin is the join key set.
type AuditJoin struct {
	VaultRequestIDs []string `json:"vault_request_ids"`
	EngineRunIDs    []string `json:"engine_run_ids"`
	TokenRunID      string   `json:"token_run_id,omitempty"`
}

// saveRunState and inDoubt are how a run writes its record; replaceable so a
// test can end the process right before or after any of them.
var (
	saveRunState = runstate.Save
	inDoubt      = runstate.InDoubt
)

// orchestraIDs reads the dispatch attempt out of the Artio Orchestra context;
// none of a run that has no context, or one that cannot be read, which run.json
// leaves out as well.
func orchestraIDs(path string) (correlationID, attemptID, scheduleInstanceID string) {
	var ids struct {
		CorrelationID      string `json:"correlation_id"`
		AttemptID          string `json:"attempt_id"`
		ScheduleInstanceID string `json:"schedule_instance_id"`
	}
	if path != "" {
		if b, err := os.ReadFile(path); err == nil { // #nosec G304 -- the context file the operator or Orchestra named
			_ = json.Unmarshal(b, &ids)
		}
	}
	return ids.CorrelationID, ids.AttemptID, ids.ScheduleInstanceID
}

// Run executes a reverse pipeline. Everything that can refuse it refuses it
// before a row is read: egress, the grants, the recipient key. Then the
// sealed export (when there is one) is staged beside its final name, the
// delivery runs (artio-etl stages and commits the destination itself), and
// the sealed file is committed last. Any failure leaves nothing at the
// destination under a final name.
func Run(ctx context.Context, c *Contract, contractPath string, opts Options) (err error) {
	if opts.Log == nil {
		opts.Log = slog.Default()
	}
	if opts.StateDir == "" {
		opts.StateDir = "state"
	}
	started, runDir, err := runstate.NewRunDir(filepath.Join(opts.StateDir, c.Name, "runs"), time.Now)
	if err != nil {
		return err
	}
	runID, err := newRunID(started)
	if err != nil {
		return err
	}
	// The run's record comes before anything that can refuse it, and says that
	// nothing was delivered; whoever started the run finds it by the line below
	// (internal/runner has the same).
	state := &runstate.RunState{
		RunID: runID, Contract: c.Name, Kind: runstate.KindReverse, RunDir: runDir, Data: runstate.DataNotCommitted,
		Checkpoint: runstate.CheckpointNotApplicable, Evidence: runstate.EvidenceNotRequested,
	}
	state.OrchestraIDs(orchestraIDs(opts.OrchestraContext))
	if err := saveRunState(runDir, state); err != nil {
		return fmt.Errorf("record the run's state: %w", err)
	}
	fmt.Printf("artio-run: reverse run %s started — %s\n", runID, runDir)
	// Before the first step that writes at the destination the record says
	// that rows may be there. delivering: artio-etl was asked to deliver.
	// delivered: everything the contract names is at the destination. It is
	// not read off err, which is nil in a run that panics, too.
	delivering, delivered, saidInDoubt := false, false, false
	outward := func() error {
		if saidInDoubt {
			return nil
		}
		if err := inDoubt(runDir, *state); err != nil {
			return err
		}
		saidInDoubt = true
		return nil
	}
	defer func() {
		switch {
		case delivered:
			state.Data = runstate.DataCommitted
		case delivering || len(state.FilesMayLieIn) > 0:
			state.Data = runstate.DataIncomplete
		}
		if serr := saveRunState(runDir, state); serr != nil {
			opts.Log.Error("run state not recorded", "error", serr)
			if delivered && err == nil {
				err = fmt.Errorf("the rows were delivered, and the run's state was not recorded: %w", serr)
			}
		}
	}()

	if c.UsesBusinessDate() && opts.BusinessDate == "" {
		return errors.New("this contract uses ${business_date}; give -business-date (Artio Orchestra passes ARTIO_ORCHESTRA_PARAM_BUSINESS_DATE)")
	}
	// The date goes into file paths (destination.path, sealed_export.path),
	// and Orchestra may take it from a sender's control file, so it is a date
	// and nothing else: never a path segment.
	if opts.BusinessDate, err = normalizeBusinessDate(opts.BusinessDate); err != nil {
		return err
	}
	checked, err := Validate(ctx, c, opts, true)
	if err != nil {
		return err
	}
	// Before any connection: a malformed proxy variable is refused, a proxy
	// in use is announced, and run.json records it.
	proxy, err := ProxyStartup()
	if err != nil {
		return err
	}
	log := opts.Log.With("pipeline", c.Name, "run_id", runID)
	if note := checked.Egress.TransportNote; note != "" {
		// Said, not refused: the broker's transport is its owner's policy.
		log.Warn("transport", "transport", checked.Egress.Transport, "note", note)
		fmt.Fprintf(os.Stderr, "artio-run: warning: %s\n", note)
	}
	cSHA, err := fileSHA256(contractPath)
	if err != nil {
		return err
	}
	m := &Manifest{
		Tool: "artio-run", Proxy: proxy, Kind: Kind, RunID: runID, Contract: c.Name, ContractSHA: cSHA, Labels: c.Labels,
		StartedAt: started.Format(time.RFC3339Nano), Outcome: "running", BusinessDate: opts.BusinessDate,
		Principal: checked.Identity, Purpose: c.Purpose, Grants: checked.Grants,
		Source: SourceRecord{Catalog: c.Source.Catalog, Table: c.Source.Table, Filter: c.Source.Filter},
		Destination: DestinationRecord{EgressDecision: checked.Egress, Kind: c.Destination.Kind,
			Target: target(c.Destination), Mode: c.Destination.Mode},
	}
	if checked.Identity != nil {
		m.AuditJoin.TokenRunID = checked.Identity.RunID
	}
	if opts.OrchestraContext != "" {
		if b, rerr := os.ReadFile(opts.OrchestraContext); rerr == nil && json.Valid(b) {
			m.Orchestra = b
		}
	}
	grantOf := map[string]string{}
	for _, g := range checked.Grants {
		grantOf[g.Column] = g.Grant
		if g.RequestID != "" {
			m.AuditJoin.VaultRequestIDs = append(m.AuditJoin.VaultRequestIDs, g.RequestID)
		}
	}
	sealedCols := map[string]bool{}
	for _, col := range c.SealedColumns() {
		sealedCols[col.Name] = true
	}
	for _, col := range c.Columns {
		r := ColumnRecord{Name: col.Name, Delivered: "as-stored"}
		if col.Reveal != nil {
			r.Delivered, r.Protection, r.Class = "clear", col.Reveal.Protection, col.Reveal.Class
			r.GrantColumn, r.Grant = c.GrantColumn(col), grantOf[col.Name]
			if sealedCols[col.Name] {
				r.Delivered = "sealed"
			}
		}
		m.Columns = append(m.Columns, r)
	}

	var sealedPartial, sealedPath string
	var sealedDir *os.Root
	defer func() {
		if sealedPartial != "" {
			if rerr := sealedDir.Remove(sealedPartial); rerr != nil && !errors.Is(rerr, os.ErrNotExist) {
				left := filepath.Join(filepath.Dir(sealedPath), sealedPartial)
				state.FilesMayLieIn = []string{left}
				log.Error("the unfinished sealed file could not be removed", "file", left, "error", rerr)
			}
		}
		if sealedDir != nil {
			_ = sealedDir.Close()
		}
		m.CompletedAt = time.Now().UTC().Format(time.RFC3339Nano)
		if !delivered {
			m.Outcome, m.Failure = "failed", "the run broke off"
			if err != nil {
				m.Failure = err.Error()
			}
			log.Error("reverse run failed", "error", m.Failure)
		} else {
			m.Outcome = "succeeded"
			log.Info("reverse run succeeded", "rows_delivered", m.Rows.Delivered)
		}
		if werr := writeManifest(m, runDir); werr != nil && err == nil {
			err = werr
		}
		fmt.Printf("artio-run: reverse run %s %s — %s\n", runID, m.Outcome, filepath.Join(runDir, "run.json"))
	}()

	params := map[string]string{}
	if opts.BusinessDate != "" {
		params["business_date"] = opts.BusinessDate
	}

	// The sealed export first: it is the step most likely to be refused (it
	// needs two approvers on the grant above the vault's threshold), and it
	// writes only ciphertext, staged beside its final name.
	if c.Sealed != nil {
		col := c.SealedColumns()[0]
		tokDir := filepath.Join(runDir, "tokens")
		res, step, err := runETL(ctx, opts, runDir, "tokens", c.TokensDocument(col), params,
			[]string{"--warehouse", tokDir, "--format", "csv"})
		m.Steps = append(m.Steps, step)
		if res != nil {
			m.AuditJoin.EngineRunIDs = append(m.AuditJoin.EngineRunIDs, res.RunID)
		}
		if err != nil {
			return err
		}
		tokens, err := readTokens(tokDir, col.Name)
		if err != nil {
			return err
		}
		key, err := readRecipientKey(c.Sealed.RecipientKey)
		if err != nil {
			return err
		}
		if err := outward(); err != nil {
			return err
		}
		rel := filepath.FromSlash(expand(c.Sealed.Path, params))
		final := filepath.Join(checked.Egress.BaseDir, rel)
		var name string
		sealedDir, name, err = openBeneath(checked.Egress.BaseDir, rel)
		if err != nil {
			return fmt.Errorf("sealed_export: %w", err)
		}
		if _, serr := sealedDir.Lstat(name); serr == nil {
			return fmt.Errorf("sealed_export: %s already exists; a sealed artifact is never overwritten", final)
		}
		partial := "." + name + ".artio-partial-" + runID
		f, err := sealedDir.OpenFile(partial, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
		if err != nil {
			return err
		}
		sealedPartial, sealedPath = partial, final
		ttl := 0
		if c.Sealed.TTL != "" {
			d, _ := parseTTL(c.Sealed.TTL)
			ttl = int(d.Seconds())
		}
		vaults, err := VaultsFromEnv(opts.TokenFile)
		if err != nil {
			f.Close()
			return err
		}
		exp, xerr := vaults.Export(ctx, c.Purpose, c.GrantColumn(col), col.Reveal.Class, runID, tokens,
			c.Sealed.Recipient, key, ttl, f)
		if exp.RequestID != "" {
			m.AuditJoin.VaultRequestIDs = append(m.AuditJoin.VaultRequestIDs, exp.RequestID)
		}
		if xerr == nil {
			xerr = f.Sync()
		}
		if cerr := f.Close(); xerr == nil {
			xerr = cerr
		}
		m.Sealed = &SealedRecord{Recipient: c.Sealed.Recipient, Path: final, Column: col.Name, ExportResult: exp}
		var ref *Refusal
		if errors.As(xerr, &ref) {
			m.Sealed.Refused = &RefusedRecord{Code: "EXPORT_REFUSED", Status: ref.Status, Reason: ref.Reason, RequestID: ref.RequestID}
		}
		if xerr != nil {
			return xerr
		}
		log.Info("sealed export staged", "tokens", exp.Tokens, "bytes", exp.Bytes, "vault_request_id", exp.RequestID)
	}

	// The delivery: artio-etl reads, reveals and writes to the destination's
	// staging, and commits only when every row is there.
	if err := outward(); err != nil {
		return err
	}
	delivering = true
	res, step, err := runETL(ctx, opts, runDir, "deliver", c.DeliveryDocument(), params, nil)
	m.Steps = append(m.Steps, step)
	if res != nil {
		m.AuditJoin.EngineRunIDs = append(m.AuditJoin.EngineRunIDs, res.RunID)
		for name, n := range res.RowsRead {
			_ = name
			m.Rows.Read += n
		}
		for _, d := range res.Deliveries {
			if d.Status == "committed" {
				m.Rows.Delivered += d.RowCount
			}
		}
		for _, rv := range res.Reveals {
			for i := range m.Columns {
				if m.Columns[i].Name == rv.Name {
					m.Columns[i].Requests += rv.Requests
					m.Columns[i].Values += rv.Values
					m.Columns[i].RequestIDs = append(m.Columns[i].RequestIDs, rv.RequestIDs...)
					m.Columns[i].Truncated = m.Columns[i].Truncated || rv.Truncated
				}
			}
			m.AuditJoin.VaultRequestIDs = append(m.AuditJoin.VaultRequestIDs, rv.RequestIDs...)
			// Refused requests are audited too, each under its own id;
			// several batches can be refused at once.
			refused := rv.Refused
			if f := rv.Failure; f != nil && f.RequestID != "" && !slices.Contains(refused, f.RequestID) {
				refused = append(refused, f.RequestID)
			}
			m.AuditJoin.VaultRequestIDs = append(m.AuditJoin.VaultRequestIDs, refused...)
			if f := rv.Failure; f != nil && f.RequestID != "" {
				for i := range m.Columns {
					if m.Columns[i].Name == rv.Name {
						m.Columns[i].Refused = &RefusedRecord{Code: f.Code, Status: f.Status, Reason: f.Reason, RequestID: f.RequestID}
					}
				}
			}
		}
	}
	if err != nil {
		return err
	}
	// The engine says what it committed; a run that exits 0 without a
	// committed delivery has not delivered.
	if len(res.Deliveries) != 1 || res.Deliveries[0].Status != "committed" {
		return errors.New("step deliver: artio-etl reported no committed delivery")
	}
	m.Destination.Committed = true

	if c.Sealed != nil {
		// No clobber: link then remove, so a file that appeared meanwhile is
		// never replaced.
		if err := sealedDir.Link(sealedPartial, filepath.Base(m.Sealed.Path)); err != nil {
			return fmt.Errorf("sealed_export: committing %s: %w (the data was delivered; the sealed file was not)", m.Sealed.Path, err)
		}
		m.Sealed.Committed = true
	}
	delivered = true
	return nil
}

// etlResult is the part of artio-etl's run result read here.
type etlResult struct {
	RunID      string           `json:"runId"`
	Status     string           `json:"status"`
	RowsRead   map[string]int64 `json:"rowsRead"`
	Deliveries []struct {
		Kind        string `json:"kind"`
		Destination string `json:"destination"`
		RowCount    int64  `json:"rowCount"`
		Status      string `json:"status"`
	} `json:"deliveries"`
	Reveals []struct {
		Name       string   `json:"name"`
		Column     string   `json:"column"`
		Requests   int64    `json:"requests"`
		Values     int64    `json:"values"`
		RequestIDs []string `json:"requestIds"`
		Truncated  bool     `json:"requestIdsTruncated"`
		Refused    []string `json:"refusedRequestIds"`
		Failure    *struct {
			Code      string `json:"code"`
			Status    int    `json:"status"`
			Reason    string `json:"reason"`
			RequestID string `json:"requestId"`
		} `json:"failure"`
	} `json:"reveals"`
	Error *struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	} `json:"error"`
}

func runETL(ctx context.Context, opts Options, runDir, name string, doc etlDoc, params map[string]string, extra []string) (*etlResult, StepRecord, error) {
	docPath := filepath.Join(runDir, name+".pipeline.json")
	step := StepRecord{Name: name}
	b, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return nil, step, err
	}
	if err := os.WriteFile(docPath, append(b, '\n'), 0o600); err != nil {
		return nil, step, err
	}
	bin := "artio-etl"
	if opts.BinDir != "" {
		bin = filepath.Join(opts.BinDir, "artio-etl")
	}
	argv := []string{"run", "--file", docPath, "--manifest-dir", filepath.Join(runDir, "etl")}
	if opts.CatalogsFile != "" {
		argv = append(argv, "--catalogs-file", opts.CatalogsFile)
	}
	if opts.ConnectionsFile != "" {
		argv = append(argv, "--connections-file", opts.ConnectionsFile)
	}
	keys := make([]string, 0, len(params))
	for k := range params {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		argv = append(argv, "--param", k+"="+params[k])
	}
	argv = append(argv, extra...)
	step.Argv = append([]string{bin}, argv...)
	start := time.Now()
	cmd := exec.CommandContext(ctx, bin, argv...) // #nosec G204 -- bin is artio-etl under -bin-dir or on PATH; argv is --flag value pairs (--param k=v as one argument) plus fixed --warehouse/--format, no shell
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = os.Stderr
	// artio-etl applies the same egress rule to the document (artio-etl
	// internal/egress); it is given this run's egress, so a -egress that
	// differs from the inherited $ARTIO_EGRESS cannot make the engine
	// answer differently from the check above. The last value wins.
	env := append(os.Environ(), EgressEnv+"="+opts.Egress)
	if opts.TokenFile != "" {
		env = append(env, EnvTokenFile+"="+opts.TokenFile)
	}
	cmd.Env = env
	runErr := cmd.Run()
	step.Seconds = time.Since(start).Seconds()
	if ee, ok := runErr.(*exec.ExitError); ok {
		step.ExitCode = ee.ExitCode()
	} else if runErr != nil {
		step.ExitCode = -1
	}
	resultPath := filepath.Join(runDir, name+".result.json")
	_ = os.WriteFile(resultPath, out.Bytes(), 0o600)
	step.Result = resultPath
	var res etlResult
	if jerr := json.Unmarshal(out.Bytes(), &res); jerr != nil {
		if runErr != nil {
			return nil, step, fmt.Errorf("step %s: artio-etl failed (exit %d) without a result", name, step.ExitCode)
		}
		return nil, step, fmt.Errorf("step %s: artio-etl's result is not JSON: %v", name, jerr)
	}
	step.EngineRunID = res.RunID
	if runErr != nil || res.Status == "failed" {
		msg := fmt.Sprintf("exit %d", step.ExitCode)
		if res.Error != nil {
			msg = res.Error.Code + ": " + res.Error.Message
		}
		if res.Error != nil && strings.Contains(res.Error.Message, "reason bulk") {
			msg += " — above the vault's per-run threshold, card numbers are delivered through sealed_export"
		}
		return &res, step, fmt.Errorf("step %s: %s", name, msg)
	}
	return &res, step, nil
}

// readTokens reads the token column the tokens step wrote, distinct.
func readTokens(dir, column string) ([]string, error) {
	var files []string
	_ = filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() && strings.HasSuffix(p, ".csv") {
			files = append(files, p)
		}
		return nil
	})
	if len(files) == 0 {
		return nil, errors.New("sealed_export: the tokens step wrote no file")
	}
	sort.Strings(files)
	seen := map[string]bool{}
	var out []string
	for _, p := range files {
		f, err := os.Open(p) // #nosec G304 -- p is a .csv the tokens step wrote under <run dir>/tokens (WalkDir); read only for the token column
		if err != nil {
			return nil, err
		}
		r := csv.NewReader(bufio.NewReader(f))
		header, err := r.Read()
		if err != nil {
			f.Close()
			if errors.Is(err, io.EOF) {
				continue
			}
			return nil, err
		}
		at := -1
		for i, h := range header {
			if h == column {
				at = i
			}
		}
		if at < 0 {
			f.Close()
			return nil, fmt.Errorf("sealed_export: the tokens file has no %q column", column)
		}
		for {
			rec, err := r.Read()
			if errors.Is(err, io.EOF) {
				break
			}
			if err != nil {
				f.Close()
				return nil, err
			}
			t := rec[at]
			if t != "" && !seen[t] {
				seen[t] = true
				out = append(out, t)
			}
		}
		f.Close()
	}
	if len(out) == 0 {
		return nil, errors.New("sealed_export: the source holds no card tokens for this run")
	}
	return out, nil
}

// readRecipientKey reads an MLKEM768-X25519 public key, raw (1,216 bytes)
// or hex, and returns it as hex for the export request.
func readRecipientKey(path string) (string, error) {
	b, err := os.ReadFile(path) // #nosec G304 -- path is the contract's sealed_export.recipient_key, customer-authored config (artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); read only as a public key
	if err != nil {
		return "", fmt.Errorf("sealed_export.recipient_key: %w", err)
	}
	const raw = 1216
	if len(b) == raw {
		return hex.EncodeToString(b), nil
	}
	s := strings.TrimSpace(string(b))
	if d, err := hex.DecodeString(s); err == nil && len(d) == raw {
		return s, nil
	}
	return "", fmt.Errorf("sealed_export.recipient_key %s: not an MLKEM768-X25519 public key (1,216 bytes, raw or hex)", path)
}

func parseTTL(s string) (time.Duration, error) {
	d, err := time.ParseDuration(s)
	if err != nil || d <= 0 {
		return 0, fmt.Errorf("%q is not a positive duration", s)
	}
	return d, nil
}

// normalizeBusinessDate accepts YYYY-MM-DD or YYYYMMDD, as the forward runs
// do, and returns YYYY-MM-DD; empty stays empty.
func normalizeBusinessDate(value string) (string, error) {
	value = strings.TrimSpace(value)
	if value == "" {
		return "", nil
	}
	for _, layout := range []string{"2006-01-02", "20060102"} {
		if t, err := time.Parse(layout, value); err == nil {
			return t.Format("2006-01-02"), nil
		}
	}
	return "", fmt.Errorf("-business-date %q is not YYYY-MM-DD", value)
}

func expand(s string, params map[string]string) string {
	return paramRE.ReplaceAllStringFunc(s, func(m string) string {
		k := m[2 : len(m)-1]
		if v, ok := params[k]; ok {
			return v
		}
		return m
	})
}

func target(d Destination) string {
	switch d.Kind {
	case "database":
		return d.Table
	case "file":
		return d.Path
	}
	return d.Topic
}

func writeManifest(m *Manifest, runDir string) error {
	m.SelfSHA = ""
	pre, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	sum := sha256.Sum256(pre)
	m.SelfSHA = "sha256:" + hex.EncodeToString(sum[:])
	final, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(runDir, "run.json"), append(final, '\n'), 0o600)
}

func fileSHA256(path string) (string, error) {
	b, err := os.ReadFile(path) // #nosec G304 -- path is the reverse contract argument; read only to sha256 it for the run manifest
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(b)
	return "sha256:" + hex.EncodeToString(sum[:]), nil
}

// newRunID is a UUIDv7, as the forward runs use.
func newRunID(at time.Time) (string, error) {
	var v [16]byte
	if _, err := rand.Read(v[:]); err != nil {
		return "", err
	}
	ms := at.UTC().UnixMilli()
	for i := 0; i < 6; i++ {
		v[i] = byte(ms >> (40 - 8*i)) // #nosec G115 -- UUIDv7: big-endian packing of the 48-bit millisecond timestamp, one byte at a time
	}
	v[6] = (v[6] & 0x0f) | 0x70
	v[8] = (v[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", v[0:4], v[4:6], v[6:8], v[8:10], v[10:16]), nil
}

type hasher struct{ h hash.Hash }

func newHasher() *hasher                      { return &hasher{h: sha256.New()} }
func (h *hasher) Write(p []byte) (int, error) { return h.h.Write(p) }
func (h *hasher) sum() string                 { return "sha256:" + hex.EncodeToString(h.h.Sum(nil)) }

// openBeneath opens the directory rel's file is in, beneath base, creating
// it, and never through a symbolic link: each element is opened in turn
// without following one (os.Root), and an element that is a link, leading
// outside base or not, is refused. The returned directory is the one the
// file is written in and committed in, by descriptor, whatever its path is
// made to point at afterwards. name is the file's name in it.
func openBeneath(base, rel string) (*os.Root, string, error) {
	// The base is the environment's setting, and made when it is missing.
	if err := os.MkdirAll(base, 0o700); err != nil {
		return nil, "", err
	}
	root, err := os.OpenRoot(base)
	if err != nil {
		return nil, "", err
	}
	defer root.Close()
	dir := filepath.Dir(filepath.Clean(rel))
	walked := ""
	if dir != "." {
		for _, seg := range strings.Split(filepath.ToSlash(dir), "/") {
			walked = filepath.Join(walked, seg)
			info, err := root.Lstat(walked)
			if errors.Is(err, os.ErrNotExist) {
				break
			}
			if err != nil {
				return nil, "", err
			}
			if info.Mode()&os.ModeSymlink != 0 {
				return nil, "", fmt.Errorf("the path's directory %q is a symbolic link; the file is written beneath the connection's base and never through a link", filepath.ToSlash(walked))
			}
		}
		if err := root.MkdirAll(dir, 0o700); err != nil {
			return nil, "", err
		}
	}
	d, err := root.OpenRoot(dir)
	if err != nil {
		return nil, "", err
	}
	return d, filepath.Base(rel), nil
}
