// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

// Package backend defines the transfer binary abstraction for artio-ship.
//
// Each backend wraps a specific transfer binary (azcopy, rclone) and
// translates generic CopyOptions into binary-specific CLI arguments.
package backend

import (
	"fmt"
	"os"
	"os/exec"
	"runtime"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
)

// Name identifies a transfer backend binary.
type Name string

const (
	AzCopy Name = "azcopy" // Azure-optimised — azure provider only
	RClone Name = "rclone" // Universal — all providers
	Native Name = "native" // Universal — cloud SDKs compiled in, no external binary (the only option on AIX)
)

// CopyResult holds the outcome of a single backend invocation.
type CopyResult struct {
	ExitCode         int
	BytesTransferred int64
	FilesTransferred int64
	FinalJobStatus   string
	Detail           string // the backend's last error message, when it gave one

	HTTPStatus int    // of the store's refusal, when the backend gave one
	Warning    string // for the log, once a run

	// Which files were sent, by their path under the source: AllSent when every
	// one was, else Sent, which is nil when the backend does not say. A failed
	// attempt reports the ones it did send.
	AllSent  bool
	Sent     []string
	IsDryRun bool
}

// Success returns true if the backend exited cleanly.
func (r *CopyResult) Success() bool { return r.ExitCode == 0 }

// EmptyResult is used when writing a failure manifest with no transfer data.
func EmptyResult() *CopyResult { return &CopyResult{ExitCode: -1} }

// Backend is the interface every transfer binary wrapper must implement.
type Backend interface {
	// Name returns the backend identifier.
	Name() Name

	// Copy executes the transfer and returns the result.
	Copy(
		source string,
		dest *provider.DestURL,
		opts *provider.CopyOptions,
		extraEnv []string,
		jobID string,
		planDir string,
	) (*CopyResult, error)

	// CopyFile copies a single file (used for manifest upload).
	CopyFile(
		src string,
		dest *provider.DestURL,
		metadata map[string]string,
		extraEnv []string,
	) error

	// Verify reads the named files back from dest and returns those whose bytes
	// are the source's. Nil, nil: this backend cannot say.
	Verify(source string, dest *provider.DestURL, files []string, extraEnv []string) ([]string, error)

	// Version returns the backend binary version string.
	Version() (string, error)

	// Available returns nil if the binary is on PATH.
	Available() error
}

// UnreadableWarning is said once when the default --overwrite cannot see what
// is at the destination, and every file is sent.
func UnreadableWarning(why string) string {
	return "The destination cannot be read, so every file is sent, whether it is already there or not (" + why + "). " +
		"To skip those already there, let the credential read the destination: s3:GetObject and s3:ListBucket on S3, Read on Azure"
}

// HostEnv is what an external backend inherits of this host's network set-up:
// the CA bundle and the proxy, which artio-ship's own clients use too. The
// rest of the environment is withheld from it.
func HostEnv() []string {
	var env []string
	for _, name := range []string{"SSL_CERT_FILE", "SSL_CERT_DIR",
		"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy"} {
		if v := os.Getenv(name); v != "" {
			env = append(env, name+"="+v)
		}
	}
	return env
}

// registry maps backend names to constructor functions.
var registry = map[Name]func(binPath string) Backend{}

// Register is called by backend sub-packages to self-register.
func Register(name Name, factory func(binPath string) Backend) {
	registry[name] = factory
}

// NewBackendWithFactory creates a backend with an injectable command factory.
// Used in tests to avoid launching real subprocesses.
// Each backend sub-package must expose a package-level NewBackendWithFactory.
type FactoryFunc func(name string, args ...string) *exec.Cmd

// NewBackend returns the Backend for the given name.
func NewBackend(name Name, binPath string) (Backend, error) {
	f, ok := registry[name]
	if !ok {
		return nil, fmt.Errorf(
			"unknown backend %q — supported: azcopy, rclone, native", name)
	}
	return f(binPath), nil
}

// DefaultBackend returns the recommended backend for a given provider.
// On AIX the external binaries (azcopy, rclone) do not exist, so the
// SDK-native backend is the only choice. Elsewhere azcopy is preferred for
// Azure (job resume, tuned throughput) and rclone for the rest.
func DefaultBackend(prov provider.Name) Name {
	if runtime.GOOS == "aix" {
		return Native
	}
	if prov == provider.Azure {
		return AzCopy
	}
	return RClone
}

// TransferContextSetter is an OPTIONAL interface. External backends consume
// credentials via env vars and URL-embedded auth; an SDK-native backend
// needs the structured credentials and destination components instead. The
// caller injects them after construction when the backend supports it —
// the registry signature and the existing backends are untouched.
type TransferContextSetter interface {
	SetTransferContext(creds *provider.Credentials, prov provider.Name, bucket, destPath, region string)
}
