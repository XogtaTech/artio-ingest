// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

// Package rclone implements the artio-ship Backend for rclone.
// Used for AWS S3, Google Cloud Storage, and S3-compatible stores.
//
// rclone is a single static binary that speaks all cloud storage APIs.
// Install: https://rclone.org/install/ (or ship alongside artio-ship)
package rclone

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/backend"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
)

func init() {
	backend.Register(backend.RClone, func(binPath string) backend.Backend {
		return &RCloneBackend{binPath: binPath, cmdFactory: exec.Command}
	})
}

// RCloneBackend wraps the rclone binary.
type RCloneBackend struct {
	binPath    string
	cmdFactory func(string, ...string) *exec.Cmd

	// writeOnly: the store refused to be read, so nothing asks it again.
	writeOnly bool
}

// NewBackendWithFactory creates a backend with an injectable command factory (testing).
func NewBackendWithFactory(binPath string, factory func(string, ...string) *exec.Cmd) *RCloneBackend {
	return &RCloneBackend{binPath: binPath, cmdFactory: factory}
}

func (b *RCloneBackend) Name() backend.Name { return backend.RClone }

func (b *RCloneBackend) Available() error {
	_, err := exec.LookPath(b.binPath)
	if err != nil {
		return fmt.Errorf(
			"rclone not found at %q — install from https://rclone.org/install/",
			b.binPath)
	}
	return nil
}

func (b *RCloneBackend) Version() (string, error) {
	out, err := b.cmdFactory(b.binPath, "version", "--check=false").Output()
	if err != nil {
		return "", err
	}
	// rclone version output: "rclone v1.67.0\n- os/version: ..."
	line := strings.SplitN(string(out), "\n", 2)[0]
	return strings.TrimSpace(line), nil
}

// Copy executes rclone copy with full options. Where the store refuses to be
// read and --overwrite did not ask for that, it is run again without reading.
func (b *RCloneBackend) Copy(
	source string,
	dest *provider.DestURL,
	opts *provider.CopyOptions,
	extraEnv []string,
	jobID string,
	planDir string,
) (*backend.CopyResult, error) {
	r, err := b.copy(source, dest, opts, extraEnv)
	mayOnlyWrite := opts.Overwrite == "true" || !opts.OverwriteGiven
	if err != nil || r.HTTPStatus != http.StatusForbidden || !mayOnlyWrite || b.writeOnly {
		return r, err
	}
	why, sent := r.Detail, r.Sent
	b.writeOnly = true
	r, err = b.copy(source, dest, opts, extraEnv)
	if err != nil {
		return r, err
	}
	r.Sent = append(sent, r.Sent...)
	if r.Success() && opts.Overwrite != "true" {
		r.Warning = backend.UnreadableWarning(why)
	}
	return r, nil
}

func (b *RCloneBackend) copy(
	source string,
	dest *provider.DestURL,
	opts *provider.CopyOptions,
	extraEnv []string,
) (*backend.CopyResult, error) {
	if opts.DryRun {
		return &backend.CopyResult{IsDryRun: true}, nil
	}

	args := b.buildArgs(source, dest.Full, opts)
	env := b.buildEnv(extraEnv)

	cmd := b.cmdFactory(b.binPath, args...)
	// Append, as azcopy does: a factory's own environment survives, and a fresh
	// exec.Cmd has none.
	cmd.Env = append(cmd.Env, env...)

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, fmt.Errorf("rclone stdout pipe: %w", err)
	}
	cmd.Stderr = cmd.Stdout

	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("start rclone: %w", err)
	}

	zeroEnvSecrets(cmd.Env)

	result := &backend.CopyResult{Sent: []string{}}
	scanner := bufio.NewScanner(stdout)
	for scanner.Scan() {
		line := scanner.Text()
		parseRCloneStats(line, result)
	}

	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()

	select {
	case err := <-done:
		if err != nil {
			result.ExitCode = cmd.ProcessState.ExitCode()
		} else {
			result.ExitCode = 0
			result.FinalJobStatus = "Completed"
		}
	case <-time.After(8 * time.Hour):
		_ = cmd.Process.Kill()
		return nil, fmt.Errorf("rclone timed out after 8 hours")
	}

	return result, nil
}

// CopyFile copies a single file — used for manifest upload.
func (b *RCloneBackend) CopyFile(
	src string,
	dest *provider.DestURL,
	metadata map[string]string,
	extraEnv []string,
) error {
	// rclone copyto copies a single file to an exact destination path
	args := []string{
		"copyto", src, dest.Full,
		"--no-traverse",
		"--checksum",
	}
	if b.writeOnly {
		args = append(args, "--no-check-dest")
	}
	// --metadata-set (rclone 1.62+) does nothing without --metadata.
	if len(metadata) > 0 {
		args = append(args, "--metadata")
	}
	for k, v := range metadata {
		args = append(args, "--metadata-set", k+"="+v)
	}

	cmd := b.cmdFactory(b.binPath, args...)
	cmd.Env = b.buildEnv(extraEnv)

	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("rclone manifest upload failed: %s", string(out))
	}
	return nil
}

// Verify compares each file with the object's bytes, which rclone downloads for
// it: a recorded checksum would only repeat what was once sent.
func (b *RCloneBackend) Verify(source string, dest *provider.DestURL, files []string, extraEnv []string) ([]string, error) {
	if st, err := os.Stat(source); err != nil {
		return nil, err
	} else if !st.IsDir() {
		source = filepath.Dir(source)
	}
	cmd := b.cmdFactory(b.binPath, "check", source, dest.Full, "--download", "--one-way", "--copy-links",
		"--files-from-raw=-", "--match=-")
	cmd.Env = append(cmd.Env, b.buildEnv(extraEnv)...)
	cmd.Stdin = strings.NewReader(strings.Join(files, "\n") + "\n")
	var stderr strings.Builder
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	var match []string
	for _, l := range strings.Split(string(out), "\n") {
		if l != "" {
			match = append(match, l)
		}
	}
	// It also exits 1 when a file differs, which is an answer.
	if err != nil && len(match) == 0 {
		lines := strings.Split(strings.TrimSpace(stderr.String()), "\n")
		return nil, fmt.Errorf("rclone check: %w: %s", err, lines[len(lines)-1])
	}
	return match, nil
}

// buildArgs translates CopyOptions to rclone CLI flags.
func (b *RCloneBackend) buildArgs(source, destURL string, opts *provider.CopyOptions) []string {
	// --copy-links: a link is sent as the file it names, as its checksum in the
	// manifest is taken.
	args := []string{"copy", source, destURL, "--copy-links"}
	if !opts.Recursive {
		args = append(args, "--max-depth=1")
	}

	// INFO at least, whatever --log-level is: rclone's log is read here for the
	// files it copied, and not shown.
	if strings.EqualFold(opts.LogLevel, "DEBUG") {
		args = append(args, "--log-level=DEBUG")
	} else {
		args = append(args, "--log-level=INFO")
	}

	// Stats in JSON, at a level no --log-level hides: the manifest's counts are
	// read from them.
	args = append(args, "--use-json-log", "--stats=10s", "--stats-one-line", "--stats-log-level=ERROR")

	// Overwrite control
	switch opts.Overwrite {
	case "false":
		args = append(args, "--ignore-existing")
	case "ifSourceNewer":
		args = append(args, "--update") // skip if dest is newer
	case "true":
		// rclone leaves a file alone when the object's recorded size and
		// checksum match it, and those are the record of what was sent, not of
		// what is there now.
		args = append(args, "--no-check-dest")
	}
	if b.writeOnly && opts.Overwrite != "true" {
		args = append(args, "--no-check-dest")
	}

	// Concurrency
	if opts.Concurrency != "AUTO" {
		if n, err := strconv.Atoi(opts.Concurrency); err == nil {
			args = append(args, fmt.Sprintf("--transfers=%d", n))
		}
	}

	// Bandwidth cap
	if opts.CapMbps > 0 {
		// rclone uses bytes/s: 1 Mbps = 125000 bytes/s
		bps := opts.CapMbps * 125_000
		args = append(args, fmt.Sprintf("--bwlimit=%dB", bps))
	}

	// Checksum
	if opts.PutMD5 || opts.CheckMD5 != "" {
		args = append(args, "--checksum")
	}

	// Include/exclude patterns
	// as ordered filters, so an exclude wins (rclone applies --include before
	// --exclude, whichever comes first).
	for _, p := range provider.Patterns(opts.ExcludePattern) {
		args = append(args, "--filter=- "+p)
	}
	if inc := provider.Patterns(opts.IncludePattern); len(inc) > 0 {
		for _, p := range inc {
			args = append(args, "--filter=+ "+p)
		}
		args = append(args, "--filter=- *")
	}

	// Time filters: rclone's age is how old a file may be, so the earliest
	// time is --max-age and the latest --min-age.
	if t, err := provider.ParseTime(opts.IncludeAfter); err == nil {
		args = append(args, "--max-age="+t.Format(time.RFC3339))
	}
	if t, err := provider.ParseTime(opts.IncludeBefore); err == nil {
		args = append(args, "--min-age="+t.Format(time.RFC3339))
	}

	return args
}

func (b *RCloneBackend) buildEnv(extra []string) []string {
	env := []string{
		"HOME=" + os.Getenv("HOME"),
		"LANG=en_US.UTF-8",
		// Disable rclone config file — all config via env vars
		"RCLONE_CONFIG=/dev/null",
	}
	if p := os.Getenv("PATH"); p != "" {
		env = append(env, "PATH="+p)
	}
	env = append(env, backend.HostEnv()...)
	if b.writeOnly {
		// Not before an upload, for the bucket or the object, nor after it: the
		// store still checks the upload against its checksum.
		env = append(env, "RCLONE_S3_NO_CHECK_BUCKET=true", "RCLONE_S3_NO_HEAD_OBJECT=true", "RCLONE_S3_NO_HEAD=true")
	}
	return append(env, extra...)
}

func zeroEnvSecrets(env []string) {
	sensitiveKeys := []string{
		"AWS_SECRET_ACCESS_KEY=",
		"AWS_SESSION_TOKEN=",
		"RCLONE_GCS_SERVICE_ACCOUNT_CREDENTIALS=",
	}
	for i, e := range env {
		for _, key := range sensitiveKeys {
			if strings.HasPrefix(e, key) {
				env[i] = key
			}
		}
	}
}

// statusCode is how the AWS SDK, and so rclone's s3 backend, states a refusal.
var statusCode = regexp.MustCompile(`StatusCode: (\d{3})`)

// rcloneStats parses rclone JSON log output for transfer stats.
type rcloneStats struct {
	Level string `json:"level"`
	Msg   string `json:"msg"`
	// The file a message is about, by its path under the source.
	Object string `json:"object"`
	Stats  struct {
		Bytes     int64 `json:"bytes"`
		Transfers int64 `json:"transfers"`
		Errors    int64 `json:"errors"`
	} `json:"stats"`
}

func parseRCloneStats(line string, result *backend.CopyResult) {
	var s rcloneStats
	if err := json.Unmarshal([]byte(line), &s); err != nil {
		// A refusal before logging is set up is plain text.
		if line = strings.TrimSpace(line); line != "" {
			result.Detail = line
		}
		return
	}
	if !strings.Contains(line, `"stats"`) {
		// "Copied (new)", "Multi-thread Copied (replaced existing)".
		if s.Object != "" && strings.Contains(s.Msg, "Copied (") {
			result.Sent = append(result.Sent, s.Object)
		}
		if s.Level == "error" || s.Level == "critical" {
			result.Detail = strings.TrimSpace(s.Msg)
			if m := statusCode.FindStringSubmatch(s.Msg); m != nil {
				result.HTTPStatus, _ = strconv.Atoi(m[1])
			}
		}
		return
	}
	// Keep the latest stats — final line has the complete totals
	if s.Stats.Bytes > 0 {
		result.BytesTransferred = s.Stats.Bytes
	}
	if s.Stats.Transfers > 0 {
		result.FilesTransferred = s.Stats.Transfers
	}
}
