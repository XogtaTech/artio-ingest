// artio-run: contract-driven orchestration for the xogtatech data tools.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"github.com/xogtatech/artio-ingest/artio-obs/version"
	"os"
	"os/signal"
	"path/filepath"
	"sort"
	"syscall"
	"time"

	"github.com/xogtatech/artio-ingest/artio-obs/logx"
	"github.com/xogtatech/artio-ingest/artio-obs/trace"
	"github.com/xogtatech/artio-ingest/artio-secrets/scan"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
	"github.com/xogtatech/artio-ingest/artio-run/internal/governance"
	"github.com/xogtatech/artio-ingest/artio-run/internal/reverse"
	"github.com/xogtatech/artio-ingest/artio-run/internal/runner"
	"github.com/xogtatech/artio-ingest/artio-run/internal/scaffold"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

func usage() {
	fmt.Fprintf(os.Stderr, `artio-run — contract-driven pipeline orchestration

Usage:
  artio-run scaffold -from-manifest <extract.manifest.json> [-name <n>] [-o <dir>]
  artio-run validate <contract.yaml> [-egress protected|permitted]
                    [-connections-file <file>] [-reveal-token-file <file>]   (reverse contracts)
  artio-run scan-secrets <contract.yaml|dir> ...
	artio-run run <contract.yaml> [-incremental] [-state <dir>] [-bin-dir <dir>]
					 [-artio-orchestra-context <context.json>] [-evidence-out <bundle.json>]
					 [-egress protected|permitted]
  artio-run evidence retry <run-dir|run-id> -contract <contract.yaml> [-state <dir>]
					 [-artio-orchestra-context <context.json>] [-evidence-out <bundle.json>]
  artio-run status [-state <dir>]

Exit codes of run:
  0  the run finished: data, checkpoint and evidence
  1  the run failed; run-state.json says whether a destination may show rows
  2  usage
  3  the rows were committed and something after them is pending (checkpoint,
     evidence or archive). Do NOT run the window again or resend the rows;
     finish what is named (evidence: artio-run evidence retry)
`)
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	switch os.Args[1] {
	case "scaffold":
		os.Exit(runScaffold(os.Args[2:]))
	case "scan-secrets":
		os.Exit(runScanSecrets(os.Args[2:]))
	case "archive":
		os.Exit(cmdArchive(os.Args[2:]))
	case "validate":
		os.Exit(runValidate(os.Args[2:]))
	case "run":
		os.Exit(runRun(os.Args[2:]))
	case "status":
		os.Exit(runStatus(os.Args[2:]))
	case "evidence":
		os.Exit(runEvidence(os.Args[2:]))
	case "-version", "--version", "version":
		// An installed binary has to be able to say which build it is. Every
		// manifest this platform wrote recorded tool_version "dev", because
		// the field existed and nothing set it.
		fmt.Println(version.String("artio-run"))
		os.Exit(0)
	case "-h", "--help", "help":
		usage()
		os.Exit(0)
	default:
		fmt.Fprintf(os.Stderr, "unknown command %q\n\n", os.Args[1])
		usage()
		os.Exit(2)
	}
}

func runScaffold(args []string) int {
	fs := flag.NewFlagSet("scaffold", flag.ExitOnError)
	fromManifest := fs.String("from-manifest", "", "artio-extract manifest to scaffold from")
	name := fs.String("name", "", "contract name (default: manifest table label)")
	outDir := fs.String("o", "contracts", "output directory")
	if _, err := parseArgs(fs, args, 0); err != nil {
		return 2
	}
	if *fromManifest == "" {
		fmt.Fprintln(os.Stderr, "scaffold requires -from-manifest (from-source and from-loadcard: roadmap)")
		return 2
	}
	yamlText, err := scaffold.FromManifest(*fromManifest, *name)
	if err != nil {
		fmt.Fprintln(os.Stderr, "scaffold:", err)
		return 1
	}
	if err := os.MkdirAll(*outDir, 0o755); err != nil { // #nosec G301 -- -o (default contracts) is where scaffold writes contract YAML, which holds credentials only by reference; 0755 like any source directory
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	// Derive final name from the generated YAML's name line if -name empty.
	n := *name
	if n == "" {
		for _, line := range []byte(yamlText) {
			_ = line
		}
		// name is always line 2: "name: <n>"
		var scan string
		fmt.Sscanf(yamlText, "contract: 1\nname: %s", &scan)
		n = scan
	}
	path := filepath.Join(*outDir, n+".yaml")
	if _, err := os.Stat(path); err == nil {
		fmt.Fprintf(os.Stderr, "refusing to overwrite existing %s\n", path)
		return 1
	}
	if err := os.WriteFile(path, []byte(yamlText), 0o644); err != nil { // #nosec G306 -- -o/<name>.yaml scaffolded from -from-manifest: layout, TODOs and credential references, never values; existing files are refused; 0644 so it can be reviewed and committed
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	fmt.Printf("artio-run: scaffolded %s (fill the TODOs, then: artio-run validate %s)\n", path, path)
	return 0
}

func runValidate(args []string) int {
	fs := flag.NewFlagSet("validate", flag.ExitOnError)
	allowDelta := fs.Bool("allow-delta", false,
		"accept destination.format delta (only if the toolchain's loader was built with -tags delta)")
	catalogsFile := fs.String("catalogs-file", os.Getenv(contract.CatalogsFileEnv),
		"the catalogs file a contract's named catalog is looked up in, the same one artio-etl reads (default $"+contract.CatalogsFileEnv+")")
	egress := fs.String("egress", os.Getenv(contract.EgressEnv),
		"the destination's egress policy for this run: protected (every classified column leaves protected) or permitted (classified columns may be carried in the clear, for a lake on site); protected stated anywhere wins (default $"+contract.EgressEnv+")")
	connectionsFile := fs.String("connections-file", os.Getenv(reverse.ConnectionsFileEnv),
		"reverse contracts: the connections file the destination is named in, the same one artio-etl reads (default $"+reverse.ConnectionsFileEnv+")")
	revealToken := fs.String("reveal-token-file", os.Getenv(reverse.EnvTokenFile),
		"reverse contracts: the workload identity token the vaults are asked with; without one the grants are not checked (default $"+reverse.EnvTokenFile+")")
	rest, err := parseArgs(fs, args, 1)
	if err != nil {
		return 2
	}
	contract.SetCatalogsFile(*catalogsFile)
	contract.SetEgress(*egress)
	if len(rest) < 1 {
		fmt.Fprintln(os.Stderr, "validate requires a contract path")
		return 2
	}
	caps := contract.DefaultCapabilities()
	if *allowDelta {
		caps.Delta = true
	}
	// A credential in the file is invalid before anything else is: the
	// contract is what gets committed, and a value in it is a leak the
	// moment it is.
	if findings, err := scan.Paths([]string{rest[0]}, nil); err != nil {
		fmt.Fprintln(os.Stderr, "invalid:", err)
		return 1
	} else if len(findings) > 0 {
		for _, f := range findings {
			fmt.Fprintln(os.Stderr, "invalid:", f)
		}
		fmt.Fprintln(os.Stderr, "invalid: a contract holds credential references (env:, file:, vault:, awssm:, azkv:), never values")
		return 1
	}
	if isRev, err := reverse.IsReverse(rest[0]); err != nil {
		fmt.Fprintln(os.Stderr, "invalid:", err)
		return 1
	} else if isRev {
		return validateReverse(rest[0], *catalogsFile, *connectionsFile, *egress, *revealToken)
	}
	c, err := contract.LoadWithCapabilities(rest[0], caps)
	if err == nil {
		err = contract.CheckName(c.Name)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "invalid:", err)
		return 1
	}
	// A valid contract is not yet one its destination admits; validate says
	// both, so a refusal is met here and not after a run has been scheduled.
	if err := c.CheckEgress(); err != nil {
		fmt.Fprintln(os.Stderr, "refused:", err)
		return 1
	}
	egressPolicy, _ := c.Egress()
	fmt.Printf("valid: %s\n  flow: %s\n  load: %s\n  fields: %d\n  fingerprint: %s\n  egress: %s (%s)\n",
		c.Name, c.Flow(), c.Destination.Load.Mode, len(c.Schema.Fields), c.Fingerprint(),
		egressPolicy.Policy, egressPolicy.Source)
	if len(egressPolicy.Destinations) > 1 {
		for _, d := range egressPolicy.Destinations {
			fmt.Printf("    %s %s: %s (%s)\n", d.Destination, d.Location, d.Policy, d.Source)
		}
	}
	for _, t := range c.UnverifiedCatalogs() {
		fmt.Printf("  warning: %s\n", t.Warning())
	}
	return 0
}

// runScanSecrets reports credentials written into contracts. Exit 1 when
// any are found, so it can gate a commit.
func runScanSecrets(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "scan-secrets requires at least one contract path or directory")
		return 2
	}
	findings, err := scan.Paths(args, nil)
	if err != nil {
		fmt.Fprintln(os.Stderr, "scan-secrets:", err)
		return 2
	}
	for _, f := range findings {
		fmt.Println(f)
	}
	if len(findings) > 0 {
		fmt.Fprintf(os.Stderr, "scan-secrets: %d credential(s) found; a contract holds references, never values\n", len(findings))
		return 1
	}
	fmt.Println("scan-secrets: clean")
	return 0
}

func runRun(args []string) int {
	fs := flag.NewFlagSet("run", flag.ExitOnError)
	incr := fs.Bool("incremental", false, "watermark continuation from the latest run")
	sourceFile := fs.String("source-file", "",
		"for a file source: the file to read on this run, in place of the contract's path or landing pattern")
	businessDate := fs.String("business-date", firstEnv("ARTIO_ORCHESTRA_PARAM_BUSINESS_DATE", "ARTIO_ORCHESTRA_PARAM_EFFECTIVE_DATE"),
		"the day the data is for, YYYY-MM-DD, resolved as ${run.business_date} (default $ARTIO_ORCHESTRA_PARAM_BUSINESS_DATE, then $ARTIO_ORCHESTRA_PARAM_EFFECTIVE_DATE; a control file's business_date wins)")
	markerPath := fs.String("marker", os.Getenv("ARTIO_ORCHESTRA_MARKER_FILE"),
		"the JSON control file that released this run (default $ARTIO_ORCHESTRA_MARKER_FILE): its data_file is the source; its records, bytes and digests (sha256, md5, sha1, crc32) are reconciled and recorded")
	stateDir := fs.String("state", "state", "state directory")
	binDir := fs.String("bin-dir", "", "directory holding artio-extract/artio-ship/artio-load (default: PATH)")
	artioOrchestraContextPath := fs.String("artio-orchestra-context", "", "Artio Orchestra execution context JSON")
	lineageURL := fs.String("openlineage-url", os.Getenv("OPENLINEAGE_URL"),
		"OpenLineage collector, e.g. http://localhost:5051 (default $OPENLINEAGE_URL)")
	evidenceOut := fs.String("evidence-out", "", "Artio Orchestra evidence bundle path (default: run directory)")
	eventsOut := fs.String("events-out", "",
		"stream evidence events as they happen, one JSON object per line (default: none)")
	allowDelta := fs.Bool("allow-delta", false,
		"accept destination.format delta (only if the loader binary was built with -tags delta)")
	env := fs.String("env", os.Getenv("ARTIO_ENV"),
		"environment whose paths to use, from the contract's paths block (default $ARTIO_ENV; a name with no entry uses the authored paths)")
	metricsPush := fs.String("metrics-push", os.Getenv("ARTIO_PUSHGATEWAY"),
		"Prometheus Pushgateway base URL to push the run's metrics to (default $ARTIO_PUSHGATEWAY); "+
			"the metrics are always written to <run dir>/metrics.prom")
	catalogsFile := fs.String("catalogs-file", os.Getenv(contract.CatalogsFileEnv),
		"the catalogs file a contract's named catalog is looked up in, the same one artio-etl reads (default $"+contract.CatalogsFileEnv+")")
	// A contract's env:NAME is read from NAME_FILE; the plain variable only
	// under -allow-env-secrets (secretenv).
	egress := fs.String("egress", os.Getenv(contract.EgressEnv),
		"the destination's egress policy for this run: protected (every classified column leaves protected) or permitted (classified columns may be carried in the clear, for a lake on site); protected stated anywhere wins (default $"+contract.EgressEnv+")")
	connectionsFile := fs.String("connections-file", os.Getenv(reverse.ConnectionsFileEnv),
		"reverse contracts: the connections file the destination is named in (default $"+reverse.ConnectionsFileEnv+")")
	revealToken := fs.String("reveal-token-file", os.Getenv(reverse.EnvTokenFile),
		"reverse contracts: the run's workload identity token (default $"+reverse.EnvTokenFile+"; Artio Orchestra sets it)")
	applySecretMode := secretenv.AddFlags(fs)
	rest, err := parseArgs(fs, args, 1)
	if err != nil {
		return 2
	}
	if len(rest) < 1 {
		fmt.Fprintln(os.Stderr, "run requires a contract path")
		return 2
	}
	contractPath := rest[0]
	contract.SetCatalogsFile(*catalogsFile)
	if err := applySecretMode(); err != nil {
		fmt.Fprintln(os.Stderr, "run:", err)
		return 2
	}
	if isRev, err := reverse.IsReverse(contractPath); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	} else if isRev {
		return runReverse(contractPath, reverse.Options{
			StateDir: *stateDir, BinDir: *binDir, CatalogsFile: *catalogsFile, ConnectionsFile: *connectionsFile,
			Egress: *egress, TokenFile: *revealToken, BusinessDate: *businessDate,
			OrchestraContext: *artioOrchestraContextPath,
		})
	}
	// After the second parse, so -egress after the contract path counts too.
	contract.SetEgress(*egress)
	caps := contract.DefaultCapabilities()
	if *allowDelta {
		caps.Delta = true
	}
	c, err := contract.LoadForWithCapabilities(contractPath, *env, caps)
	if err == nil && c.EnvironmentNotice != "" {
		fmt.Fprintln(os.Stderr, "artio-run:", c.EnvironmentNotice)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	// Logs are JSON to stderr, traces go wherever OTEL_EXPORTER_OTLP_ENDPOINT
	// says, and both are silent when nothing is configured.
	log := logx.FromEnv("artio-run")
	tracer, terr := trace.FromEnv("artio-run")
	if terr != nil && !errors.Is(terr, trace.ErrNoEndpoint) {
		log.Warn("tracing is off", "error", terr)
	}
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := tracer.Shutdown(ctx); err != nil {
			log.Warn("flushing traces", "error", err)
		}
	}()

	var artioOrchestraContext *governance.Context
	if *artioOrchestraContextPath != "" {
		artioOrchestraContext, err = governance.LoadContext(*artioOrchestraContextPath)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 2
		}
		// Before anything moves: the build the job was registered for, when
		// its context pins one, has to be the one running.
		if artioOrchestraContext.RunnerDigest != "" {
			exe, err := os.Executable()
			if err == nil {
				exe, err = filepath.EvalSymlinks(exe)
			}
			if err == nil {
				err = artioOrchestraContext.VerifyRunner(exe)
			}
			if err != nil {
				fmt.Fprintln(os.Stderr, "run:", err)
				return 2
			}
		}
	} else if *evidenceOut != "" {
		fmt.Fprintln(os.Stderr, "-evidence-out requires -artio-orchestra-context")
		return 2
	}
	if err := runner.Run(c, contractPath, runner.Options{
		StateDir: *stateDir, BinDir: *binDir, Incremental: *incr, SourceFile: *sourceFile, MarkerPath: *markerPath, BusinessDate: *businessDate,
		Orchestra: artioOrchestraContext, EvidenceOut: *evidenceOut, EventsOut: *eventsOut,
		LineageURL: *lineageURL,
		Log:        log, Tracer: tracer, MetricsPush: *metricsPush,
	}); err != nil {
		var committed *runner.CommittedError
		if errors.As(err, &committed) {
			return reportCommitted(committed.State, contractPath)
		}
		fmt.Fprintln(os.Stderr, "run failed:", err)
		return 1
	}
	return 0
}

// exitCommitted is the exit code of a run whose rows are in the destination
// and that has something left to record. Distinct from 1 so that nothing
// acting on exit codes alone retries it: a retry sends the rows again.
const exitCommitted = 3

// reportCommitted says, to a person and to whatever reads stderr, that the
// rows landed and what is left — and returns the exit code that says so.
func reportCommitted(st runner.RunState, contractPath string) int {
	if st.RowsMustNotBeResent {
		fmt.Fprintf(os.Stderr, "run committed: %s — the rows are in the destination. DO NOT RESEND THEM.\n", st.RunID)
	} else {
		fmt.Fprintf(os.Stderr, "run finished its data: %s — nothing was sent; something after it is pending.\n", st.RunID)
	}
	fmt.Fprintf(os.Stderr, "  data: %s, checkpoint: %s, evidence: %s\n", st.Data, st.Checkpoint, st.Evidence)
	if st.CheckpointError != "" {
		fmt.Fprintf(os.Stderr, "  checkpoint: %s\n", st.CheckpointError)
	}
	if st.EvidenceError != "" {
		fmt.Fprintf(os.Stderr, "  evidence: %s\n", st.EvidenceError)
	}
	if st.ArchiveError != "" {
		fmt.Fprintf(os.Stderr, "  archive: %s\n", st.ArchiveError)
	}
	if st.Evidence == runner.EvidenceFailed || st.Evidence == runner.EvidencePending {
		fmt.Fprintf(os.Stderr, "  deliver the evidence alone: artio-run evidence retry %s -contract %s\n", st.RunDir, contractPath)
	}
	if st.Checkpoint == runner.CheckpointPending {
		fmt.Fprintln(os.Stderr, "  the checkpoint is recorded by the next run of this contract once the state directory is writable")
	}
	fmt.Fprintf(os.Stderr, "  state: %s\n", filepath.Join(st.RunDir, "run-state.json"))
	return exitCommitted
}

// runEvidence delivers a run's evidence again without running anything:
// artio-run evidence retry <run-dir|run-id> -contract <contract.yaml>.
func runEvidence(args []string) int {
	if len(args) < 1 || args[0] != "retry" {
		fmt.Fprintln(os.Stderr, "usage: artio-run evidence retry <run-dir|run-id> -contract <contract.yaml> [-state <dir>] "+
			"[-artio-orchestra-context <context.json>] [-evidence-out <bundle.json>]")
		return 2
	}
	fs := flag.NewFlagSet("evidence retry", flag.ContinueOnError)
	stateDir := fs.String("state", "state", "state directory a run id is looked up in")
	contractPath := fs.String("contract", "", "the contract the run executed (its digest must match the run's)")
	orchestraContext := fs.String("artio-orchestra-context", "",
		"Artio Orchestra execution context JSON (default: the one the run recorded)")
	evidenceOut := fs.String("evidence-out", "", "where to write the bundle (default: where the run was asked to)")
	catalogsFile := fs.String("catalogs-file", os.Getenv(contract.CatalogsFileEnv),
		"the catalogs file a contract's named catalog is looked up in (default $"+contract.CatalogsFileEnv+")")
	metricsPush := fs.String("metrics-push", os.Getenv("ARTIO_PUSHGATEWAY"),
		"Prometheus Pushgateway to push the run's refreshed metrics to (default $ARTIO_PUSHGATEWAY)")
	rest, err := parseArgs(fs, args[1:], 1)
	if err != nil {
		return 2
	}
	if len(rest) != 1 {
		fmt.Fprintln(os.Stderr, "evidence retry: name one run, by its directory or its run id")
		return 2
	}
	if *contractPath == "" {
		fmt.Fprintln(os.Stderr, "evidence retry: -contract is required")
		return 2
	}
	contract.SetCatalogsFile(*catalogsFile)
	var ctx *governance.Context
	if *orchestraContext != "" {
		var err error
		if ctx, err = governance.LoadContext(*orchestraContext); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 2
		}
	}
	caps := contract.DefaultCapabilities()
	caps.Delta = true // the run already happened; this only describes it
	// nosemgrep: trailofbits.go.invalid-usage-of-modified-variable.invalid-usage-of-modified-variable -- intended: caps.Delta is set before the Load closure captures caps, and the closure must see Delta=true
	st, err := runner.RetryEvidence(runner.RetryOptions{
		Run: rest[0], StateDir: *stateDir, ContractPath: *contractPath,
		Load: func(env string) (*contract.Contract, error) {
			return contract.LoadForWithCapabilities(*contractPath, env, caps)
		},
		Orchestra: ctx, EvidenceOut: *evidenceOut, MetricsPush: *metricsPush,
		Log: logx.FromEnv("artio-run"),
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, "evidence retry failed:", err)
		if st.RowsMustNotBeResent {
			fmt.Fprintln(os.Stderr, "the run's rows are in the destination: retry the evidence, never the run")
		}
		return 1
	}
	fmt.Printf("artio-run: evidence for run %s delivered to %s (data: %s, checkpoint: %s); no data was moved\n",
		st.RunID, st.EvidencePath, st.Data, st.Checkpoint)
	return 0
}

func runStatus(args []string) int {
	fs := flag.NewFlagSet("status", flag.ExitOnError)
	stateDir := fs.String("state", "state", "state directory")
	if _, err := parseArgs(fs, args, 0); err != nil {
		return 2
	}
	entries, err := os.ReadDir(*stateDir)
	if err != nil {
		fmt.Fprintf(os.Stderr, "no state at %s\n", *stateDir)
		return 1
	}
	var names []string
	for _, e := range entries {
		if e.IsDir() {
			names = append(names, e.Name())
		}
	}
	sort.Strings(names)
	for _, n := range names {
		runs, _ := os.ReadDir(filepath.Join(*stateDir, n, "runs"))
		last := "(no runs)"
		if len(runs) > 0 {
			last = runs[len(runs)-1].Name()
		}
		fmt.Printf("%-30s last run: %s (%d total)\n", n, last, len(runs))
	}
	return 0
}

// cmdArchive moves the files a contract's runs have ingested out of the
// landing directory: artio-run archive <contract.yaml> -state <dir> -to <dir>.
func cmdArchive(args []string) int {
	fs := flag.NewFlagSet("archive", flag.ContinueOnError)
	stateDir := fs.String("state", "state", "state directory")
	to := fs.String("to", "", "directory to move the ingested files into")
	catalogsFile := fs.String("catalogs-file", os.Getenv(contract.CatalogsFileEnv),
		"the catalogs file a contract's named catalog is looked up in, the same one artio-etl reads (default $"+contract.CatalogsFileEnv+")")
	rest, err := parseArgs(fs, args, 1)
	if err != nil {
		return 2
	}
	if len(rest) < 1 {
		fmt.Fprintln(os.Stderr, "usage: artio-run archive <contract.yaml> -state <dir> -to <dir>")
		return 2
	}
	contract.SetCatalogsFile(*catalogsFile)
	if *to == "" {
		fmt.Fprintln(os.Stderr, "archive: -to is required")
		return 2
	}
	c, err := contract.Load(rest[0])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	moved, err := runner.Archive(*stateDir, c.Name, *to)
	for _, m := range moved {
		fmt.Printf("archived %s -> %s (ingested by %s)\n", m.From, m.To, m.RunID)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "archive failed:", err)
		return 1
	}
	if len(moved) == 0 {
		fmt.Println("archive: nothing to move — every ingested file is already archived, or none has been ingested")
	}
	return 0
}

// firstEnv is the first of the named variables that is set.
func firstEnv(names ...string) string {
	for _, n := range names {
		if v := os.Getenv(n); v != "" {
			return v
		}
	}
	return ""
}

// parseArgs parses a subcommand's flags, before, between and after its want
// arguments, and refuses any other argument by name. Go's flag package stops at
// the first argument that is not a flag, so `run <contract.yaml> -incremental`,
// the order the usage line gives, dropped -incremental and all after it. Use the
// flags' values only once this has returned.
func parseArgs(fs *flag.FlagSet, args []string, want int) ([]string, error) {
	var got []string
	for {
		if err := fs.Parse(args); err != nil {
			return nil, err
		}
		rest := fs.Args()
		if len(rest) == 0 {
			return got, nil
		}
		if len(got) == want {
			err := fmt.Errorf("%s: unexpected argument %q", fs.Name(), rest[0])
			fmt.Fprintln(os.Stderr, err)
			return nil, err
		}
		got, args = append(got, rest[0]), rest[1:]
	}
}

func validateReverse(path, catalogsFile, connectionsFile, egress, tokenFile string) int {
	c, err := reverse.Load(path)
	if err != nil {
		fmt.Fprintln(os.Stderr, "invalid:", err)
		return 1
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	checked, err := reverse.Validate(ctx, c, reverse.Options{
		CatalogsFile: catalogsFile, ConnectionsFile: connectionsFile, Egress: egress, TokenFile: tokenFile,
	}, false)
	if err != nil {
		fmt.Fprintln(os.Stderr, "refused:", err)
		return 1
	}
	fmt.Printf("valid: %s (reverse)\n  source: %s %s\n  purpose: %s\n  destination: %s\n  egress: %s (%s)\n",
		c.Name, c.Source.Catalog, c.Source.Table, c.Purpose, checked.Egress.Destination,
		checked.Egress.Policy, checked.Egress.Source)
	if checked.Egress.Transport != "" {
		fmt.Printf("  transport: %s\n", checked.Egress.Transport)
	}
	if checked.Egress.TransportNote != "" {
		fmt.Printf("  warning: %s\n", checked.Egress.TransportNote)
	}
	for _, col := range c.SealedColumns() {
		fmt.Printf("  sealed: %s, to %s through Artio Custody's sealed export\n", col.Name, c.Sealed.Recipient)
	}
	if checked.Identity == nil {
		fmt.Printf("  grants: not checked: no workload identity token ($%s or -reveal-token-file); run checks them before any row is read\n", reverse.EnvTokenFile)
		return 0
	}
	fmt.Printf("  identity: %s (issuer %s)\n", checked.Identity.Principal, checked.Identity.Issuer)
	for _, g := range checked.Grants {
		fmt.Printf("  grant: %s -> %s %s (%s, %s), expires %s, %d of %d values left in the window\n",
			g.Column, g.Vault, g.Grant, g.GrantColumn, g.Class, g.NotAfter, g.Remaining, g.MaxRows)
	}
	return 0
}

func runReverse(path string, opts reverse.Options) int {
	c, err := reverse.Load(path)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	opts.Log = logx.FromEnv("artio-run")
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := reverse.Run(ctx, c, path, opts); err != nil {
		fmt.Fprintln(os.Stderr, "run failed:", err)
		return 1
	}
	return 0
}
