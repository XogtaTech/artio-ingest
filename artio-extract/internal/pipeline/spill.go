package pipeline

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sync"
)

// SpillSink writes every shard to a local file as well as to the destination,
// and keeps that local file when the destination write fails.
//
// This exists because of a difference between sources that is easy to miss. A
// file source can be extracted again: the file is still sitting there, byte for
// byte. A database cannot. By the time somebody has found the expired
// credential or fixed the bucket policy, the rows the run read may have been
// updated, deleted, or aged out of the window the query asked for — so a failed
// upload of a database extract is not a retry, it is data loss. The bytes were
// correct when they were read and there is no way back to them.
//
// The local copy is therefore insurance on the read, not a staging area. In the
// ordinary case it is deleted as each shard's upload completes, so the disk it
// occupies is one shard, not the whole extract — which is the practical reason
// a large protected extract wants a shard size set. When an upload does fail,
// the file stays, the manifest records it as pending, and it can be pushed
// later against a destination that is working.
//
// It deliberately does not fail the run on an upload error. Failing closed is
// right when the alternative is writing unprotected data; here the alternative
// is discarding rows that cannot be read again, so the run continues, spills
// what remains, and reports loudly at the end.
type SpillSink struct {
	inner Sink
	dir   string
	base  string

	mu      sync.Mutex
	pending []Spilled
}

// Spilled is one shard that is on this machine and not at the destination.
type Spilled struct {
	// N is the shard's index in the run, so the caller can tell which of the
	// shards it wrote did not actually arrive. Counting a held shard as
	// delivered would put it in the manifest's parts list, which is a claim
	// that the bytes are at the destination.
	N int
	// Local is where the bytes are now.
	Local string
	// Name is where they were meant to go, so a later sync needs no guesswork.
	Name  string
	Bytes int64
	// Reason is the destination's own error, kept verbatim: "connection
	// refused" and "access denied" need different people to fix them.
	Reason string
}

// NewSpillSink wraps inner so shards are also written under dir.
func NewSpillSink(inner Sink, dir, base string) (*SpillSink, error) {
	if dir == "" {
		return nil, errors.New("spill directory is empty")
	}
	// 0700: a spilled shard holds exactly what the destination object would,
	// which for these pipelines can be an entire customer table.
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("spill directory %s: %w", dir, err)
	}
	return &SpillSink{inner: inner, dir: dir, base: base}, nil
}

// Pending returns the shards that are still only local, in shard order.
func (s *SpillSink) Pending() []Spilled {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]Spilled, len(s.pending))
	copy(out, s.pending)
	return out
}

func (s *SpillSink) record(sp Spilled) {
	s.mu.Lock()
	s.pending = append(s.pending, sp)
	s.mu.Unlock()
}

// Create opens shard n at the destination and on local disk.
//
// A destination that cannot even be opened is not an error here: that is
// precisely the case the local copy exists for, so the shard is written locally
// and recorded as pending.
func (s *SpillSink) Create(n int) (io.WriteCloser, string, error) {
	name := shardName(s.base, n)
	local := filepath.Join(s.dir, name)
	f, err := os.OpenFile(local, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600) // #nosec G304 -- local is the -spill-dir directory (made 0700 by NewSpillSink) joined with shardName's generated <base>-NNNNN.parquet; created 0600
	if err != nil {
		return nil, "", fmt.Errorf("spill file %s: %w", local, err)
	}

	w, remoteName, err := s.inner.Create(n)
	if err != nil {
		// Nowhere to send it. Keep writing, locally.
		return &spillWriter{owner: s, n: n, local: f, localPath: local,
			name: name, openErr: err}, name, nil
	}
	return &spillWriter{owner: s, n: n, local: f, localPath: local,
		name: remoteName, remote: w}, remoteName, nil
}

// spillWriter fans one shard out to the destination and to local disk.
type spillWriter struct {
	owner     *SpillSink
	n         int // shard index
	local     *os.File
	localPath string
	name      string

	remote   io.WriteCloser
	openErr  error // the destination could not be opened at all
	writeErr error // the destination stopped accepting bytes partway
	bytes    int64
}

func (w *spillWriter) Write(p []byte) (int, error) {
	// Local first. It is the copy that must exist if anything goes wrong, so a
	// failure to write it is the failure worth reporting to the caller.
	n, err := w.local.Write(p)
	w.bytes += int64(n)
	if err != nil {
		return n, fmt.Errorf("spill write %s: %w", w.localPath, err)
	}
	if w.remote != nil && w.writeErr == nil {
		if _, rerr := w.remote.Write(p); rerr != nil {
			// Stop pushing at a destination that has stopped listening, but
			// keep the run going: the point is to finish reading the source.
			w.writeErr = rerr
		}
	}
	return n, nil
}

// Close finalizes both copies and decides whether the local one survives.
//
// For an object store the remote Close is the upload completing, so it is the
// call that says whether the data actually arrived. Only after it succeeds is
// the local copy redundant, and only then is it removed.
func (w *spillWriter) Close() error {
	if cerr := w.local.Close(); cerr != nil {
		return fmt.Errorf("spill close %s: %w", w.localPath, cerr)
	}

	fail := func(reason error) error {
		w.owner.record(Spilled{N: w.n, Local: w.localPath, Name: w.name,
			Bytes: w.bytes, Reason: reason.Error()})
		return nil // the bytes are safe on disk; the run reports at the end
	}
	if w.openErr != nil {
		return fail(w.openErr)
	}
	if w.writeErr != nil {
		_ = w.remote.Close()
		return fail(w.writeErr)
	}
	if err := w.remote.Close(); err != nil {
		return fail(err)
	}
	// It arrived. The insurance is no longer needed, and leaving it behind
	// would quietly accumulate a second copy of every extract on a host that
	// was never asked to store one.
	if err := os.Remove(w.localPath); err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("remove spill %s: %w", w.localPath, err)
	}
	return nil
}
