package pipeline

import (
	"context"
	"fmt"
	"io"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strings"

	"gocloud.dev/blob"
	_ "gocloud.dev/blob/azureblob"
	_ "gocloud.dev/blob/gcsblob"
	_ "gocloud.dev/blob/s3blob"
)

// NewSink resolves a destination prefix to somewhere shards can be written.
//
// A filesystem path and an object store are the same interface here, which is
// the point: the extract writes where the contract says the data lands, and
// there is no second copy. Before this, a remote prefix meant writing the whole
// dataset locally and having snook-load read it back — all of it, into memory —
// to write it again.
func NewSink(prefix, base string) (Sink, error) {
	if !remote(prefix) {
		dir := strings.TrimPrefix(prefix, "file://")
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return nil, err
		}
		return &fileSink{dir: dir, base: base}, nil
	}
	return newBlobSink(prefix, base)
}

// SinkForOutput resolves an -out value to somewhere shards can be written and
// the base name they take.
//
// The value may be a local path or an object URL, and the caller does not have
// to care which: that is what removes the second write. A remote destination
// used to mean writing the whole dataset locally so snook-load could read it
// back and write it again.
func SinkForOutput(out string) (Sink, string, error) {
	if remote(out) {
		// Parse rather than split on the last slash: the query string carries
		// the store's configuration — endpoint, path-style addressing, region —
		// and slicing the raw string puts all of it inside the object key. The
		// resulting request then goes to the wrong host and returns a redirect
		// naming an endpoint that was supplied all along.
		u, err := url.Parse(out)
		if err != nil {
			return nil, "", fmt.Errorf("output %q: %w", out, err)
		}
		p := strings.TrimSuffix(strings.Trim(u.Path, "/"), ".parquet")
		i := strings.LastIndex(p, "/")
		dir, base := "", p
		if i >= 0 {
			dir, base = p[:i], p[i+1:]
		}
		if base == "" {
			return nil, "", fmt.Errorf("output %q names no file", out)
		}
		prefix := u.Scheme + "://" + u.Host
		if dir != "" {
			prefix += "/" + dir
		}
		if u.RawQuery != "" {
			prefix += "?" + u.RawQuery
		}
		s, err := NewSink(prefix, base)
		return s, base, err
	}
	dir, base := filepath.Split(strings.TrimSuffix(out, ".parquet"))
	if dir == "" {
		dir = "."
	}
	s, err := NewSink(dir, base)
	return s, base, err
}

func remote(prefix string) bool {
	if strings.HasPrefix(prefix, "file://") {
		return false
	}
	return strings.Contains(prefix, "://")
}

// ── filesystem ────────────────────────────────────────────────────────

type fileSink struct {
	dir  string
	base string
}

func (f *fileSink) Create(n int) (io.WriteCloser, string, error) {
	name := shardName(f.base, n)
	p := filepath.Join(f.dir, name)
	w, err := os.Create(p)
	if err != nil {
		return nil, "", err
	}
	return w, p, nil
}

// ── object store ──────────────────────────────────────────────────────

// blobSink streams each shard to the destination as it is written.
//
// The bytes go source → memory → cloud, once. Nothing lands on the source
// machine, which is worth more than the saved write: on a locked-down host the
// spare disk for a full copy of the table may simply not exist, and a
// protected column that never touches local storage cannot be recovered from
// it either.
type blobSink struct {
	bucket *blob.Bucket
	prefix string // key prefix inside the bucket
	scheme string // for reporting the full URL back
	host   string
	base   string
}

func newBlobSink(prefix, base string) (*blobSink, error) {
	u, err := url.Parse(prefix)
	if err != nil {
		return nil, fmt.Errorf("landed prefix %q: %w", prefix, err)
	}
	// gocloud opens a bucket, not a path: the host is the bucket and whatever
	// follows is a key prefix.
	bucketURL := u.Scheme + "://" + u.Host
	if q := u.RawQuery; q != "" {
		bucketURL += "?" + q
	}
	b, err := blob.OpenBucket(context.Background(), bucketURL)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", bucketURL, err)
	}
	return &blobSink{
		bucket: b, prefix: strings.Trim(u.Path, "/"),
		scheme: u.Scheme, host: u.Host, base: base,
	}, nil
}

func (b *blobSink) Create(n int) (io.WriteCloser, string, error) {
	name := shardName(b.base, n)
	key := name
	if b.prefix != "" {
		key = path.Join(b.prefix, name)
	}
	w, err := b.bucket.NewWriter(context.Background(), key, nil)
	if err != nil {
		return nil, "", fmt.Errorf("create %s: %w", key, err)
	}
	full := b.scheme + "://" + path.Join(b.host, key)
	return w, full, nil
}

// shardName numbers the shards so they sort in written order and carry the run
// that produced them.
func shardName(base string, n int) string {
	if n == 0 {
		return base + ".parquet"
	}
	return fmt.Sprintf("%s-%05d.parquet", base, n)
}
