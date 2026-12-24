package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/backend"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
)

// fakeBackend takes every file and records the manifests it is handed.
type fakeBackend struct {
	manifests int
	during    func(source string) // what happens to the source meanwhile
	attempts  [][]string          // the files each attempt sends; all but the last fail. nil: one that sends every file
	matches   []string            // what Verify answers
	asked     []string            // what Verify was asked
}

func (f *fakeBackend) Name() backend.Name       { return "fake" }
func (f *fakeBackend) Available() error         { return nil }
func (f *fakeBackend) Version() (string, error) { return "fake", nil }
func (f *fakeBackend) Copy(source string, _ *provider.DestURL, o *provider.CopyOptions, _ []string, _, _ string) (*backend.CopyResult, error) {
	if f.during != nil {
		f.during(source)
	}
	if f.attempts == nil {
		return &backend.CopyResult{IsDryRun: o.DryRun, AllSent: true}, nil
	}
	r := &backend.CopyResult{Sent: f.attempts[0]}
	if f.attempts = f.attempts[1:]; len(f.attempts) > 0 {
		r.ExitCode = 1
	}
	return r, nil
}
func (f *fakeBackend) Verify(_ string, _ *provider.DestURL, files []string, _ []string) ([]string, error) {
	f.asked = files
	return f.matches, nil
}
func (f *fakeBackend) CopyFile(string, *provider.DestURL, map[string]string, []string) error {
	f.manifests++
	return nil
}

// ship runs the pipeline over a source holding a.csv and sub/b.tmp.
func ship(t *testing.T, change func(*config.Config)) (src string, sent int, status string, trigger bool, files int) {
	t.Helper()
	return shipWith(t, &fakeBackend{}, change)
}

func shipWith(t *testing.T, fake *fakeBackend, change func(*config.Config)) (src string, sent int, status string, trigger bool, files int) {
	t.Helper()
	backend.Register("fake", func(string) backend.Backend { return fake })
	src = filepath.Join(t.TempDir(), "src")
	if err := os.MkdirAll(filepath.Join(src, "sub"), 0o750); err != nil {
		t.Fatal(err)
	}
	for _, f := range []string{"a.csv", "sub/b.tmp"} {
		if err := os.WriteFile(filepath.Join(src, f), []byte(f), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	cfg := config.DefaultConfig()
	cfg.Provider, cfg.Bucket, cfg.Endpoint = provider.S3Compat, "b", "https://s3.example"
	cfg.CredentialSet = map[string]any{"s3_access_key_id": "a", "s3_secret_access_key": "b"}
	cfg.Backend, cfg.Source, cfg.JobID = "fake", src, "j"
	cfg.LogDir, cfg.LogLevel = t.TempDir(), "NONE"
	cfg.UploadManifest, cfg.DeleteOnSuccess = true, true
	change(cfg)
	if rc := runPipeline(cfg); rc != ExitOK {
		t.Fatalf("exit %d", rc)
	}
	raw, err := os.ReadFile(filepath.Join(cfg.LogDir, "manifest_j.json"))
	if err != nil {
		t.Fatal(err)
	}
	var m struct {
		Status   string `json:"status"`
		Trigger  bool   `json:"trigger_ready"`
		Checksum struct {
			Files []json.RawMessage `json:"files"`
		} `json:"checksum"`
	}
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatal(err)
	}
	return src, fake.manifests, m.Status, m.Trigger, len(m.Checksum.Files)
}

func exists(p string) bool { _, err := os.Stat(p); return err == nil }

// A dry run used to upload a SUCCESS manifest, the signal a downstream job
// starts on, and delete the source it had not sent.
func TestDryRunSendsAndDeletesNothing(t *testing.T) {
	src, sent, status, trigger, _ := ship(t, func(c *config.Config) { c.DryRun = true })
	if sent != 0 || status != "DRY_RUN" || trigger {
		t.Errorf("manifests sent %d, status %s, trigger_ready %v", sent, status, trigger)
	}
	if !exists(filepath.Join(src, "a.csv")) || !exists(filepath.Join(src, "sub", "b.tmp")) {
		t.Error("a dry run deleted the source")
	}
}

// The manifest lists what was sent, and --delete-on-success deletes that and
// no more.
func TestAnExcludedFileIsNeitherListedNorDeleted(t *testing.T) {
	src, _, _, _, files := ship(t, func(c *config.Config) { c.ExcludePattern = "*.tmp" })
	if files != 1 {
		t.Errorf("the manifest lists %d files, want 1", files)
	}
	if exists(filepath.Join(src, "a.csv")) || !exists(filepath.Join(src, "sub", "b.tmp")) {
		t.Error("want a.csv gone and sub/b.tmp kept")
	}
	if src, _, _, _, _ = ship(t, func(*config.Config) {}); exists(src) {
		t.Error("a source sent whole is deleted whole")
	}
}

// A file written to while the transfer ran is not the file the manifest
// describes, and may not be what was sent: it stays.
func TestAFileThatChangedMeanwhileIsKept(t *testing.T) {
	src, _, _, _, _ := shipWith(t, &fakeBackend{during: func(source string) {
		if err := os.WriteFile(filepath.Join(source, "a.csv"), []byte("A.CSV"), 0o600); err != nil { // the same size
			t.Error(err)
		}
	}}, func(*config.Config) {})
	if b, err := os.ReadFile(filepath.Join(src, "a.csv")); err != nil || string(b) != "A.CSV" {
		t.Errorf("a.csv: %q, %v", b, err)
	}
	if exists(filepath.Join(src, "sub")) {
		t.Error("sub/b.tmp did not change and should be gone, with its directory")
	}
}

func outcomes(t *testing.T, logDir string) map[string]string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(logDir, "manifest_j.json"))
	if err != nil {
		t.Fatal(err)
	}
	var m struct {
		Files    int64 `json:"files_transferred"`
		Checksum struct {
			Files []struct {
				Path, Outcome string
				Verified      bool
			}
		}
	}
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatal(err)
	}
	out := map[string]string{"files_transferred": fmt.Sprint(m.Files)}
	for _, f := range m.Checksum.Files {
		out[f.Path] = strings.TrimSpace(fmt.Sprintf("%s %v", f.Outcome, f.Verified))
	}
	return out
}

// The manifest says which files were sent and which were there already, and a
// source is deleted only when it was sent or the object was read back and is
// the same.
func TestSkippedFilesAreRecordedAndDeletedOnlyWhenVerified(t *testing.T) {
	for _, c := range []struct {
		name     string
		fake     *fakeBackend
		want     map[string]string
		aStays   bool
		bStays   bool
		askedFor int
	}{
		{"skipped and different", &fakeBackend{attempts: [][]string{{"a.csv"}}},
			map[string]string{"a.csv": "sent false", "sub/b.tmp": "skipped false", "files_transferred": "1"}, false, true, 1},
		{"skipped and the same", &fakeBackend{attempts: [][]string{{}}, matches: []string{"a.csv", "sub/b.tmp"}},
			map[string]string{"a.csv": "skipped true", "sub/b.tmp": "skipped true", "files_transferred": "0"}, false, false, 2},
		// The retry finds the first attempt's file there; this job sent it.
		{"sent by an attempt that failed", &fakeBackend{attempts: [][]string{{"a.csv"}, {"sub/b.tmp"}}},
			map[string]string{"a.csv": "sent false", "sub/b.tmp": "sent false", "files_transferred": "2"}, false, false, 0},
		{"the backend does not say", &fakeBackend{attempts: [][]string{nil}},
			map[string]string{"a.csv": "false", "sub/b.tmp": "false", "files_transferred": "0"}, true, true, 0},
	} {
		t.Run(c.name, func(t *testing.T) {
			var dir string
			src, _, _, _, _ := shipWith(t, c.fake, func(cfg *config.Config) { dir, cfg.RetryDelaySec = cfg.LogDir, 0 })
			if got := outcomes(t, dir); !reflect.DeepEqual(got, c.want) {
				t.Errorf("manifest %v, want %v", got, c.want)
			}
			if a, b := exists(filepath.Join(src, "a.csv")), exists(filepath.Join(src, "sub", "b.tmp")); a != c.aStays || b != c.bStays {
				t.Errorf("a.csv there %v, want %v; b.tmp there %v, want %v", a, c.aStays, b, c.bStays)
			}
			if len(c.fake.asked) != c.askedFor {
				t.Errorf("read back %v", c.fake.asked)
			}
		})
	}
}
