package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// extractFile runs the real files extract into a run directory laid out as
// artio-run's, and records the run as artio-run does.
func extractFile(t *testing.T, state, run, outcome string, flags ...string) string {
	t.Helper()
	dir := filepath.Join(state, "runs", run)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	src := filepath.Join(state, "in.csv")
	if err := os.WriteFile(src, []byte("id,name\n1,a\n2,b\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "extract.manifest.json")
	args := append([]string{"-data", src, "-out", filepath.Join(dir, "extract.parquet"),
		"-table", "t", "-manifest", path}, flags...)
	if rc := runFiles(args); rc != 0 {
		t.Fatalf("run %s: exit %d", run, rc)
	}
	recordRun(t, state, run, outcome, digestOf(t, path))
	return path
}

func recordRun(t *testing.T, state, run, outcome, sha string) {
	t.Helper()
	// A run is named for when it started and takes half a second.
	doc := fmt.Sprintf(`{"outcome":%q,"started_at":"2026-01-01T00:00:%s.0Z","completed_at":"2026-01-01T00:00:%s.5Z",
	  "steps":[{"name":"extract","manifest_sha256":%q}]}`, outcome, run, run, sha)
	if err := os.WriteFile(filepath.Join(state, "runs", run, "run.json"), []byte(doc), 0o600); err != nil {
		t.Fatal(err)
	}
	if outcome == "succeeded" {
		// The form `latest` takes where there are no symlinks.
		if err := os.WriteFile(filepath.Join(state, "latest"), []byte("runs/"+run+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

func digestOf(t *testing.T, path string) string {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return manifest.BytesSHA256(raw)
}

func firstRun() []string { return []string{"-run-chain", `{"status":"first"}`} }

func linkedTo(t *testing.T, prev string) []string {
	return []string{"-prev-manifest", prev, "-run-chain", fmt.Sprintf(
		`{"status":"linked","prev_run":%q,"expected_sha256":%q}`, filepath.Base(filepath.Dir(prev)), digestOf(t, prev))}
}

func broken(reason, prevRun string) []string {
	return []string{"-run-chain", fmt.Sprintf(`{"status":"break","reason":%q,"prev_run":%q}`, reason, prevRun)}
}

func verifyChain(t *testing.T, args ...string) (int, string) {
	t.Helper()
	var rc int
	out := captureStdout(t, func() { rc = runVerify(append([]string{"-chain"}, args...)) })
	return rc, out
}

func captureStdout(t *testing.T, f func()) string {
	t.Helper()
	file, err := os.CreateTemp(t.TempDir(), "out")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	old := os.Stdout
	os.Stdout = file
	defer func() { os.Stdout = old }()
	f()
	raw, err := os.ReadFile(file.Name())
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

func edit(t *testing.T, path, old, new string) {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), old) {
		t.Fatalf("%s does not contain %q", path, old)
	}
	if err := os.WriteFile(path, []byte(strings.Replace(string(raw), old, new, 1)), 0o600); err != nil {
		t.Fatal(err)
	}
}

// Every way a sequence can be whole or not, over manifests real extracts
// wrote.
func TestVerifyChainOverAStateDirectory(t *testing.T) {
	for _, tc := range []struct {
		name  string
		build func(t *testing.T, state string)
		ok    bool
		want  string
	}{
		{"three linked runs", func(t *testing.T, s string) {
			a := extractFile(t, s, "01", "succeeded", firstRun()...)
			b := extractFile(t, s, "02", "succeeded", linkedTo(t, a)...)
			extractFile(t, s, "03", "succeeded", linkedTo(t, b)...)
		}, true, "3 manifest(s), every link between them verified, 0 note(s)"},
		{"a failed run is not in the chain", func(t *testing.T, s string) {
			a := extractFile(t, s, "01", "succeeded", firstRun()...)
			extractFile(t, s, "02", "failed", linkedTo(t, a)...)
			extractFile(t, s, "03", "succeeded", linkedTo(t, a)...)
		}, true, "1 manifest(s) of runs that did not succeed"},
		{"a failed run whose batch was replayed is", func(t *testing.T, s string) {
			a := extractFile(t, s, "01", "succeeded", firstRun()...)
			b := extractFile(t, s, "02", "failed", linkedTo(t, a)...)
			extractFile(t, s, "03", "succeeded", linkedTo(t, b)...)
		}, true, "3 manifest(s), every link"},
		{"runs from before artio-run linked manifests", func(t *testing.T, s string) {
			extractFile(t, s, "01", "succeeded")
			b := extractFile(t, s, "02", "succeeded")
			extractFile(t, s, "03", "succeeded", linkedTo(t, b)...)
		}, true, "2 run(s) from here on record no link"},
		{"no link after runs that have one", func(t *testing.T, s string) {
			extractFile(t, s, "01", "succeeded", firstRun()...)
			extractFile(t, s, "02", "succeeded")
		}, false, "records no link, after runs that do"},
		{"overlapping runs fork", func(t *testing.T, s string) {
			a := extractFile(t, s, "01", "succeeded", firstRun()...)
			extractFile(t, s, "02", "succeeded", linkedTo(t, a)...)
			c := extractFile(t, s, "03", "succeeded", linkedTo(t, a)...)
			extractFile(t, s, "04", "succeeded", linkedTo(t, c)...)
		}, true, "fork: runs 02 and 03 all link to it"},
		{"a manifest edited", func(t *testing.T, s string) {
			a := extractFile(t, s, "01", "succeeded", firstRun()...)
			extractFile(t, s, "02", "succeeded", linkedTo(t, a)...)
			edit(t, a, `"rows": 2`, `"rows": 3`)
		}, false, "01: manifest edited"},
		{"a manifest edited and its own hash made to fit", func(t *testing.T, s string) {
			a := extractFile(t, s, "01", "succeeded", firstRun()...)
			extractFile(t, s, "02", "succeeded", linkedTo(t, a)...)
			edit(t, a, `"rows": 2`, `"rows": 3`)
			raw, _ := os.ReadFile(a)
			claimed, self, err := manifest.SelfHash(raw)
			if err != nil {
				t.Fatal(err)
			}
			edit(t, a, claimed, self)
			recordRun(t, s, "01", "succeeded", digestOf(t, a)) // and run.json with it
			recordRun(t, s, "02", "succeeded", digestOf(t, filepath.Join(s, "runs", "02", "extract.manifest.json")))
		}, false, "02: linked to run 01, whose manifest"},
		{"a manifest gone", func(t *testing.T, s string) {
			a := extractFile(t, s, "01", "succeeded", firstRun()...)
			b := extractFile(t, s, "02", "succeeded", linkedTo(t, a)...)
			extractFile(t, s, "03", "succeeded", linkedTo(t, b)...)
			os.Remove(b)
		}, false, "02: the run extracted and its manifest is missing"},
		{"a whole run gone from the middle", func(t *testing.T, s string) {
			a := extractFile(t, s, "01", "succeeded", firstRun()...)
			b := extractFile(t, s, "02", "succeeded", linkedTo(t, a)...)
			extractFile(t, s, "03", "succeeded", linkedTo(t, b)...)
			os.RemoveAll(filepath.Dir(b))
		}, false, "03: linked to run 02"},
		{"the newest run gone", func(t *testing.T, s string) {
			a := extractFile(t, s, "01", "succeeded", firstRun()...)
			b := extractFile(t, s, "02", "succeeded", linkedTo(t, a)...)
			os.RemoveAll(filepath.Dir(b))
		}, false, "latest: names run 02, which is not here"},
		{"the oldest runs gone, as retention leaves it", func(t *testing.T, s string) {
			a := extractFile(t, s, "01", "succeeded", firstRun()...)
			b := extractFile(t, s, "02", "succeeded", linkedTo(t, a)...)
			extractFile(t, s, "03", "succeeded", linkedTo(t, b)...)
			os.RemoveAll(filepath.Dir(a))
		}, true, "older than every run here; nothing before this one was checked"},
		{"a recorded break", func(t *testing.T, s string) {
			extractFile(t, s, "01", "succeeded", firstRun()...)
			extractFile(t, s, "02", "succeeded", broken("previous_manifest_altered", "01")...)
		}, false, "recorded chain break: previous_manifest_altered, after run 01"},
		{"a chain that starts at a break", func(t *testing.T, s string) {
			extractFile(t, s, "01", "succeeded", broken("no_local_history", "")...)
		}, true, "the chain starts here at a recorded break: no_local_history"},
		{"a second first run", func(t *testing.T, s string) {
			extractFile(t, s, "01", "succeeded", firstRun()...)
			extractFile(t, s, "02", "succeeded", firstRun()...)
		}, false, "says it is the first run, and run 01 finished before it started"},
		{"no run that succeeded", func(t *testing.T, s string) {
			extractFile(t, s, "01", "failed", firstRun()...)
		}, false, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			state := t.TempDir()
			tc.build(t, state)
			rc, out := verifyChain(t, state)
			if (rc == 0) != tc.ok || !strings.Contains(out, tc.want) {
				t.Errorf("exit %d, want ok=%t and %q in:\n%s", rc, tc.ok, tc.want, out)
			}
		})
	}
}

func TestVerifyChainOverListedManifests(t *testing.T) {
	s := t.TempDir()
	a := extractFile(t, s, "01", "succeeded", firstRun()...)
	// Linked by hand, as artio-extract without artio-run is used.
	b := extractFile(t, s, "02", "succeeded", "-prev-manifest", a)
	c := extractFile(t, s, "03", "succeeded", linkedTo(t, b)...)

	if rc, out := verifyChain(t, a, b, c); rc != 0 || !strings.Contains(out, "3 manifest(s)") {
		t.Errorf("a whole sequence: exit %d\n%s", rc, out)
	}
	if rc, out := verifyChain(t, b, c); rc != 0 || !strings.Contains(out, "the sequence starts here (linked)") {
		t.Errorf("a later part of one: exit %d\n%s", rc, out)
	}
	for name, args := range map[string][]string{
		"one left out": {a, c}, "out of order": {b, a}, "one that is not there": {a, b + ".gone", c},
	} {
		if rc, out := verifyChain(t, args...); rc != 1 || !strings.Contains(out, "FAIL") {
			t.Errorf("%s: exit %d\n%s", name, rc, out)
		}
	}
	if rc, _ := verifyChain(t); rc != 2 {
		t.Errorf("no argument: exit %d", rc)
	}
}

// One manifest still verifies on its own, and its one link.
func TestVerifyOneLink(t *testing.T) {
	s := t.TempDir()
	a := extractFile(t, s, "01", "succeeded", firstRun()...)
	b := extractFile(t, s, "02", "succeeded", linkedTo(t, a)...)
	c := extractFile(t, s, "03", "succeeded", broken("previous_manifest_missing", "02")...)
	if rc := runVerify([]string{"-manifest", b, "-prev-manifest", a}); rc != 0 {
		t.Errorf("a good link: exit %d", rc)
	}
	if rc := runVerify([]string{"-manifest", c, "-prev-manifest", b}); rc != 1 {
		t.Errorf("a break is not a link: exit %d", rc)
	}
	out := captureStdout(t, func() { runVerify([]string{"-manifest", c}) })
	if !strings.Contains(out, "records a chain break: previous_manifest_missing, after run 02") {
		t.Errorf("a break passed without a word:\n%s", out)
	}
}

// The self hash is over the document's bytes: a field added to it is seen,
// and a manifest an older version wrote, with fewer fields, is not taken for
// an edited one.
func TestTheSelfHashIsOverTheBytes(t *testing.T) {
	path := extractFile(t, t.TempDir(), "01", "succeeded", firstRun()...)
	edit(t, path, `"mode":`, `"approved_by": "nobody", "mode":`)
	if rc := runVerify([]string{"-manifest", path}); rc != 1 {
		t.Errorf("a field added to a manifest was not noticed: exit %d", rc)
	}

	old := "{\n  \"tool\": \"artio-extract\",\n  \"chain\": {\n    \"self_sha256\": \"%s\"\n  }\n}"
	raw := fmt.Sprintf(old, manifest.BytesSHA256([]byte(fmt.Sprintf(old, "")))) + "\n"
	if claimed, self, err := manifest.SelfHash([]byte(raw)); err != nil || claimed != self {
		t.Errorf("an older manifest: recorded %s, recomputed %s, %v", claimed, self, err)
	}
	if _, _, err := manifest.SelfHash([]byte(`{"tool":"artio-extract"}`)); err == nil {
		t.Error("a manifest with no self hash verified")
	}
}

func TestTheRunChainFlagIsStrict(t *testing.T) {
	prev := extractFile(t, t.TempDir(), "01", "succeeded", firstRun()...)
	digest := digestOf(t, prev)
	for name, tc := range map[string]struct{ prev, run, want string }{
		"not the file artio-run checked": {prev, `{"status":"linked","expected_sha256":"sha256:0"}`, "changed after artio-run checked it"},
		"linked to nothing":              {"", `{"status":"linked","expected_sha256":"` + digest + `"}`, "needs -prev-manifest"},
		"linked without a digest":        {prev, `{"status":"linked"}`, "needs -prev-manifest and expected_sha256"},
		"first, with a previous":         {prev, `{"status":"first"}`, "does not take -prev-manifest"},
		"a break without a reason":       {"", `{"status":"break"}`, "needs a reason"},
		"a status nobody defined":        {"", `{"status":"ok"}`, "is not first, linked or break"},
		"a field nobody defined":         {"", `{"status":"first","note":"x"}`, "unknown field"},
		"a previous that is not there":   {prev + ".gone", "", "read prev manifest"},
	} {
		if _, err := chainLink(tc.prev, tc.run); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: %v, want %q", name, err, tc.want)
		}
	}
}

// Every kind of source takes the link, and a bad one stops it before anything
// is read or connected to.
func TestEveryExtractTakesTheLink(t *testing.T) {
	gone := filepath.Join(t.TempDir(), "gone.json")
	for name, run := range map[string]func([]string) int{
		"unload": runUnload, "files": runFiles, "sql": runSQL, "kafka": runKafka, "connect": runConnect,
	} {
		if rc := run([]string{"-prev-manifest", gone}); rc != 1 {
			t.Errorf("%s with a previous manifest that is not there: exit %d, want 1", name, rc)
		}
	}
}

// A connector's manifest carries the link too, and so does one over several
// parts: a sharded extract writes one manifest that lists its shards.
func TestAConnectorManifestCarriesTheLink(t *testing.T) {
	prev := extractFile(t, t.TempDir(), "01", "succeeded", firstRun()...)
	_, m, _ := landedBy(t, "v1", "memv2plain", append([]string{"-options", "{}"}, linkedTo(t, prev)...)...)
	if m.Chain.Status != manifest.ChainLinked || m.Chain.PrevManifestSHA256 != digestOf(t, prev) || m.Chain.PrevRun != "01" {
		t.Errorf("chain = %+v", m.Chain)
	}
	raw, _ := json.Marshal(m.Chain)
	if !strings.HasPrefix(string(raw), `{"status":"linked","prev_run":"01","prev_manifest_sha256":"sha256:`) {
		t.Errorf("chain as written: %s", raw)
	}
}
