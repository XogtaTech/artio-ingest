package rclone_test

import (
	"os"
	"os/exec"
	"strings"
	"testing"

	gorclone "github.com/xogtatech/artio-ingest/artio-ship/internal/backend/rclone"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
)

func TestHelperProcess(t *testing.T) {
	if os.Getenv("GO_WANT_HELPER_PROCESS") != "1" {
		return
	}
	switch os.Getenv("TEST_HELPER_CMD") {
	case "success":
		os.Stdout.WriteString(`{"level":"info","msg":"Transferred","stats":{"bytes":2097152,"transfers":2,"errors":0}}` + "\n")
		os.Exit(0)
	case "copied":
		os.Stdout.WriteString(`{"level":"info","msg":"Copied (new)","object":"a b.csv"}` + "\n" +
			`{"level":"info","msg":"Multi-thread Copied (replaced existing)","object":"sub/big"}` + "\n" +
			`{"level":"info","msg":"Updated modification time in destination","object":"c"}` + "\n")
		os.Exit(0)
	case "failure":
		os.Stderr.WriteString("rclone: failed\n")
		os.Exit(1)
	default:
		os.Exit(0)
	}
}

func mockFactory(outcome string) func(string, ...string) *exec.Cmd {
	return func(name string, args ...string) *exec.Cmd {
		// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- _test.go only: re-executes this test binary (os.Args[0]) as TestHelperProcess to stand in for rclone; no shell
		cmd := exec.Command(os.Args[0], append([]string{"-test.run=TestHelperProcess", "--"}, args...)...)
		cmd.Env = append(os.Environ(),
			"GO_WANT_HELPER_PROCESS=1",
			"TEST_HELPER_CMD="+outcome,
		)
		return cmd
	}
}

func TestRCloneBackend_DryRun(t *testing.T) {
	be := gorclone.NewBackendWithFactory("rclone", mockFactory("success"))
	dest := &provider.DestURL{Full: "s3:my-bucket/prefix", Safe: "s3:my-bucket/prefix"}
	opts := &provider.CopyOptions{DryRun: true, LogLevel: "ERROR", Overwrite: "ifSourceNewer"}

	result, err := be.Copy("/source", dest, opts, nil, "job1", t.TempDir())
	if err != nil {
		t.Fatalf("Copy DryRun: %v", err)
	}
	if !result.IsDryRun {
		t.Error("expected IsDryRun=true")
	}
}

func TestRCloneBackend_IncludePatterns_Semicolon(t *testing.T) {
	var capturedArgs []string
	factory := func(name string, args ...string) *exec.Cmd {
		capturedArgs = args
		return mockFactory("success")(name, args...)
	}

	be := gorclone.NewBackendWithFactory("rclone", factory)
	dest := &provider.DestURL{Full: "s3:my-bucket/prefix"}
	opts := &provider.CopyOptions{
		IncludePattern: "*.parquet;*.orc",
		LogLevel:       "INFO",
		Overwrite:      "ifSourceNewer",
	}

	_, _ = be.Copy("/source", dest, opts, nil, "j1", t.TempDir())

	parquetFound := false
	orcFound := false
	for _, a := range capturedArgs {
		if a == "--filter=+ *.parquet" {
			parquetFound = true
		}
		if a == "--filter=+ *.orc" {
			orcFound = true
		}
	}
	if !parquetFound {
		t.Errorf("--filter=+ *.parquet not in args: %v", capturedArgs)
	}
	if !orcFound {
		t.Errorf("--filter=+ *.orc not in args: %v", capturedArgs)
	}
}

func TestRCloneBackend_BandwidthCap(t *testing.T) {
	var capturedArgs []string
	factory := func(name string, args ...string) *exec.Cmd {
		capturedArgs = args
		return mockFactory("success")(name, args...)
	}

	be := gorclone.NewBackendWithFactory("rclone", factory)
	dest := &provider.DestURL{Full: "gcs:my-bucket/path"}
	opts := &provider.CopyOptions{
		CapMbps:   200,
		LogLevel:  "INFO",
		Overwrite: "true",
	}

	_, _ = be.Copy("/source", dest, opts, nil, "j1", t.TempDir())

	// 200 Mbps = 200 * 125000 = 25000000 B/s
	found := false
	for _, a := range capturedArgs {
		if strings.HasPrefix(a, "--bwlimit=") {
			found = true
			if !strings.Contains(a, "25000000") {
				t.Errorf("bandwidth cap value wrong: %s", a)
			}
		}
	}
	if !found {
		t.Errorf("--bwlimit not in args: %v", capturedArgs)
	}
}

func TestRCloneBackend_OverwriteFalse_IgnoreExisting(t *testing.T) {
	var capturedArgs []string
	factory := func(name string, args ...string) *exec.Cmd {
		capturedArgs = args
		return mockFactory("success")(name, args...)
	}

	be := gorclone.NewBackendWithFactory("rclone", factory)
	dest := &provider.DestURL{Full: ":s3:bucket/path"}
	opts := &provider.CopyOptions{Overwrite: "false", LogLevel: "ERROR"}

	_, _ = be.Copy("/source", dest, opts, nil, "j1", t.TempDir())

	found := false
	for _, a := range capturedArgs {
		if a == "--ignore-existing" {
			found = true
		}
	}
	if !found {
		t.Errorf("--ignore-existing not in args for overwrite=false: %v", capturedArgs)
	}
}

func TestRCloneBackend_OverwriteIfSourceNewer_Update(t *testing.T) {
	var capturedArgs []string
	factory := func(name string, args ...string) *exec.Cmd {
		capturedArgs = args
		return mockFactory("success")(name, args...)
	}

	be := gorclone.NewBackendWithFactory("rclone", factory)
	dest := &provider.DestURL{Full: "gcs:bucket/path"}
	opts := &provider.CopyOptions{Overwrite: "ifSourceNewer", LogLevel: "ERROR"}

	_, _ = be.Copy("/source", dest, opts, nil, "j1", t.TempDir())

	found := false
	for _, a := range capturedArgs {
		if a == "--update" {
			found = true
		}
	}
	if !found {
		t.Errorf("--update not in args for overwrite=ifSourceNewer: %v", capturedArgs)
	}
}

func TestRCloneBackend_ConfigFileDisabled(t *testing.T) {
	var captured *exec.Cmd
	factory := func(name string, args ...string) *exec.Cmd {
		cmd := mockFactory("success")(name, args...)
		captured = cmd
		return cmd
	}

	be := gorclone.NewBackendWithFactory("rclone", factory)
	dest := &provider.DestURL{Full: "s3:bucket/path"}
	opts := &provider.CopyOptions{Overwrite: "true", LogLevel: "ERROR"}

	_, _ = be.Copy("/source", dest, opts, nil, "j1", t.TempDir())

	if captured == nil {
		t.Fatal("command factory never invoked")
	}
	for _, e := range captured.Env {
		if e == "RCLONE_CONFIG=/dev/null" {
			return
		}
	}
	t.Errorf("RCLONE_CONFIG=/dev/null not in env — rclone config file not disabled: %v", captured.Env)
}

func TestRCloneBackend_ExtraEnvInjected(t *testing.T) {
	var captured *exec.Cmd
	factory := func(name string, args ...string) *exec.Cmd {
		cmd := mockFactory("success")(name, args...)
		captured = cmd
		return cmd
	}

	be := gorclone.NewBackendWithFactory("rclone", factory)
	dest := &provider.DestURL{Full: "s3:bucket"}
	opts := &provider.CopyOptions{Overwrite: "true", LogLevel: "ERROR"}
	extra := []string{
		"AWS_ACCESS_KEY_ID=AKID",
		"AWS_SECRET_ACCESS_KEY=SECRET",
	}

	_, _ = be.Copy("/source", dest, opts, extra, "j1", t.TempDir())

	if captured == nil {
		t.Fatal("command factory never invoked")
	}
	envHas := func(want string) bool {
		for _, e := range captured.Env {
			if e == want {
				return true
			}
		}
		return false
	}
	if !envHas("AWS_ACCESS_KEY_ID=AKID") {
		t.Errorf("AWS_ACCESS_KEY_ID not injected: %v", captured.Env)
	}
	// The secret is injected but zeroed in place once the process has started.
	if !envHas("AWS_SECRET_ACCESS_KEY=") {
		t.Errorf("AWS_SECRET_ACCESS_KEY not zeroed post-start: %v", captured.Env)
	}
}

// rclone's --max-age keeps what is younger than a time, so it is the bound for
// --include-after; the two were the wrong way round. An exclude comes before
// the includes, because the first filter that matches decides.
func TestRCloneBackend_SelectionFlags(t *testing.T) {
	var got []string
	be := gorclone.NewBackendWithFactory("rclone", func(name string, args ...string) *exec.Cmd {
		got = args
		return mockFactory("success")(name, args...)
	})
	_, _ = be.Copy("/source", &provider.DestURL{Full: ":s3:b"}, &provider.CopyOptions{
		Recursive: true, IncludePattern: "*.csv", ExcludePattern: "tmp*",
		IncludeAfter: "2026-01-01T00:00:00Z", IncludeBefore: "2026-02-01T00:00:00Z",
	}, nil, "j1", t.TempDir())
	all := strings.Join(got, "|")
	for _, want := range []string{
		"--filter=- tmp*|--filter=+ *.csv|--filter=- *",
		"--max-age=2026-01-01T00:00:00Z", "--min-age=2026-02-01T00:00:00Z",
	} {
		if !strings.Contains(all, want) {
			t.Errorf("%s not in %s", want, all)
		}
	}
}

// What rclone says went wrong reaches the caller.
func TestRCloneBackend_FailureDetail(t *testing.T) {
	be := gorclone.NewBackendWithFactory("rclone", mockFactory("failure"))
	r, err := be.Copy("/source", &provider.DestURL{Full: ":s3:b"}, &provider.CopyOptions{}, nil, "j1", t.TempDir())
	if err != nil || r.Success() || r.Detail != "rclone: failed" {
		t.Errorf("result %+v, err %v", r, err)
	}
}

// The files sent are the ones rclone logs as copied, so its log is on whatever
// --log-level is.
func TestRCloneBackend_NamesTheFilesSent(t *testing.T) {
	var args []string
	be := gorclone.NewBackendWithFactory("rclone", func(name string, a ...string) *exec.Cmd {
		args = a
		return mockFactory("copied")(name, a...)
	})
	r, err := be.Copy("/source", &provider.DestURL{Full: ":s3:b"},
		&provider.CopyOptions{LogLevel: "ERROR", Overwrite: "true"}, nil, "j", t.TempDir())
	if err != nil || strings.Join(r.Sent, "|") != "a b.csv|sub/big" {
		t.Errorf("sent %q, err %v", r.Sent, err)
	}
	if all := strings.Join(args, " "); !strings.Contains(all, "--log-level=INFO") || !strings.Contains(all, "--no-check-dest") {
		t.Errorf("args %s", all)
	}
}
