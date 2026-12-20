package azcopy_test

import (
	"os"
	"os/exec"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/backend"
	goazcopy "github.com/xogtatech/artio-ingest/artio-ship/internal/backend/azcopy"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
)

// TestHelperProcess is the subprocess used by mock command factory.
func TestHelperProcess(t *testing.T) {
	if os.Getenv("GO_WANT_HELPER_PROCESS") != "1" {
		return
	}
	switch os.Getenv("TEST_HELPER_CMD") {
	case "success":
		os.Stdout.WriteString(`{"MessageType":"EndOfJob","MessageContent":"{\"BytesOverWire\":4194304,\"TransfersCompleted\":3,\"FinalJobStatus\":\"Completed\"}"}` + "\n")
		os.Exit(0)
	case "failure":
		os.Stderr.WriteString("transfer failed\n")
		os.Exit(1)
	default:
		os.Exit(0)
	}
}

func mockFactory(outcome string) func(string, ...string) *exec.Cmd {
	return func(name string, args ...string) *exec.Cmd {
		// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- _test.go only: re-executes this test binary (os.Args[0]) as TestHelperProcess to stand in for azcopy; no shell
		cmd := exec.Command(os.Args[0], append([]string{"-test.run=TestHelperProcess", "--"}, args...)...)
		cmd.Env = append(os.Environ(),
			"GO_WANT_HELPER_PROCESS=1",
			"TEST_HELPER_CMD="+outcome,
		)
		return cmd
	}
}

func TestAzCopyBackend_Registration(t *testing.T) {
	be, err := backend.NewBackend(backend.AzCopy, "azcopy")
	if err != nil {
		t.Fatalf("NewBackend: %v", err)
	}
	if be.Name() != backend.AzCopy {
		t.Errorf("Name() = %q, want %q", be.Name(), backend.AzCopy)
	}
}

func TestAzCopyBackend_DryRun(t *testing.T) {
	be, _ := backend.NewBackend(backend.AzCopy, "azcopy")
	dest := &provider.DestURL{Full: "https://acct.dfs.core.windows.net/c/p", Safe: "safe-url"}
	opts := &provider.CopyOptions{DryRun: true, LogLevel: "ERROR", Overwrite: "ifSourceNewer", BlockSizeMB: 8, CheckMD5: "FailIfDifferent"}

	result, err := be.Copy("/source", dest, opts, nil, "job1", t.TempDir())
	if err != nil {
		t.Fatalf("Copy DryRun: %v", err)
	}
	if !result.IsDryRun {
		t.Error("expected IsDryRun=true")
	}
}

func TestAzCopyBackend_BuildArgs_IncludesAllOptions(t *testing.T) {
	// Test via CopyFile which uses a subset of args
	// For full args, test through mock factory
	var capturedArgs []string
	factory := func(name string, args ...string) *exec.Cmd {
		capturedArgs = args
		return mockFactory("success")(name, args...)
	}

	be := goazcopy.NewBackendWithFactory("azcopy", factory)
	dest := &provider.DestURL{Full: "https://acct.dfs.core.windows.net/c/landing?sv=mock", Safe: "safe"}
	opts := &provider.CopyOptions{
		Recursive:      true,
		Overwrite:      "ifSourceNewer",
		BlockSizeMB:    8,
		PutMD5:         true,
		CheckMD5:       "FailIfDifferent",
		IncludePattern: "*.parquet",
		ExcludePattern: "*.tmp",
		CapMbps:        500,
		LogLevel:       "INFO",
	}

	_, _ = be.Copy("/source", dest, opts, nil, "job1", t.TempDir())

	assertArg(t, capturedArgs, "--recursive")
	assertArg(t, capturedArgs, "--put-md5")
	assertArg(t, capturedArgs, "--include-pattern=*.parquet")
	assertArg(t, capturedArgs, "--exclude-pattern=*.tmp")
	assertArg(t, capturedArgs, "--cap-mbps=500")
}

func TestAzCopyBackend_SASInURL_NotArg(t *testing.T) {
	var capturedArgs []string
	factory := func(name string, args ...string) *exec.Cmd {
		capturedArgs = args
		return mockFactory("success")(name, args...)
	}

	be := goazcopy.NewBackendWithFactory("azcopy", factory)
	dest := &provider.DestURL{Full: "https://acct.dfs.core.windows.net/raw?sv=SUPERSECRET"}
	opts := &provider.CopyOptions{Overwrite: "ifSourceNewer", BlockSizeMB: 8, CheckMD5: "NoCheck", LogLevel: "ERROR"}

	_, _ = be.Copy("/src", dest, opts, nil, "j1", t.TempDir())

	// SAS should appear in dest URL arg (args[2]), not as a separate flag
	for _, arg := range capturedArgs[3:] {
		if strings.Contains(arg, "SUPERSECRET") {
			t.Errorf("SAS appeared as standalone arg: %q", arg)
		}
	}
}

func TestAzCopyBackend_SPSecretInEnv(t *testing.T) {
	var captured *exec.Cmd
	factory := func(name string, args ...string) *exec.Cmd {
		cmd := mockFactory("success")(name, args...)
		captured = cmd
		return cmd
	}

	be := goazcopy.NewBackendWithFactory("azcopy", factory)
	dest := &provider.DestURL{Full: "https://acct.dfs.core.windows.net/raw"}
	opts := &provider.CopyOptions{Overwrite: "ifSourceNewer", BlockSizeMB: 8, CheckMD5: "NoCheck", LogLevel: "ERROR"}
	spEnv := []string{"AZCOPY_SPA_CLIENT_SECRET=my-sp-secret"}

	_, _ = be.Copy("/src", dest, opts, spEnv, "j1", t.TempDir())

	if captured == nil {
		t.Fatal("command factory never invoked")
	}
	found := false
	for _, e := range captured.Env {
		if strings.HasPrefix(e, "AZCOPY_SPA_CLIENT_SECRET=") {
			found = true
		}
	}
	if !found {
		t.Error("AZCOPY_SPA_CLIENT_SECRET not found in subprocess env")
	}

	// The secret must be zeroed in place once the process has started.
	for _, e := range captured.Env {
		if e == "AZCOPY_SPA_CLIENT_SECRET=my-sp-secret" {
			t.Error("AZCOPY_SPA_CLIENT_SECRET still holds the secret after start")
		}
	}
}

func assertArg(t *testing.T, args []string, want string) {
	t.Helper()
	for _, a := range args {
		if a == want || strings.HasPrefix(a, want) {
			return
		}
	}
	t.Errorf("arg %q not found in: %v", want, args)
}
