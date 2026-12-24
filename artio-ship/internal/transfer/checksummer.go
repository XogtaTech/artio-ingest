package transfer

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
)

const checksumBufSize = 64 * 1024 // 64 KB streaming buffer

// FileChecksum holds the checksum metadata for a single file.
type FileChecksum struct {
	RelativePath string `json:"path"`
	SizeBytes    int64  `json:"size_bytes"`
	SHA256       string `json:"sha256"`
	LastModified string `json:"last_modified"`

	// Outcome is what the transfer did with the file: OutcomeSent, or
	// OutcomeSkipped because --overwrite left the object already there. Empty
	// when the backend does not say (azcopy, when it skipped any).
	Outcome string `json:"outcome,omitempty"`
	// Verified: the file was skipped, and the object was read back and has the
	// file's bytes. Done before --delete-on-success deletes one.
	Verified bool `json:"verified,omitempty"`
}

// Outcomes of one file.
const (
	OutcomeSent    = "sent"
	OutcomeSkipped = "skipped"
)

// ChecksumSummary is the aggregate result for the source.
type ChecksumSummary struct {
	SourceType string         `json:"source_type"` // "LOCAL" or "REMOTE"
	FilesHash  *string        `json:"files_hash"`  // nil for REMOTE
	TotalBytes int64          `json:"total_bytes"`
	FileCount  int            `json:"file_count"`
	Files      []FileChecksum `json:"files"`
}

// HasChecksums returns true if per-file checksums are available.
func (s *ChecksumSummary) HasChecksums() bool { return s.SourceType == "LOCAL" }

// RemoteSummary returns a summary for remote sources where pre-transfer
// checksums are not available. Downstream should use Azure blob Content-MD5.
func RemoteSummary() *ChecksumSummary {
	return &ChecksumSummary{
		SourceType: "REMOTE",
		Files:      []FileChecksum{},
	}
}

// Compute calculates SHA-256 checksums for the files of the source that a
// transfer with these options carries; nil options carry every file.
// Returns a RemoteSummary if the source is an HTTP/HTTPS URL.
func Compute(sourcePath string, opts *provider.CopyOptions) (*ChecksumSummary, error) {
	if IsRemote(sourcePath) {
		return RemoteSummary(), nil
	}

	info, err := os.Stat(sourcePath)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, fmt.Errorf("source path does not exist: %s", sourcePath)
		}
		return nil, fmt.Errorf("stat source %s: %w", sourcePath, err)
	}

	var files []FileChecksum
	if info.IsDir() {
		files, err = checksumDir(sourcePath, opts)
	} else {
		var fc FileChecksum
		fc, err = checksumFile(sourcePath, filepath.Dir(sourcePath))
		if err == nil {
			files = []FileChecksum{fc}
		}
	}
	if err != nil {
		return nil, err
	}

	// Sort by path for deterministic files_hash
	sort.Slice(files, func(i, j int) bool {
		return files[i].RelativePath < files[j].RelativePath
	})

	filesHash, err := computeFilesHash(files)
	if err != nil {
		return nil, err
	}

	var total int64
	for _, f := range files {
		total += f.SizeBytes
	}

	return &ChecksumSummary{
		SourceType: "LOCAL",
		FilesHash:  &filesHash,
		TotalBytes: total,
		FileCount:  len(files),
		Files:      files,
	}, nil
}

// checksumDir walks a directory and returns checksums for every file opts selects.
func checksumDir(root string, opts *provider.CopyOptions) ([]FileChecksum, error) {
	var results []FileChecksum
	err := filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return nil
		}
		info, err := os.Stat(path)
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(root, path)
		if err != nil {
			return err
		}
		if !opts.Selects(filepath.ToSlash(rel), info.ModTime()) {
			return nil
		}
		fc, err := checksumFile(path, root)
		if err != nil {
			return err
		}
		results = append(results, fc)
		return nil
	})
	return results, err
}

// checksumFile computes the SHA-256 of a single file via streaming reads.
func checksumFile(path, base string) (FileChecksum, error) {
	f, err := os.Open(path) // #nosec G304 -- path is -source (a local file) or a file WalkDir found under it (checksumDir); read only to SHA-256 it for the manifest
	if err != nil {
		return FileChecksum{}, fmt.Errorf("open %s: %w", path, err)
	}
	defer f.Close()

	h := sha256.New()
	buf := make([]byte, checksumBufSize)
	var size int64
	for {
		n, err := f.Read(buf)
		if n > 0 {
			h.Write(buf[:n])
			size += int64(n)
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return FileChecksum{}, fmt.Errorf("read %s: %w", path, err)
		}
	}

	info, err := f.Stat()
	if err != nil {
		return FileChecksum{}, fmt.Errorf("stat %s: %w", path, err)
	}

	rel, err := filepath.Rel(base, path)
	if err != nil {
		rel = filepath.Base(path)
	}
	rel = filepath.ToSlash(rel) // always forward slashes in manifest

	return FileChecksum{
		RelativePath: rel,
		SizeBytes:    size,
		SHA256:       hex.EncodeToString(h.Sum(nil)),
		LastModified: info.ModTime().UTC().Format(time.RFC3339),
	}, nil
}

// DeleteSource removes the files a transfer sent, and the directories that
// leaves empty. A file the transfer did not select, or one that arrived after
// it began, stays. So does one whose contents are no longer what the manifest
// records: what was sent may not be what is here now. And so does one that was
// not sent, unless the object already there was read back and is the same.
// Those are named in kept, with the reason.
func DeleteSource(source string, sent *ChecksumSummary) (kept []string, err error) {
	info, err := os.Stat(source)
	if err != nil {
		return nil, err
	}
	root := source
	if !info.IsDir() {
		root = filepath.Dir(source)
	}
	for _, f := range sent.Files {
		if f.Outcome != OutcomeSent && !f.Verified {
			why := "it was not sent, and what is at the destination was not found to be the same"
			if f.Outcome == "" {
				why = "the backend did not say whether it was sent"
			}
			kept = append(kept, f.RelativePath+": "+why)
			continue
		}
		path := filepath.Join(root, filepath.FromSlash(f.RelativePath))
		now, err := checksumFile(path, root)
		if err != nil {
			return kept, err
		}
		if now.SHA256 != f.SHA256 {
			kept = append(kept, f.RelativePath+": it changed after its checksum was taken, so the manifest does not vouch for it; transfer it again")
			continue
		}
		if err := os.Remove(path); err != nil {
			return kept, err
		}
	}
	if !info.IsDir() {
		return kept, nil
	}
	var dirs []string
	err = filepath.WalkDir(source, func(path string, d os.DirEntry, err error) error {
		if err == nil && d.IsDir() {
			dirs = append(dirs, path)
		}
		return err
	})
	for i := len(dirs) - 1; i >= 0; i-- { // the deepest first
		_ = os.Remove(dirs[i]) // refused while it holds a file, which is the point
	}
	return kept, err
}

// computeFilesHash computes SHA-256 of all individual file SHA-256s
// concatenated in sorted-by-path order.
// Downstream can re-derive this from manifest entries without re-downloading.
func computeFilesHash(files []FileChecksum) (string, error) {
	if len(files) == 0 {
		return strings.Repeat("0", 64), nil
	}
	h := sha256.New()
	for _, f := range files { // already sorted by caller
		h.Write([]byte(f.SHA256))
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
