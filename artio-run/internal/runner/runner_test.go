package runner

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
	"github.com/xogtatech/artio-ingest/artio-run/internal/governance"
)

func TestRequestedFlowMatrix(t *testing.T) {
	tests := []struct {
		name      string
		flow      string
		wantSteps []string
	}{
		{name: "extract transfer ingest", flow: contract.FlowExtractTransferIngest, wantSteps: []string{"extract", "transfer", "ingest"}},
		{name: "transfer ingest", flow: contract.FlowTransferIngest, wantSteps: []string{"transfer", "ingest"}},
		{name: "ingest only", flow: contract.FlowIngestOnly, wantSteps: []string{"ingest"}},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			runRequestedFlow(t, test.flow, test.wantSteps)
		})
	}
}

func TestIngestArgvCarriesFormatAndCatalogProvider(t *testing.T) {
	t.Setenv("CATALOG_PROPS", "warehouse=analytics")
	c := testContract(contract.FlowIngestOnly, "/land/input.parquet")
	c.Destination.Format = "iceberg"
	c.Destination.Catalog = contract.Catalog{
		Provider: "polaris", URI: "https://polaris.example/api/catalog",
		PropsRef: "env:CATALOG_PROPS",
	}

	argv, env, err := ingestArgv(c, contract.RunValues{}, "/run/input.manifest.json", "/run/ingest.manifest.json", false)
	if err != nil {
		t.Fatal(err)
	}
	for flag, want := range map[string]string{
		"-table-format": "iceberg", "-catalog-provider": "polaris",
		"-catalog-uri": "https://polaris.example/api/catalog",
	} {
		if got := flagValue(argv, flag); got != want {
			t.Fatalf("%s=%q, want %q; argv=%v", flag, got, want, argv)
		}
	}
	if got := flagValue(argv, "-catalog-props"); got != "" {
		t.Fatalf("catalog properties leaked into argv: %v", argv)
	}
	if !reflect.DeepEqual(env, []string{"PUSHPARQ_CATALOG_PROPS=warehouse=analytics"}) {
		t.Fatalf("catalog environment=%v", env)
	}
}

func TestIngestArgvCarriesDeltaPathProvider(t *testing.T) {
	c := testContract(contract.FlowIngestOnly, "/table/part.parquet")
	c.Destination.Format = "delta"
	c.Destination.Catalog = contract.Catalog{Provider: "path", URI: "/table"}
	c.Destination.LandedPrefix = "/table/data"

	argv, _, err := ingestArgv(c, contract.RunValues{}, "/run/input.manifest.json", "/run/ingest.manifest.json", false)
	if err != nil {
		t.Fatal(err)
	}
	if got := flagValue(argv, "-table-format"); got != "delta" {
		t.Fatalf("table format=%q, want delta", got)
	}
	if got := flagValue(argv, "-catalog-provider"); got != "path" {
		t.Fatalf("catalog provider=%q, want path", got)
	}
}

func runRequestedFlow(t *testing.T, flow string, wantSteps []string) {
	t.Helper()
	tempDir := t.TempDir()
	binDir := filepath.Join(tempDir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)

	inputPath := filepath.Join(tempDir, "input.parquet")
	if err := os.WriteFile(inputPath, []byte("parquet"), 0o640); err != nil {
		t.Fatal(err)
	}
	c := testContract(flow, inputPath)
	fingerprint := c.Fingerprint()
	writeExtractManifest(t, inputPath+".manifest.json", inputPath, fingerprint, nil)
	t.Setenv("TEST_PARQ_FINGERPRINT", fingerprint)
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	t.Setenv("TEST_DSN", "driver-secret")

	contractPath := filepath.Join(tempDir, "contract.yaml")
	if err := os.WriteFile(contractPath, []byte("contract: 1\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	evidencePath := filepath.Join(tempDir, "artio-orchestra-evidence.json")
	err := Run(c, contractPath, Options{
		StateDir: filepath.Join(tempDir, "state"), BinDir: binDir,
		Orchestra: &governance.Context{
			TenantID: "xogta", ProjectID: "finance", DatasetID: "raw.customer",
			CorrelationID: "correlation-1", EnvironmentID: "onprem-prod",
			IdentityAuditHandle: "sha256:identity", ComponentVersion: "0.1.0", ContainerImageDigest: "sha256:0000000000000000000000000000000000000000000000000000000000000000",
			DefinitionVersion: "git:abc123",
		},
		EvidenceOut: evidencePath,
	})
	if err != nil {
		t.Fatalf("run %s: %v", flow, err)
	}

	var bundle governance.Bundle
	data, err := os.ReadFile(evidencePath)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &bundle); err != nil {
		t.Fatal(err)
	}
	var gotSteps []string
	for _, event := range bundle.EvidenceEvents {
		gotSteps = append(gotSteps, strings.ToLower(event.OperationType))
		if event.Status != "SUCCEEDED" {
			t.Fatalf("event %s status = %s", event.EventID, event.Status)
		}
	}
	if !reflect.DeepEqual(gotSteps, wantSteps) {
		t.Fatalf("steps = %v, want %v", gotSteps, wantSteps)
	}
	if len(bundle.DatasetVersions) != 1 {
		t.Fatalf("dataset versions = %d, want 1", len(bundle.DatasetVersions))
	}
	if len(bundle.OpenLineageEvents) != 2 {
		t.Fatalf("OpenLineage events = %d, want START and COMPLETE", len(bundle.OpenLineageEvents))
	}
	start, complete := bundle.OpenLineageEvents[0], bundle.OpenLineageEvents[1]
	if start.EventType != "START" || complete.EventType != "COMPLETE" {
		t.Fatalf("OpenLineage event types = %s, %s", start.EventType, complete.EventType)
	}
	// A UUIDv7, and the same one on both events. The version nibble is 7 and
	// not 4 because the run has one id now: what OpenLineage carries is the
	// run's own id rather than a second UUID minted beside it, and the run's
	// id is time-ordered so that a list of runs pages in creation order
	// without a second sort. OpenLineage asks for a UUID and v7 is one.
	if start.Run.RunID != complete.Run.RunID || !regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`).MatchString(start.Run.RunID) {
		t.Fatalf("invalid or unstable OpenLineage run ID %q / %q", start.Run.RunID, complete.Run.RunID)
	}
	if start.SchemaURL != governance.OpenLineageSchemaURL || start.Job.Name != c.Name || start.Job.Namespace != "urn:xogta:job:xogta:finance" {
		t.Fatalf("OpenLineage job = %+v schema=%q", start.Job, start.SchemaURL)
	}
	if len(start.Inputs) != 1 || len(start.Outputs) != 1 {
		t.Fatalf("OpenLineage datasets inputs=%d outputs=%d", len(start.Inputs), len(start.Outputs))
	}
	if start.Outputs[0].Namespace != c.Destination.Catalog.URI || start.Outputs[0].Name != c.Destination.Table {
		t.Fatalf("OpenLineage output = %+v", start.Outputs[0])
	}
	fields := start.Outputs[0].Facets.Schema.Fields
	if len(fields) != 1 || fields[0].Name != "CUSTOMER_ID" || fields[0].Type != "integer" {
		t.Fatalf("OpenLineage schema fields = %+v", fields)
	}
}

// Column checks belong to ingestion, so a file's provenance must not decide
// whether it is checked — but the same rules must not be evaluated twice
// either. Whichever binary sees the rows first gets them, and only that one.
func TestColumnRulesGoToWhicheverBinarySeesTheRowsFirst(t *testing.T) {
	min := 1.0
	rules := contract.DQ{Rules: []contract.Rule{
		{Check: "not_null", Columns: []string{"CUSTOMER_ID"}, OnFail: "fail"},
		{Check: "row_count_min", Value: &min, OnFail: "fail"},
	}}

	// No extract step: artio-load is the only chance to look at the rows.
	noExtract := testContract(contract.FlowIngestOnly, "/land/input.parquet")
	noExtract.DQ = rules
	argv, _, err := ingestArgv(noExtract, contract.RunValues{}, "/run/in.json", "/run/out.json", false)
	if err != nil {
		t.Fatal(err)
	}
	got := flagValue(argv, "-dq")
	if !strings.Contains(got, "not_null") {
		t.Fatalf("ingest-only must carry the column rules to artio-load; -dq=%q", got)
	}
	if strings.Contains(got, "row_count_min") {
		t.Errorf("row-count rules are answered by the runner, not artio-load; -dq=%q", got)
	}

	// With an extract step, artio-extract has already checked them.
	withExtract := testContract(contract.FlowExtractTransferIngest, "")
	withExtract.DQ = rules
	argv, _, err = ingestArgv(withExtract, contract.RunValues{}, "/run/in.json", "/run/out.json", true)
	if err != nil {
		t.Fatal(err)
	}
	if got := flagValue(argv, "-dq"); got != "" {
		t.Errorf("rules would be evaluated twice; artio-load got -dq=%q", got)
	}

	// And artio-extract is handed exactly the column-scoped ones.
	spec := dqSpec(withExtract)
	if !strings.Contains(spec, "not_null") || strings.Contains(spec, "row_count_min") {
		t.Errorf("extract spec = %q", spec)
	}
}

func testContract(flow, inputPath string) *contract.Contract {
	source := contract.Source{Kind: "files", Path: inputPath}
	if flow == contract.FlowExtractTransferIngest {
		source = contract.Source{Kind: "sql", Engine: "db2", DSNRef: "env:TEST_DSN", Table: "CUSTOMER"}
	}
	var transfer *contract.Transfer
	if flow != contract.FlowIngestOnly {
		transfer = &contract.Transfer{Provider: "aws", Bucket: "landing", DestPath: "customer"}
	}
	return &contract.Contract{
		Version: 1, Name: "customer", Source: source, Transfer: transfer,
		Schema: contract.Schema{Fields: []contract.Field{{Name: "CUSTOMER_ID", Type: "integer", Nullable: false}}},
		Destination: contract.Destination{
			Format:  "iceberg",
			Catalog: contract.Catalog{Provider: "rest", URI: "https://catalog.example"},
			Table:   "raw.customer", LandedPrefix: "s3://landing/customer",
			Load: contract.LoadSpec{Mode: "append"},
		},
		Policy: contract.Policy{SchemaCheck: "fingerprint", OnDrift: "fail"},
		Run:    contract.RunSpec{Flow: flow},
	}
}

// needsShell skips a test whose fake tools are shell scripts: Windows has no
// /bin/sh to run them with.
func needsShell(t *testing.T) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("the fake artio-extract, artio-ship and artio-load are shell scripts")
	}
}

// The fake tools are this test binary again, hundreds of times over: under the
// race detector each would wait a second before it ends.
func init() {
	if os.Getenv("GORACE") == "" {
		_ = os.Setenv("GORACE", "atexit_sleep_ms=0")
	}
}

func installFakeTools(t *testing.T, binDir string) {
	t.Helper()
	needsShell(t)
	for _, tool := range []string{"artio-extract", "artio-ship", "artio-load"} {
		path := filepath.Join(binDir, tool)
		script := fmt.Sprintf("#!/bin/sh\nTEST_PARQ_TOOL=%s exec \"$TEST_PARQ_BINARY\" -test.run=TestToolProcess -- \"$@\"\n", tool)
		if err := os.WriteFile(path, []byte(script), 0o750); err != nil {
			t.Fatal(err)
		}
	}
}

func TestToolProcess(t *testing.T) {
	tool := os.Getenv("TEST_PARQ_TOOL")
	if tool == "" {
		return
	}
	args := os.Args
	for len(args) > 0 && args[0] != "--" {
		args = args[1:]
	}
	if len(args) > 0 {
		args = args[1:]
	}
	if out := os.Getenv("TEST_PARQ_TRACE_OUT"); out != "" {
		f, _ := os.OpenFile(out, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o640)
		fmt.Fprintf(f, "%s %s\n", tool, os.Getenv("TRACEPARENT"))
		f.Close()
	}
	switch tool {
	case "artio-extract":
		// Every extraction, so the matrix can ask whether a failure let the
		// pipeline go and read a new window.
		if trace := os.Getenv("TEST_EXTRACT_TRACE_OUT"); trace != "" {
			f, _ := os.OpenFile(trace, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o640)
			fmt.Fprintf(f, "%s\n", flagValue(args, "-manifest"))
			f.Close()
		}
		// Where each extraction continued from: the -since-manifest it was
		// given, or "-" for an unbounded read.
		if trace := os.Getenv("TEST_EXTRACT_SINCE_OUT"); trace != "" {
			since := flagValue(args, "-since-manifest")
			if since == "" {
				since = "-"
			}
			f, _ := os.OpenFile(trace, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o640)
			fmt.Fprintf(f, "%s\n", since)
			f.Close()
		}
		// What the extract read of its data file, and from where: the open
		// file artio-run handed over (-data-fd), with the path swapped for
		// another file while it reads when TEST_EXTRACT_SWAP_DATA is set.
		if out := os.Getenv("TEST_EXTRACT_DATA_OUT"); out != "" {
			fakeExtractRead(t, args, out)
		}
		output := flagValue(args, "-out")
		if err := os.WriteFile(output, []byte("parquet"), 0o640); err != nil {
			t.Fatal(err)
		}
		// A run started while another is extracting: each waits for the other.
		if dir := os.Getenv("TEST_EXTRACT_RENDEZVOUS"); dir != "" {
			fakeRendezvous(t, dir, filepath.Base(filepath.Dir(flagValue(args, "-manifest"))))
		}
		writeExtractManifest(t, flagValue(args, "-manifest"), output, os.Getenv("TEST_PARQ_FINGERPRINT"),
			fakeChain(t, args))
	case "artio-ship":
		path := filepath.Join(flagValue(args, "--log-dir"), "manifest_"+flagValue(args, "--job-id")+".json")
		if err := os.WriteFile(path, []byte("{}\n"), 0o640); err != nil {
			t.Fatal(err)
		}
	case "artio-load":
		// The runner asks the catalog whether the destination exists before
		// extracting anything, so the fake has to be able to answer that too.
		if len(args) > 0 && args[0] == "catalog" {
			fmt.Printf(`{"table":%q,"exists":true,"columns":[]}`, flagValue(args, "-table"))
			os.Exit(0)
		}
		// What each catalog says its watermark is. TEST_WATERMARKS is
		// uri=value pairs; a catalog not named there has none.
		if len(args) > 0 && args[0] == "watermark" {
			if value := fakeWatermark(flagValue(args, "-catalog-uri")); value == "ABSENT" {
				fmt.Println("absent") // no such table, as artio-load says it
			} else if value != "" {
				fmt.Println("updated_at")
				fmt.Println(value)
			}
			os.Exit(0)
		}
		// A catalog told to fail commits nothing, as an unreachable mirror
		// does.
		if uri := flagValue(args, "-catalog-uri"); uri != "" && uri == os.Getenv("TEST_FAIL_CATALOG") {
			fmt.Fprintf(os.Stderr, "fake artio-load: %s is unreachable\n", uri)
			os.Exit(1)
		}
		uri, input := flagValue(args, "-catalog-uri"), flagValue(args, "-input-manifest")

		// What was offered, and where. Every invocation is recorded, including
		// the ones the guard turns into no-ops, because "was this batch
		// offered again" and "did it land twice" are different questions and
		// the recovery matrix asks both.
		if trace := os.Getenv("TEST_INGEST_TRACE_OUT"); trace != "" {
			f, _ := os.OpenFile(trace, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o640)
			fmt.Fprintf(f, "%s %s\n", uri, input)
			f.Close()
		}

		// The replay guard, modelled. The real loader keys on the batch — the
		// input manifest and the batch key it carries — and a destination that
		// already holds it does nothing. Without that here the fake would
		// report a duplicate for every replay and the matrix could not tell a
		// working recovery from a broken one.
		if fakeAlreadyApplied(uri, input) {
			fmt.Fprintf(os.Stderr, "fake artio-load: %s already has this batch\n", uri)
			if err := os.WriteFile(flagValue(args, "-ingest-manifest"), []byte("{}\n"), 0o640); err != nil {
				t.Fatal(err)
			}
			os.Exit(0)
		}
		fakeApply(uri, input)
		if file := os.Getenv("TEST_WATERMARKS_FILE"); file != "" {
			if v := batchWatermark(input); v != "" {
				f, _ := os.OpenFile(file, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o640)
				fmt.Fprintf(f, "%s=%s\n", uri, v)
				f.Close()
			}
		}

		// The commit landed and the answer did not. This is the state a lost
		// response leaves: the catalog has the batch and the caller has an
		// error, so a retry is guaranteed and must not double it.
		if uri != "" && uri == os.Getenv("TEST_COMMIT_THEN_FAIL") {
			fmt.Fprintf(os.Stderr, "fake artio-load: committed to %s, then lost the response\n", uri)
			os.Exit(1)
		}
		if err := os.WriteFile(flagValue(args, "-ingest-manifest"), []byte("{}\n"), 0o640); err != nil {
			t.Fatal(err)
		}
	default:
		t.Fatalf("unknown fake tool %q", tool)
	}
	os.Exit(0)
}

// batchWatermark is the watermark the given input manifest carries.
func batchWatermark(manifest string) string {
	data, err := os.ReadFile(manifest)
	if err != nil {
		return ""
	}
	var m struct {
		Watermark struct {
			Value string `json:"value"`
		} `json:"watermark"`
	}
	if err := json.Unmarshal(data, &m); err != nil {
		return ""
	}

	return m.Watermark.Value
}

// fakeAlreadyApplied reports whether this catalog already holds this batch.
func fakeAlreadyApplied(uri, input string) bool {
	file := os.Getenv("TEST_APPLIED_FILE")
	if file == "" || uri == "" || input == "" {
		return false
	}
	data, _ := os.ReadFile(file)
	for _, line := range strings.Split(string(data), "\n") {
		if strings.TrimSpace(line) == uri+" "+input {
			return true
		}
	}

	return false
}

// fakeApply records that this catalog now holds this batch.
func fakeApply(uri, input string) {
	file := os.Getenv("TEST_APPLIED_FILE")
	if file == "" || uri == "" || input == "" {
		return
	}
	f, _ := os.OpenFile(file, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o640)
	fmt.Fprintf(f, "%s %s\n", uri, input)
	f.Close()
}

// fakeWatermark is what a catalog says it has reached: the last value written
// for it in TEST_WATERMARKS_FILE, else the static TEST_WATERMARKS pairs.
func fakeWatermark(uri string) string {
	value := ""
	for _, pair := range strings.Split(os.Getenv("TEST_WATERMARKS"), ",") {
		if got, v, ok := strings.Cut(pair, "="); ok && got == uri {
			value = v
		}
	}
	if file := os.Getenv("TEST_WATERMARKS_FILE"); file != "" {
		data, _ := os.ReadFile(file)
		for _, line := range strings.Split(string(data), "\n") {
			if got, v, ok := strings.Cut(strings.TrimSpace(line), "="); ok && got == uri {
				value = v
			}
		}
	}

	return value
}

func flagValue(args []string, name string) string {
	for i := 0; i+1 < len(args); i++ {
		if args[i] == name {
			return args[i+1]
		}
	}
	return ""
}

// fakeRendezvous holds an extract until two are running.
func fakeRendezvous(t *testing.T, dir, run string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, run), nil, 0o640); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
		if there, _ := os.ReadDir(dir); len(there) >= 2 {
			return
		}
	}
	t.Fatal("the other run never extracted")
}

// fakeChain is the chain artio-extract writes for the flags it was given, and
// the check it makes: the file linked to is the one artio-run digested.
func fakeChain(t *testing.T, args []string) map[string]string {
	t.Helper()
	chain := map[string]string{}
	spec := flagValue(args, "-run-chain")
	if spec == "" {
		return chain
	}
	var given map[string]string
	if err := json.Unmarshal([]byte(spec), &given); err != nil {
		t.Fatal(err)
	}
	for from, to := range map[string]string{"status": "status", "reason": "break_reason", "prev_run": "prev_run"} {
		if given[from] != "" {
			chain[to] = given[from]
		}
	}
	prev := flagValue(args, "-prev-manifest")
	if (given["status"] == "linked") != (prev != "") {
		t.Fatalf("status %s with -prev-manifest %q", given["status"], prev)
	}
	if prev != "" {
		digest, err := fileSHA256(prev)
		if err != nil || digest != given["expected_sha256"] {
			t.Fatalf("previous manifest is %s (%v), told %s", digest, err, given["expected_sha256"])
		}
		chain["prev_manifest_sha256"] = digest
	}
	return chain
}

func writeExtractManifest(t *testing.T, path, output, fingerprint string, chain map[string]string) {
	t.Helper()
	if chain == nil {
		chain = map[string]string{}
	}
	chain["self_sha256"] = ""
	manifest := map[string]any{
		"zchain": chain, // last, as in the real document; renamed below
		"output": map[string]any{"path": output, "rows": 1},
		"schema": map[string]any{
			"fields":      []map[string]any{{"name": "CUSTOMER_ID", "type": "integer", "nullable": false}},
			"fingerprint": fingerprint,
		},
	}
	// The batch's own watermark, carried in the batch. A replay re-offers an
	// older manifest, and the watermark it moves a destination to has to be
	// that batch's rather than whatever the current run would have produced —
	// which is how the real loader reads it, and without it a replay would
	// advance a mirror past the window it was being given.
	if v := os.Getenv("TEST_BATCH_WATERMARK"); v != "" {
		manifest["watermark"] = map[string]any{"column": "updated_at", "value": v}
	}
	data, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	data = bytes.Replace(data, []byte(`"zchain"`), []byte(`"chain"`), 1)
	sum := sha256.Sum256(data)
	data = bytes.Replace(data, []byte(`"self_sha256": ""`),
		[]byte(`"self_sha256": "sha256:`+hex.EncodeToString(sum[:])+`"`), 1)
	if err := os.WriteFile(path, data, 0o640); err != nil {
		t.Fatal(err)
	}
}
