// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

// Package native is the SDK-native transfer backend: it speaks the cloud
// storage APIs directly through pure-Go SDKs compiled into the artio-ship
// binary. No azcopy, no rclone, no external binaries — which makes it the
// only backend that runs on AIX (neither azcopy nor rclone ships AIX
// builds), and the zero-dependency option everywhere else.
//
// Providers:
//   - azure            azblob SDK (SAS or service-principal auth)
//   - aws              aws-sdk-go-v2 (static keys or ambient IAM role)
//   - s3compat         aws-sdk-go-v2 with custom endpoint + path style
//   - gcs (hmac)       aws-sdk-go-v2 against the GCS S3-interop endpoint
//   - gcs (service_account) NOT supported natively yet — use the rclone
//     backend or hmac auth (avoids the gRPC-heavy GCS SDK for now).
//
// Documented differences vs external backends: no job-resume (a failed run
// re-uploads), and Azure SAS tokens must be valid for the Blob endpoint
// (the SDK uses blob.core.windows.net; azcopy used dfs.core.windows.net).
package native

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/Azure/azure-sdk-for-go/sdk/azidentity"
	"github.com/Azure/azure-sdk-for-go/sdk/storage/azblob"
	"github.com/Azure/azure-sdk-for-go/sdk/storage/azblob/blob"
	"github.com/Azure/azure-sdk-for-go/sdk/storage/azblob/bloberror"
	awsv2 "github.com/aws/aws-sdk-go-v2/aws"
	awsconfig "github.com/aws/aws-sdk-go-v2/config"
	awscreds "github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/feature/s3/manager"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/aws-sdk-go-v2/service/s3/types"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/backend"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
)

func init() {
	backend.Register(backend.Native, func(_ string) backend.Backend {
		return &Native{}
	})
}

// Native implements backend.Backend and backend.TransferContextSetter.
type Native struct {
	creds    *provider.Credentials
	prov     provider.Name
	bucket   string
	destPath string
	region   string
}

func (n *Native) Name() backend.Name { return backend.Native }

// SetTransferContext receives the structured credentials and destination
// components the SDK clients need (external backends get env/URL instead).
func (n *Native) SetTransferContext(creds *provider.Credentials, prov provider.Name, bucket, destPath, region string) {
	n.creds, n.prov, n.bucket, n.destPath, n.region = creds, prov, bucket, destPath, region
}

// Available always succeeds: the SDKs are compiled in.
func (n *Native) Available() error { return nil }

func (n *Native) Version() (string, error) {
	return "native (cloud SDKs compiled in; no external binary)", nil
}

// ── Copy ──────────────────────────────────────────────────────────────

func (n *Native) Copy(
	source string,
	dest *provider.DestURL,
	opts *provider.CopyOptions,
	_ []string, // extraEnv: unused — SDK clients hold credentials directly
	_ string, // jobID: no external job to track
	_ string, // planDir: no plan files
) (*backend.CopyResult, error) {
	if n.creds == nil {
		return nil, fmt.Errorf("native backend: transfer context not set")
	}
	files, totalBytes, err := collectFiles(source, opts)
	if err != nil {
		return nil, err
	}
	if opts != nil && opts.DryRun {
		return &backend.CopyResult{ExitCode: 0, FilesTransferred: int64(len(files)),
			BytesTransferred: totalBytes, FinalJobStatus: "DryRun", IsDryRun: true}, nil
	}

	up, err := n.uploader(opts)
	if err != nil {
		return nil, err
	}

	conc := 8
	if opts != nil && opts.Concurrency != "" {
		if v, err := strconv.Atoi(opts.Concurrency); err == nil && v > 0 {
			conc = v
		}
	}

	var (
		wg       sync.WaitGroup
		sem      = make(chan struct{}, conc)
		nFiles   atomic.Int64
		nBytes   atomic.Int64
		mu       sync.Mutex
		firstErr error
		sent     = []string{}
	)
	var (
		mode       string
		given      bool
		unreadable atomic.Bool // the default mode found the destination cannot be read
		warning    string
	)
	if opts != nil {
		mode, given = opts.Overwrite, opts.OverwriteGiven
	}
	ctx := context.Background()
	for _, f := range files {
		wg.Add(1)
		sem <- struct{}{}
		go func(f fileEntry) {
			defer wg.Done()
			defer func() { <-sem }()
			key := joinKey(n.destPath, f.rel)
			needed, err := true, error(nil)
			if !unreadable.Load() {
				needed, err = needsSending(ctx, up, mode, key, f)
			}
			if err != nil && !given {
				// Nobody asked for files to be skipped: a credential that may
				// only write delivers, as it always has.
				if unreadable.CompareAndSwap(false, true) {
					mu.Lock()
					warning = backend.UnreadableWarning(err.Error())
					mu.Unlock()
				}
				needed, err = true, nil
			}
			if err == nil && !needed {
				return
			}
			if err == nil {
				err = up.upload(ctx, f.abs, key, map[string]string{"mtime": up.formatTime(f.mtime)}, contentType(opts))
			}
			if err != nil {
				mu.Lock()
				if firstErr == nil {
					firstErr = fmt.Errorf("upload %s: %w", f.rel, err)
				}
				mu.Unlock()
				return
			}
			mu.Lock()
			sent = append(sent, f.rel)
			mu.Unlock()
			nFiles.Add(1)
			nBytes.Add(f.size)
		}(f)
	}
	wg.Wait()
	if firstErr != nil {
		return &backend.CopyResult{ExitCode: 1, FilesTransferred: nFiles.Load(),
			BytesTransferred: nBytes.Load(), FinalJobStatus: "Failed", Sent: sent, Warning: warning}, firstErr
	}
	return &backend.CopyResult{ExitCode: 0, FilesTransferred: nFiles.Load(),
		BytesTransferred: nBytes.Load(), FinalJobStatus: "Completed", Sent: sent, Warning: warning}, nil
}

// needsSending answers --overwrite for one file. As with rclone, whose uploads
// it understands and which understands these, an object's time is its file's,
// kept in its metadata, and the server's own only when there is none.
func needsSending(ctx context.Context, up uploader, mode, key string, f fileEntry) (bool, error) {
	if mode != "false" && mode != "ifSourceNewer" {
		return true, nil
	}
	have, err := up.stat(ctx, key)
	if err != nil {
		return false, fmt.Errorf("--overwrite=%s has to read the destination, and could not (it needs s3:GetObject and "+
			"s3:ListBucket on S3, Read on Azure; --overwrite=true only writes): %w", mode, err)
	}
	if have == nil {
		return true, nil
	}
	if mode == "false" {
		return false, nil
	}
	return f.mtime.After(have.modified) || f.mtime.Equal(have.modified) && f.size != have.size, nil
}

// objectInfo is what a store says of an object.
type objectInfo struct {
	size     int64
	modified time.Time
}

// newObjectInfo takes the file's own time from the metadata, in the form of
// either store, or else the store's.
func newObjectInfo(size *int64, stored *time.Time, metadata map[string]string) *objectInfo {
	o := &objectInfo{}
	if size != nil {
		o.size = *size
	}
	if stored != nil {
		o.modified = *stored
	}
	for k, v := range metadata {
		if !strings.EqualFold(k, "mtime") {
			continue
		}
		if t, err := time.Parse(time.RFC3339Nano, v); err == nil {
			o.modified = t
		} else if sec, frac, _ := strings.Cut(v, "."); sec != "" {
			s, err1 := strconv.ParseInt(sec, 10, 64)
			ns, err2 := strconv.ParseInt((frac + "000000000")[:9], 10, 64)
			if err1 == nil && err2 == nil {
				o.modified = time.Unix(s, ns)
			}
		}
	}
	return o
}

// Verify reads each object back and compares its SHA-256 with the file's.
func (n *Native) Verify(source string, _ *provider.DestURL, files []string, _ []string) ([]string, error) {
	up, err := n.uploader(nil)
	if err != nil {
		return nil, err
	}
	root := source
	if st, err := os.Stat(source); err != nil {
		return nil, err
	} else if !st.IsDir() {
		root = filepath.Dir(source)
	}
	var same []string
	var firstErr error
	for _, rel := range files {
		ok, err := sameBytes(context.Background(), up, filepath.Join(root, filepath.FromSlash(rel)), joinKey(n.destPath, rel))
		if err != nil && firstErr == nil {
			firstErr = fmt.Errorf("%s: %w", rel, err)
		}
		if ok {
			same = append(same, rel)
		}
	}
	return same, firstErr
}

func sameBytes(ctx context.Context, up uploader, path, key string) (bool, error) {
	f, err := os.Open(path) // #nosec G304 -- path is a file collectFiles found under -source, opened read-only to compare it
	if err != nil {
		return false, err
	}
	defer f.Close()
	object, err := up.open(ctx, key)
	if err != nil {
		return false, err
	}
	defer object.Close()
	here, there := sha256.New(), sha256.New()
	if _, err := io.Copy(here, f); err != nil {
		return false, err
	}
	if _, err := io.Copy(there, object); err != nil {
		return false, err
	}
	return bytes.Equal(here.Sum(nil), there.Sum(nil)), nil
}

// CopyFile uploads a single file (manifest upload path) with metadata.
func (n *Native) CopyFile(src string, _ *provider.DestURL, metadata map[string]string, _ []string) error {
	if n.creds == nil {
		return fmt.Errorf("native backend: transfer context not set")
	}
	up, err := n.uploader(nil)
	if err != nil {
		return err
	}
	// The trigger goes where every provider's BuildManifestURL puts it, and
	// where the log says it went: _manifests/ at the root of the bucket or
	// container, not beside the data under --dest-path.
	key := joinKey("_manifests", filepath.Base(src))
	return up.upload(context.Background(), src, key, metadata, "")
}

// ── Per-provider uploaders ────────────────────────────────────────────

type uploader interface {
	upload(ctx context.Context, localPath, key string, metadata map[string]string, contentType string) error
	// stat describes an object; nil when there is none.
	stat(ctx context.Context, key string) (*objectInfo, error)
	open(ctx context.Context, key string) (io.ReadCloser, error)
	// formatTime is the form rclone gives a file's time in this store.
	formatTime(time.Time) string
}

func (n *Native) uploader(opts *provider.CopyOptions) (uploader, error) {
	switch n.prov {
	case provider.Azure:
		return n.azureUploader(opts)
	case provider.AWS, provider.S3Compat, provider.GCS:
		return n.s3Uploader(opts)
	default:
		return nil, fmt.Errorf("native backend: unsupported provider %q", n.prov)
	}
}

// -- Azure ------------------------------------------------------------

type azureUp struct {
	client    *azblob.Client
	container string
	blockMB   int
	conc      int
}

func (n *Native) azureUploader(opts *provider.CopyOptions) (uploader, error) {
	account, container, ok := strings.Cut(n.bucket, "/")
	if !ok || account == "" || container == "" {
		return nil, fmt.Errorf("azure: --bucket must be <storage-account>/<container>")
	}
	serviceURL := fmt.Sprintf("https://%s.blob.core.windows.net/", account)

	var client *azblob.Client
	var err error
	switch n.creds.Auth {
	case provider.AuthAzureSAS:
		sas := strings.TrimPrefix(string(n.creds.SASToken), "?")
		client, err = azblob.NewClientWithNoCredential(serviceURL+"?"+sas, nil)
	case provider.AuthAzureServicePrincipal:
		cred, cerr := azidentity.NewClientSecretCredential(
			string(n.creds.SPTenantID), string(n.creds.SPClientID),
			string(n.creds.SPClientSecret), nil)
		if cerr != nil {
			return nil, fmt.Errorf("azure sp credential: %w", cerr)
		}
		client, err = azblob.NewClient(serviceURL, cred, nil)
	default:
		return nil, fmt.Errorf("azure native: unsupported auth %q", n.creds.Auth)
	}
	if err != nil {
		return nil, fmt.Errorf("azure client: %w", err)
	}
	a := &azureUp{client: client, container: container, blockMB: 8, conc: 8}
	if opts != nil && opts.BlockSizeMB > 0 {
		a.blockMB = opts.BlockSizeMB
	}
	return a, nil
}

func (a *azureUp) upload(ctx context.Context, localPath, key string, metadata map[string]string, contentType string) error {
	f, err := os.Open(localPath) // #nosec G304 -- localPath is a file collectFiles found under -source, or this run's manifest_<job>.json (CopyFile); opened read-only to upload it
	if err != nil {
		return err
	}
	defer f.Close()
	o := &azblob.UploadFileOptions{
		BlockSize:   int64(a.blockMB) * 1024 * 1024,
		Concurrency: uint16(a.conc), // #nosec G115 -- a.conc is the literal 8 set where azureUp is built in this file, well inside uint16
	}
	if len(metadata) > 0 {
		md := make(map[string]*string, len(metadata))
		for k, v := range metadata {
			v := v
			md[k] = &v
		}
		o.Metadata = md
	}
	_, err = a.client.UploadFile(ctx, a.container, key, f, o)
	return err
}

func (a *azureUp) blob(key string) *blob.Client {
	return a.client.ServiceClient().NewContainerClient(a.container).NewBlobClient(key)
}

func (a *azureUp) stat(ctx context.Context, key string) (*objectInfo, error) {
	p, err := a.blob(key).GetProperties(ctx, nil)
	if bloberror.HasCode(err, bloberror.BlobNotFound) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	md := map[string]string{}
	for k, v := range p.Metadata {
		if v != nil {
			md[k] = *v
		}
	}
	return newObjectInfo(p.ContentLength, p.LastModified, md), nil
}

func (a *azureUp) open(ctx context.Context, key string) (io.ReadCloser, error) {
	r, err := a.blob(key).DownloadStream(ctx, nil)
	if err != nil {
		return nil, err
	}
	return r.Body, nil
}

func (a *azureUp) formatTime(t time.Time) string { return t.Format(time.RFC3339Nano) }

// -- S3 family (aws, s3compat, gcs-hmac) ------------------------------

type s3Up struct {
	up     *manager.Uploader
	client *s3.Client
	bucket string
}

func (n *Native) s3Uploader(opts *provider.CopyOptions) (uploader, error) {
	var (
		keyID, secret, session string
		endpoint               string
	)
	switch {
	case n.prov == provider.GCS:
		if n.creds.Auth == provider.AuthGCSServiceAccount {
			return nil, fmt.Errorf(
				"gcs service_account is not supported by the native backend yet; " +
					"use the rclone backend, or hmac auth (S3-interop)")
		}
		keyID, secret = string(n.creds.GCSAccessKeyID), string(n.creds.GCSSecretAccessKey)
		endpoint = "https://storage.googleapis.com"
	default:
		keyID, secret, session = string(n.creds.AccessKeyID), string(n.creds.SecretAccessKey), string(n.creds.SessionToken)
		endpoint = n.creds.Endpoint // set for s3compat; empty for aws
	}

	region := n.region
	if region == "" {
		region = "us-east-1"
	}
	ctx := context.Background()
	var cfg awsv2.Config
	var err error
	if keyID != "" {
		cfg, err = awsconfig.LoadDefaultConfig(ctx,
			awsconfig.WithRegion(region),
			awsconfig.WithCredentialsProvider(
				awscreds.NewStaticCredentialsProvider(keyID, secret, session)))
	} else {
		// iam_role: ambient credentials (instance profile / IRSA / env).
		cfg, err = awsconfig.LoadDefaultConfig(ctx, awsconfig.WithRegion(region))
	}
	if err != nil {
		return nil, fmt.Errorf("aws config: %w", err)
	}
	client := s3.NewFromConfig(cfg, func(o *s3.Options) {
		if endpoint != "" {
			o.BaseEndpoint = awsv2.String(endpoint)
			o.UsePathStyle = true // MinIO/interop endpoints want path-style
		}
	})
	partMB := 8
	if opts != nil && opts.BlockSizeMB > 0 {
		partMB = opts.BlockSizeMB
	}
	u := manager.NewUploader(client, func(u *manager.Uploader) {
		u.PartSize = int64(partMB) * 1024 * 1024
		u.Concurrency = 8
	})
	return &s3Up{up: u, client: client, bucket: n.bucket}, nil
}

func (s *s3Up) upload(ctx context.Context, localPath, key string, metadata map[string]string, contentType string) error {
	f, err := os.Open(localPath) // #nosec G304 -- localPath is a file collectFiles found under -source, or this run's manifest_<job>.json (CopyFile); opened read-only to upload it
	if err != nil {
		return err
	}
	defer f.Close()
	in := &s3.PutObjectInput{
		Bucket: awsv2.String(s.bucket),
		Key:    awsv2.String(key),
		Body:   f,
	}
	if len(metadata) > 0 {
		in.Metadata = metadata
	}
	if contentType != "" {
		in.ContentType = awsv2.String(contentType)
	}
	_, err = s.up.Upload(ctx, in)
	return err
}

func (s *s3Up) stat(ctx context.Context, key string) (*objectInfo, error) {
	h, err := s.client.HeadObject(ctx, &s3.HeadObjectInput{Bucket: awsv2.String(s.bucket), Key: awsv2.String(key)})
	var missing *types.NotFound
	if errors.As(err, &missing) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return newObjectInfo(h.ContentLength, h.LastModified, h.Metadata), nil
}

func (s *s3Up) open(ctx context.Context, key string) (io.ReadCloser, error) {
	o, err := s.client.GetObject(ctx, &s3.GetObjectInput{Bucket: awsv2.String(s.bucket), Key: awsv2.String(key)})
	if err != nil {
		return nil, err
	}
	return o.Body, nil
}

func (s *s3Up) formatTime(t time.Time) string {
	return fmt.Sprintf("%d.%09d", t.Unix(), t.Nanosecond())
}

// ── File walking / helpers ────────────────────────────────────────────

type fileEntry struct {
	abs   string
	rel   string
	size  int64
	mtime time.Time
}

func collectFiles(source string, opts *provider.CopyOptions) ([]fileEntry, int64, error) {
	st, err := os.Stat(source)
	if err != nil {
		return nil, 0, err
	}
	var out []fileEntry
	var total int64
	if !st.IsDir() {
		out = append(out, fileEntry{abs: source, rel: filepath.Base(source), size: st.Size(), mtime: st.ModTime()})
		return out, st.Size(), nil
	}
	err = filepath.WalkDir(source, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return nil
		}
		info, err := os.Stat(p)
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(source, p)
		if err != nil {
			return err
		}
		if !opts.Selects(filepath.ToSlash(rel), info.ModTime()) {
			return nil
		}
		out = append(out, fileEntry{abs: p, rel: filepath.ToSlash(rel), size: info.Size(), mtime: info.ModTime()})
		total += info.Size()
		return nil
	})
	return out, total, err
}

func joinKey(destPath, rel string) string {
	dp := strings.Trim(destPath, "/")
	if dp == "" {
		return rel
	}
	return path.Join(dp, rel)
}

func contentType(opts *provider.CopyOptions) string {
	if opts == nil {
		return ""
	}
	return opts.ContentType
}
