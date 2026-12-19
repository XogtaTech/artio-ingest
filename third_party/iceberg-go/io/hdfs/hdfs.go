// Licensed to the Apache Software Foundation (ASF) under one
// or more contributor license agreements.  See the NOTICE file
// distributed with this work for additional information
// regarding copyright ownership.  The ASF licenses this file
// to you under the Apache License, Version 2.0 (the
// "License"); you may not use this file except in compliance
// with the License.  You may obtain a copy of the License at
//
//   http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.

// Package hdfs is a FileIO over HDFS, registered for the hdfs:// scheme.
//
// ARTIO PATCH: this package does not exist upstream. Import it for its side
// effect, the way io/gocloud is imported for object storage:
//
//	import _ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/io/hdfs"
//
// It is here because a Hive Metastore is usually a Hive Metastore *on HDFS*.
// Every other catalog this engine speaks keeps its warehouse in an object
// store, and the FileIO registry reflected that: file, s3, gs and abfss and
// nothing else. Without this, a hdfs:// warehouse resolves to "unsupported
// scheme" and the Hive catalog is only usable over storage a bank running
// Hive on-premises would not be using.
package hdfs

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/url"
	"os"
	"path"
	"strings"
	"sync"
	"time"

	hdfsclient "github.com/xogtatech/artio-dr/third_party/hdfs"

	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/internal/hadoopsec"
	icebergio "github.com/xogtatech/artio-ingest/third_party/iceberg-go/io"
)

// The client this wraps takes no context, so the ctx the IO interface passes
// (since v0.8.0) bounds nothing but WalkDir, which stops between entries once
// it is canceled. The local FileIO ignores it the same way.

// Properties this FileIO reads, besides the Hadoop and Kerberos ones
// internal/hadoopsec documents (hadoop.conf-dir, kerberos.principal,
// kerberos.keytab, kerberos.krb5-conf, and the hdfs-site.xml settings).
const (
	// UserProp is the HDFS user to act as. HDFS without Kerberos trusts the
	// client's word for this, so it decides ownership of everything written.
	// With Kerberos the principal decides, and this is not read.
	UserProp = "hdfs.user"

	// NamenodeProp names the namenode(s), comma-separated, when the URI's
	// authority does not and no fs.defaultFS is configured.
	NamenodeProp = "hdfs.namenode"
)

// clients are cached for the life of the process, keyed by credentials and
// namenodes.
//
// A connection per file would be untenable — a scan opens every data file in
// the table — and there is no Close in the IO interface to hang a lifetime
// on, so the cache never evicts. This is what Hadoop's own FileSystem.get
// does for the same reason.
var (
	clientsMu sync.Mutex
	clients   = map[string]*hdfsclient.Client{}
)

func client(addresses []string, user string, sec *hadoopsec.Settings) (*hdfsclient.Client, error) {
	key := user + "@" + strings.Join(addresses, ",")
	if sec.HDFSKerberos() {
		key = sec.CacheKey() + "@" + strings.Join(addresses, ",")
	}

	clientsMu.Lock()
	defer clientsMu.Unlock()
	if c, ok := clients[key]; ok {
		return c, nil
	}
	// The settings hdfs-site.xml and core-site.xml carry: the namenode's
	// principal, the data transfer protection, the datanode read timeout.
	opts := hdfsclient.ClientOptionsFromConf(sec.Conf)
	opts.Addresses = addresses
	opts.User = user
	// Datanodes are reached by the hostname the namenode reports. Inside a
	// container network that name resolves; an IP from the namenode's own
	// view of the network often does not.
	opts.UseDatanodeHostname = true
	if sec.HDFSKerberos() {
		krb, err := sec.KerberosClient()
		if err != nil {
			return nil, err
		}
		// The same login authenticates to the namenodes and, for a file in
		// an encryption zone, to the KMS the namenode names (SPNEGO, as
		// HTTP/<kms host>), which decrypts the file's data key.
		opts.KerberosClient = krb
	} else {
		opts.KerberosClient = nil
	}
	c, err := hdfsclient.NewClient(opts)
	if err != nil {
		return nil, err
	}
	clients[key] = c

	return c, nil
}

// FS is an IO over one HDFS cluster.
type FS struct {
	c *hdfsclient.Client

	// authority is the host:port or nameservice the paths were written with,
	// so a path handed back to a caller carries the same URI it arrived as.
	authority string
}

var (
	_ icebergio.IO          = (*FS)(nil)
	_ icebergio.WriteFileIO = (*FS)(nil)
	_ icebergio.ReadFileIO  = (*FS)(nil)
	_ icebergio.ListableIO  = (*FS)(nil)
)

// New opens an FS for the cluster the URI names. An authority that is a
// nameservice declared in hdfs-site.xml (hdfs://nameservice1/...) reaches its
// namenodes, both of an HA pair, failing over to whichever is active.
func New(parsed *url.URL, props map[string]string) (*FS, error) {
	sec, err := hadoopsec.Load(props)
	if err != nil {
		return nil, fmt.Errorf("hdfs: %w", err)
	}
	var addresses []string
	if parsed.Host == "" && props[NamenodeProp] != "" {
		addresses = strings.Split(props[NamenodeProp], ",")
	} else {
		addresses, err = sec.Namenodes(parsed.Host)
		if errors.Is(err, hadoopsec.ErrNoNamenode) {
			return nil, fmt.Errorf("hdfs: no namenode: the URI has no authority, and neither %q nor fs.defaultFS is set", NamenodeProp)
		}
		if err != nil {
			return nil, fmt.Errorf("hdfs: %w", err)
		}
	}

	user := props[UserProp]
	if user == "" {
		// Matching Hadoop's own default, which is the OS user.
		user = os.Getenv("HADOOP_USER_NAME")
	}
	if user == "" {
		user = os.Getenv("USER")
	}

	c, err := client(addresses, user, sec)
	if err != nil {
		return nil, fmt.Errorf("hdfs: connecting to %s: %w", strings.Join(addresses, ","), err)
	}

	return &FS{c: c, authority: parsed.Host}, nil
}

// trim turns a URI this FS was given into the bare HDFS path. Callers pass
// both forms — a full hdfs://nn:8020/a/b from table metadata, and a bare
// /a/b from a caller that already trimmed — so both are accepted.
func (f *FS) trim(name string) string {
	if !strings.HasPrefix(name, "hdfs://") {
		return name
	}
	rest := strings.TrimPrefix(name, "hdfs://")
	if i := strings.IndexByte(rest, '/'); i >= 0 {
		return rest[i:]
	}

	return "/"
}

// uri is trim's inverse, for the paths WalkDir hands back.
func (f *FS) uri(p string) string {
	return "hdfs://" + f.authority + p
}

func (f *FS) Open(_ context.Context, name string) (icebergio.File, error) {
	r, err := f.c.Open(f.trim(name))
	if err != nil {
		return nil, err
	}

	return &file{r: r}, nil
}

func (f *FS) ReadFile(_ context.Context, name string) ([]byte, error) {
	return f.c.ReadFile(f.trim(name))
}

func (f *FS) Create(_ context.Context, name string) (icebergio.FileWriter, error) {
	p := f.trim(name)
	if err := f.c.MkdirAll(path.Dir(p), 0o755); err != nil {
		return nil, err
	}
	// HDFS Create refuses an existing path, while every other FileIO here
	// truncates. Remove first so the semantics match; a missing file is not
	// an error to report.
	if _, err := f.c.Stat(p); err == nil {
		if err := f.c.Remove(p); err != nil {
			return nil, err
		}
	}
	w, err := f.c.Create(p)
	if err != nil {
		return nil, err
	}

	return writer{w}, nil
}

func (f *FS) WriteFile(ctx context.Context, name string, content []byte) error {
	w, err := f.Create(ctx, name)
	if err != nil {
		return err
	}
	if _, err := w.Write(content); err != nil {
		w.Close()

		return err
	}

	return w.Close()
}

func (f *FS) Remove(_ context.Context, name string) error {
	return f.c.Remove(f.trim(name))
}

func (f *FS) WalkDir(ctx context.Context, root string, fn fs.WalkDirFunc) error {
	return f.c.Walk(f.trim(root), func(p string, info os.FileInfo, err error) error {
		// The client takes no context, so cancellation is checked per entry.
		if cerr := ctx.Err(); cerr != nil {
			return cerr
		}
		if err != nil {
			return fn(f.uri(p), nil, err)
		}

		return fn(f.uri(p), fs.FileInfoToDirEntry(info), nil)
	})
}

// file adapts the client's reader to fs.File, whose Stat returns an error,
// and makes it safe for concurrent use.
//
// The client's ReadAt is a Seek and a Read on one shared block reader, and a
// Parquet reader calls ReadAt from a goroutine per column: unguarded, two
// columns' reads close each other's block reader mid-read (a copy-on-write
// upsert reading the file it rewrites crashed this way). Every call is
// serialised; the column reads of one file then take turns.
type file struct {
	mu sync.Mutex
	r  *hdfsclient.FileReader
}

func (f *file) Stat() (fs.FileInfo, error) { return f.r.Stat(), nil }

func (f *file) Read(p []byte) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()

	return f.r.Read(p)
}

func (f *file) ReadAt(p []byte, off int64) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()

	return f.r.ReadAt(p, off)
}

func (f *file) Seek(offset int64, whence int) (int64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()

	return f.r.Seek(offset, whence)
}

func (f *file) Close() error {
	f.mu.Lock()
	defer f.mu.Unlock()

	return f.r.Close()
}

// writer adds ReadFrom, which the FileWriter interface requires and the
// client's writer does not have.
type writer struct{ *hdfsclient.FileWriter }

// Close retries while the lease is still open.
//
// HDFS acknowledges a write at the datanodes before the namenode closes the
// file's lease, and a Close in that window comes back as ErrReplicating: every
// byte is durable, the file is simply not closed yet. The client's own
// documentation says to either ignore it or retry, and the Java client
// retries with backoff. Ignoring it would leave the lease to expire on its
// own — a reader could reach the file first, and Iceberg's next step is
// always to read back what it just wrote.
func (w writer) Close() error {
	delay := 20 * time.Millisecond
	var err error
	for i := 0; i < 12; i++ {
		if err = w.FileWriter.Close(); err == nil || !hdfsclient.IsErrReplicating(err) {
			return err
		}
		time.Sleep(delay)
		if delay < time.Second {
			delay *= 2
		}
	}

	return err
}

func (w writer) ReadFrom(r io.Reader) (int64, error) {
	// The destination is wrapped so it presents only io.Writer. io.Copy
	// prefers a destination's ReadFrom, and passing w itself would have it
	// call this method again — a stack overflow rather than a copy.
	return io.Copy(struct{ io.Writer }{w.FileWriter}, r)
}
