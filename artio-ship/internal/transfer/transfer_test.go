package transfer_test

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/transfer"

	"github.com/Azure/azure-sdk-for-go/sdk/azcore"
)

// ── ABFSS ─────────────────────────────────────────────────────────────────────

func TestConvertABFSS(t *testing.T) {
	tests := []struct {
		input   string
		want    string
		wantErr bool
	}{
		{
			"abfss://raw@myaccount.dfs.core.windows.net/landing/2024",
			"https://myaccount.dfs.core.windows.net/raw/landing/2024", false,
		},
		{
			"ABFSS://Raw@MyAccount.dfs.core.windows.net/DATA",
			"https://MyAccount.dfs.core.windows.net/Raw/DATA", false,
		},
		{
			"https://myaccount.dfs.core.windows.net/raw/data",
			"https://myaccount.dfs.core.windows.net/raw/data", false,
		},
		{"/local/path", "/local/path", false},
		{"s3a://bucket/path", "s3a://bucket/path", false},
		{"abfs://raw@acct.dfs.core.windows.net/path", "", true},
		{"", "", true},
	}
	for _, tt := range tests {
		t.Run(tt.input, func(t *testing.T) {
			got, err := transfer.ConvertABFSS(tt.input)
			if (err != nil) != tt.wantErr {
				t.Fatalf("ConvertABFSS(%q) error=%v wantErr=%v", tt.input, err, tt.wantErr)
			}
			if !tt.wantErr && got != tt.want {
				t.Errorf("got %q, want %q", got, tt.want)
			}
		})
	}
}

func TestIsRemote(t *testing.T) {
	if !transfer.IsRemote("https://acct.dfs.core.windows.net/c/p") {
		t.Error("https should be remote")
	}
	if !transfer.IsRemote("http://localhost:10000/devstore/c") {
		t.Error("http should be remote")
	}
	if transfer.IsRemote("/local/path") {
		t.Error("local path should not be remote")
	}
	if transfer.IsRemote("abfss://c@a.dfs.core.windows.net/p") {
		t.Error("abfss should not be remote")
	}
}

// ── Checksummer ───────────────────────────────────────────────────────────────

func TestCompute_RemoteSource(t *testing.T) {
	summary, err := transfer.Compute("https://acct.dfs.core.windows.net/raw/path", nil)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if summary.SourceType != "REMOTE" {
		t.Errorf("expected REMOTE, got %s", summary.SourceType)
	}
	if len(summary.Files) != 0 {
		t.Error("remote source should have no files")
	}
	if summary.FilesHash != nil {
		t.Error("remote source should have nil FilesHash")
	}
}

func TestCompute_SingleFile(t *testing.T) {
	dir := t.TempDir()
	f := filepath.Join(dir, "data.parquet")
	if err := os.WriteFile(f, []byte("hello world"), 0o644); err != nil {
		t.Fatal(err)
	}

	summary, err := transfer.Compute(f, nil)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}

	if summary.SourceType != "LOCAL" {
		t.Error("expected LOCAL")
	}
	if summary.FileCount != 1 {
		t.Errorf("expected 1 file, got %d", summary.FileCount)
	}
	if summary.TotalBytes != 11 {
		t.Errorf("expected 11 bytes, got %d", summary.TotalBytes)
	}
	if len(summary.Files[0].SHA256) != 64 {
		t.Error("sha256 should be 64 chars")
	}
	// "hello world" known SHA-256
	if summary.Files[0].SHA256 != "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9" {
		t.Errorf("unexpected sha256: %s", summary.Files[0].SHA256)
	}
}

func TestCompute_Directory_SortedPaths(t *testing.T) {
	dir := t.TempDir()
	sub := filepath.Join(dir, "subdir")
	os.MkdirAll(sub, 0o755)
	os.WriteFile(filepath.Join(dir, "z_last.parquet"), []byte("z"), 0o644)
	os.WriteFile(filepath.Join(dir, "a_first.parquet"), []byte("a"), 0o644)
	os.WriteFile(filepath.Join(sub, "m_mid.orc"), []byte("m"), 0o644)

	summary, err := transfer.Compute(dir, nil)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}

	if summary.FileCount != 3 {
		t.Errorf("expected 3, got %d", summary.FileCount)
	}

	paths := make([]string, len(summary.Files))
	for i, f := range summary.Files {
		paths[i] = f.RelativePath
	}
	for i := 1; i < len(paths); i++ {
		if paths[i] < paths[i-1] {
			t.Errorf("files not sorted: %v", paths)
		}
	}
}

func TestCompute_FilesHashDeterministic(t *testing.T) {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "a.parquet"), []byte("aaa"), 0o644)
	os.WriteFile(filepath.Join(dir, "b.parquet"), []byte("bbb"), 0o644)

	s1, _ := transfer.Compute(dir, nil)
	s2, _ := transfer.Compute(dir, nil)
	if *s1.FilesHash != *s2.FilesHash {
		t.Error("files_hash should be deterministic")
	}
}

func TestCompute_FilesHashChangesOnModification(t *testing.T) {
	dir := t.TempDir()
	f := filepath.Join(dir, "data.parquet")
	os.WriteFile(f, []byte("original"), 0o644)
	before, _ := transfer.Compute(dir, nil)

	os.WriteFile(f, []byte("modified"), 0o644)
	after, _ := transfer.Compute(dir, nil)

	if *before.FilesHash == *after.FilesHash {
		t.Error("files_hash should change when content changes")
	}
}

func TestCompute_ForwardSlashPaths(t *testing.T) {
	dir := t.TempDir()
	sub := filepath.Join(dir, "year=2024")
	os.MkdirAll(sub, 0o755)
	os.WriteFile(filepath.Join(sub, "data.parquet"), []byte("x"), 0o644)

	summary, _ := transfer.Compute(dir, nil)
	if !strings.Contains(summary.Files[0].RelativePath, "/") {
		t.Errorf("expected forward slash in path, got %q", summary.Files[0].RelativePath)
	}
	if strings.Contains(summary.Files[0].RelativePath, "\\") {
		t.Errorf("unexpected backslash in path: %q", summary.Files[0].RelativePath)
	}
}

func TestCompute_NonExistentPath(t *testing.T) {
	_, err := transfer.Compute("/nonexistent/path/to/data", nil)
	if err == nil {
		t.Fatal("expected error for non-existent path")
	}
}

func TestCompute_EmptyDirectory(t *testing.T) {
	dir := t.TempDir()
	summary, err := transfer.Compute(dir, nil)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if summary.FileCount != 0 {
		t.Error("empty dir should have 0 files")
	}
	if summary.FilesHash == nil {
		t.Fatal("files_hash should not be nil")
	}
	if *summary.FilesHash != strings.Repeat("0", 64) {
		t.Errorf("empty files_hash should be all zeros, got %s", *summary.FilesHash)
	}
}

// ── Retry ─────────────────────────────────────────────────────────────────────

func TestRetryPolicy_SucceedsFirstAttempt(t *testing.T) {
	p := transfer.NewRetryPolicy(3, 0)
	var calls int
	err := p.Execute(func(attempt int) error { calls++; return nil })
	if err != nil {
		t.Errorf("unexpected error: %v", err)
	}
	if calls != 1 {
		t.Errorf("expected 1 call, got %d", calls)
	}
}

func TestRetryPolicy_RetriesAndSucceeds(t *testing.T) {
	p := transfer.NewRetryPolicy(3, 0)
	var calls int
	err := p.Execute(func(attempt int) error {
		calls++
		if calls < 3 {
			return os.ErrInvalid
		}
		return nil
	})
	if err != nil {
		t.Errorf("unexpected error: %v", err)
	}
	if calls != 3 {
		t.Errorf("expected 3 calls, got %d", calls)
	}
}

func TestRetryPolicy_ExhaustsRetries(t *testing.T) {
	p := transfer.NewRetryPolicy(2, 0)
	var calls int
	err := p.Execute(func(attempt int) error { calls++; return os.ErrInvalid })
	if err == nil {
		t.Fatal("expected error")
	}
	if calls != 3 {
		t.Errorf("expected 3 calls (0 retries + 2 retries), got %d", calls)
	}
}

func TestRetryPolicy_ZeroRetries_OneAttempt(t *testing.T) {
	p := transfer.NewRetryPolicy(0, 0)
	var calls int
	_ = p.Execute(func(attempt int) error { calls++; return os.ErrInvalid })
	if calls != 1 {
		t.Errorf("expected 1 call, got %d", calls)
	}
}

// An answer that will not change is not asked for again: six attempts with
// their waits were five minutes of a wrong credential.
func TestRetryPolicy_PermanentAnswers(t *testing.T) {
	for code, want := range map[int]int{401: 1, 403: 1, 404: 1, 405: 1, 501: 1, 0: 3, 400: 3, 408: 3, 429: 3, 500: 3, 503: 3} {
		for name, err := range map[string]error{
			"status": &transfer.StatusError{Code: code, Msg: "refused"},
			"azure":  &azcore.ResponseError{StatusCode: code},
		} {
			calls := 0
			got := transfer.NewRetryPolicy(2, 0).Execute(func(int) error {
				calls++
				return fmt.Errorf("upload a: %w", err)
			})
			if calls != want || !errors.Is(got, err) {
				t.Errorf("%s %d: %d attempts, want %d (%v)", name, code, calls, want, got)
			}
		}
	}
}
