package reverse

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/killtest"
	"github.com/xogtatech/artio-ingest/artio-run/internal/runstate"
)

const deliveredResult = `{"runId": "etl-1", "status": "succeeded", "deliveries": [{"kind": "file", "rowCount": 3, "status": "committed"}]}`

// sealedVault allows every column and seals every export; exported is called
// before an export is answered.
func sealedVault(t *testing.T, exported func()) *httptest.Server {
	v := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case checkPath:
			_ = json.NewEncoder(w).Encode(map[string]any{"allowed": true, "grant": "bulk"})
		case exportPath:
			exported()
			w.Header().Set("Trailer", "X-Rows, X-Missing-Count")
			w.Header().Set("X-Request-Id", "export-1")
			_, _ = w.Write([]byte("sealed-bytes"))
			w.Header().Set("X-Rows", "2")
			w.Header().Set("X-Missing-Count", "0")
		}
	}))
	t.Cleanup(v.Close)
	return v
}

// sealedRun prepares a run with a sealed export in dir.
func sealedRun(t *testing.T, dir string, exported func()) (*Contract, string, Options) {
	t.Helper()
	keyFile := write(t, dir, "r.pub", hex.EncodeToString(make([]byte, 1216)))
	body := baseContract + "sealed_export:\n  recipient: acquirer\n  recipient_key: " + keyFile + "\n  path: out/pans-${business_date}.sealed\n"
	c, err := load(t, body)
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(EnvCustodyURI, sealedVault(t, exported).URL)
	bin := filepath.Join(dir, "bin")
	fakeETL(t, bin, deliveredResult, 0)
	return c, write(t, dir, "c.yaml", body), Options{
		StateDir: filepath.Join(dir, "state"), BinDir: bin, BusinessDate: "2026-12-18",
		ConnectionsFile: connsFile(t, dir, filepath.Join(dir, "dest")),
		TokenFile:       fakeToken(t, dir, map[string]any{"sub": "p/j", "iss": "https://o"}),
	}
}

// A reverse run that is killed leaves a record that says whether rows may be
// at the destination, whichever step it had come to.
func TestAKilledReverseRunSaysWhetherRowsMayBeThere(t *testing.T) {
	const contractEnv, optionsEnv = "TEST_KILL_CONTRACT", "TEST_KILL_OPTIONS"
	if killtest.Child() {
		saveRunState, inDoubt = killtest.Save, killtest.InDoubt
		b := strings.Split(os.Getenv(optionsEnv), "|")
		c, err := Load(os.Getenv(contractEnv))
		if err != nil {
			t.Fatal(err)
		}
		if err := Run(context.Background(), c, os.Getenv(contractEnv), Options{StateDir: b[0], BinDir: b[1],
			BusinessDate: b[2], ConnectionsFile: b[3], TokenFile: b[4]}); err != nil {
			t.Fatal(err)
		}
		return
	}
	for _, sealed := range []bool{false, true} {
		t.Run(fmt.Sprintf("sealed export %v", sealed), func(t *testing.T) { killEachReverseStep(t, contractEnv, optionsEnv, sealed) })
	}
}

func killEachReverseStep(t *testing.T, contractEnv, optionsEnv string, sealed bool) {
	killtest.EachStep(t, "TestAKilledReverseRunSaysWhetherRowsMayBeThere", func(t *testing.T) ([]string, string) {
		dir := t.TempDir()
		c, path, o := sealedRun(t, dir, func() {})
		if !sealed {
			path = write(t, dir, "plain.yaml", baseContract)
		}
		etl := filepath.Join(o.BinDir, "artio-etl")
		if err := os.Rename(etl, etl+".real"); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(etl, []byte(killtest.Tool("artio-etl", "\"$0.real\" \"$@\"")), 0o700); err != nil {
			t.Fatal(err)
		}
		return []string{contractEnv + "=" + path, optionsEnv + "=" + strings.Join([]string{
			o.StateDir, o.BinDir, o.BusinessDate, o.ConnectionsFile, o.TokenFile}, "|")}, filepath.Join(o.StateDir, c.Name, "runs")
	}, func(t *testing.T, k killtest.Killed) {
		delivers := func(step string) bool { return strings.Contains(step, "deliver.pipeline.json") }
		k.Check(t, delivers, delivers)
	})
}

func stateOf(t *testing.T, c *Contract, o Options) runstate.RunState {
	t.Helper()
	dirs, _ := filepath.Glob(filepath.Join(o.StateDir, c.Name, "runs", "*"))
	if len(dirs) != 1 {
		t.Fatalf("run directories %v", dirs)
	}
	st, err := runstate.Load(dirs[0])
	if err != nil {
		t.Fatal(err)
	}
	return st
}

// The record of a reverse run as it ends, and while the card numbers are
// being sealed at the destination.
func TestAReverseRunKeepsItsRecord(t *testing.T) {
	for _, tc := range []struct {
		name, result string
		exit         int
		refuse       bool
		want         string
	}{
		{"delivered", deliveredResult, 0, false, runstate.DataCommitted},
		{"the delivery failed", `{"runId": "etl-1", "status": "failed"}`, 1, false, runstate.DataIncomplete},
		{"refused", deliveredResult, 0, true, runstate.DataNotCommitted},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			var c *Contract
			var o Options
			while := ""
			c, path, o := sealedRun(t, dir, func() { while = stateOf(t, c, o).Data })
			fakeETL(t, o.BinDir, tc.result, tc.exit)
			o.OrchestraContext = write(t, dir, "context.json", `{"correlation_id": "c-1", "attempt_id": "a-1"}`)
			if tc.refuse {
				o.TokenFile += ".gone"
			}
			err := Run(context.Background(), c, path, o)
			if (err == nil) != (tc.want == runstate.DataCommitted) {
				t.Fatalf("run: %v", err)
			}
			st := stateOf(t, c, o)
			if st.Data != tc.want || st.RowsMustNotBeResent != (tc.want != runstate.DataNotCommitted) ||
				st.CorrelationID != "c-1" || st.AttemptID != "a-1" {
				t.Fatalf("state %+v", st)
			}
			if tc.want == runstate.DataIncomplete && !strings.Contains(st.Guidance, "Look there before you run it again") {
				t.Fatalf("guidance %q", st.Guidance)
			}
			if !tc.refuse && while != runstate.DataIncomplete {
				t.Fatalf("the record said %q while the export was written at the destination", while)
			}
		})
	}
}

// Without the record that rows may be there, nothing is sent.
func TestNothingIsDeliveredWhenTheRecordCannotBeWritten(t *testing.T) {
	c, path, o := sealedRun(t, t.TempDir(), func() { t.Error("the export was asked for") })
	saved := inDoubt
	t.Cleanup(func() { inDoubt = saved })
	inDoubt = func(string, runstate.RunState) error { return errors.New("no space left on device") }
	if err := Run(context.Background(), c, path, o); err == nil || !strings.Contains(err.Error(), "no space left") {
		t.Fatalf("run: %v", err)
	}
	if st := stateOf(t, c, o); st.Data != runstate.DataNotCommitted {
		t.Fatalf("state %+v", st)
	}
}

// panicsAt is a context that panics when it is asked, once when says so.
type panicsAt struct {
	context.Context
	when func() bool
}

func (c panicsAt) Done() <-chan struct{} {
	if c.when() {
		panic("a fault")
	}
	return c.Context.Done()
}

// A run that panics has delivered nothing as far as it knows: never committed.
func TestAReverseRunThatPanicsIsNotCommitted(t *testing.T) {
	for step, want := range map[string]string{
		"tokens": runstate.DataNotCommitted, "deliver": runstate.DataIncomplete,
	} {
		t.Run(step, func(t *testing.T) {
			c, path, o := sealedRun(t, t.TempDir(), func() {})
			begun := func() bool {
				at, _ := filepath.Glob(filepath.Join(o.StateDir, "*", "runs", "*", step+".pipeline.json"))
				return len(at) > 0
			}
			func() {
				defer func() {
					if recover() == nil {
						t.Fatal("the run did not panic")
					}
				}()
				_ = Run(panicsAt{context.Background(), begun}, c, path, o)
			}()
			if st := stateOf(t, c, o); st.Data != want {
				t.Fatalf("state %+v, want %s", st, want)
			}
			if m := readRun(t, o.StateDir); m.Outcome != "failed" {
				t.Fatalf("run.json says %q", m.Outcome)
			}
		})
	}
}

// An unfinished sealed file that stays at the destination is named, and the
// run is in doubt, though artio-etl was never asked to deliver.
func TestASealedFileThatCannotBeRemovedIsNamed(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root removes the file in any case")
	}
	dir := t.TempDir()
	out := filepath.Join(dir, "dest", "out")
	c, path, o := sealedRun(t, dir, func() {})
	t.Cleanup(func() { _ = os.Chmod(out, 0o700) }) // #nosec G302 -- the test's own directory
	o.Log = slog.New(onRecord{slog.NewTextHandler(io.Discard, nil), "sealed export staged", func() {
		if err := os.Chmod(out, 0o500); err != nil { // #nosec G302 -- as above
			t.Fatal(err)
		}
		panic("a fault before the delivery")
	}})
	func() {
		defer func() { _ = recover() }()
		_ = Run(context.Background(), c, path, o)
	}()
	st := stateOf(t, c, o)
	left, _ := filepath.Glob(filepath.Join(out, ".*artio-partial*"))
	if len(left) != 1 {
		t.Fatalf("left behind: %v", left)
	}
	if st.Data != runstate.DataIncomplete || len(st.FilesMayLieIn) != 1 || st.FilesMayLieIn[0] != left[0] ||
		!strings.Contains(st.Guidance, left[0]) {
		t.Fatalf("state %+v, want %v named", st, left)
	}
}

// onRecord calls do when a message is logged.
type onRecord struct {
	slog.Handler
	message string
	do      func()
}

func (h onRecord) Handle(ctx context.Context, r slog.Record) error {
	if r.Message == h.message {
		h.do()
	}
	return h.Handler.Handle(ctx, r)
}
func (h onRecord) WithAttrs(a []slog.Attr) slog.Handler {
	return onRecord{h.Handler.WithAttrs(a), h.message, h.do}
}
