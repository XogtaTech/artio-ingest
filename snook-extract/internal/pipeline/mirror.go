package pipeline

import (
	"errors"
	"fmt"
	"io"
	"net/url"
	"strings"
	"sync"
)

// MirrorSink writes every shard to each location at once.
//
// One read of the source, N writes in parallel. Running the extract again per
// destination reads the source twice, costs twice, and can return two different
// answers if the source moved in between.
type MirrorSink struct {
	sinks []Sink
	names []string
}

// NewMirrorSink resolves each -out/-mirror value to a sink. The first is the
// primary: its shard names are what the manifest records, and the copies are
// byte-identical because the digest is taken above this.
func NewMirrorSink(outs []string) (Sink, string, error) {
	if len(outs) == 0 {
		return nil, "", errors.New("no destination")
	}
	if len(outs) == 1 {
		return SinkForOutput(outs[0])
	}
	if err := distinct(outs); err != nil {
		return nil, "", err
	}
	m := &MirrorSink{}
	var base string
	for i, out := range outs {
		var s Sink
		var err error
		if i == 0 {
			// The primary names the shards; the manifest records them.
			s, base, err = SinkForOutput(out)
		} else {
			// A mirror is a location, and the copy under it carries the
			// primary's shard name: byte-identical and same-named, so a
			// catalog told about the mirror finds each file where the
			// manifest says it is, and a loader sent to the mirror finds
			// the copy already there instead of pushing it again.
			s, err = NewSink(mirrorPrefix(out), base)
		}
		if err != nil {
			return nil, "", fmt.Errorf("destination %s: %w", out, err)
		}
		m.sinks = append(m.sinks, s)
		m.names = append(m.names, out)
	}
	return m, base, nil
}

// mirrorPrefix is a mirror as the location it is: a URL kept whole (its
// query is how an object store is reached), a local path as a directory.
func mirrorPrefix(out string) string {
	out = strings.TrimSpace(out)
	if remote(out) {
		u, err := url.Parse(out)
		if err != nil {
			return strings.TrimSuffix(out, "/")
		}
		p := u.Scheme + "://" + u.Host + strings.TrimSuffix(u.Path, "/")
		if u.RawQuery != "" {
			p += "?" + u.RawQuery
		}
		return p
	}
	return strings.TrimSuffix(strings.TrimPrefix(out, "file://"), "/")
}

// Writing a location twice would have two writers racing for one object, and
// the run would report a mirrored copy it does not have.
func distinct(outs []string) error {
	seen := map[string]bool{}
	for _, o := range outs {
		k := strings.TrimSuffix(strings.TrimSpace(o), "/")
		if seen[k] {
			return fmt.Errorf("destination %s is named twice", o)
		}
		seen[k] = true
	}
	return nil
}

func (m *MirrorSink) Create(n int) (io.WriteCloser, string, error) {
	f := &fanOut{names: m.names}
	for i, s := range m.sinks {
		w, name, err := s.Create(n)
		if err != nil {
			_ = f.Close()
			return nil, "", fmt.Errorf("%s: %w", m.names[i], err)
		}
		f.ws = append(f.ws, w)
		if i == 0 {
			f.primary = name
		}
	}
	return f, f.primary, nil
}

// Locations are the destinations being written, in order, primary first.
func (m *MirrorSink) Locations() []string { return m.names }

type fanOut struct {
	ws      []io.WriteCloser
	names   []string
	primary string
}

func (f *fanOut) Write(p []byte) (int, error) {
	err := f.each(func(i int, w io.WriteCloser) error {
		n, err := w.Write(p)
		if err == nil && n != len(p) {
			return io.ErrShortWrite
		}
		return err
	})
	if err != nil {
		return 0, err
	}
	return len(p), nil
}

// For an object store the upload completes on Close, so this is where most of
// the time goes and where a failure most often surfaces.
func (f *fanOut) Close() error {
	return f.each(func(_ int, w io.WriteCloser) error { return w.Close() })
}

// each runs fn against every location at once and joins whatever failed.
//
// Any one failure fails the shard, and so the run. A mirror that quietly did
// not receive the bytes is the whole thing this exists to prevent: the copy is
// believed to exist until the day it is needed.
func (f *fanOut) each(fn func(int, io.WriteCloser) error) error {
	errs := make([]error, len(f.ws))
	var wg sync.WaitGroup
	for i, w := range f.ws {
		wg.Add(1)
		go func(i int, w io.WriteCloser) {
			defer wg.Done()
			if err := fn(i, w); err != nil {
				errs[i] = fmt.Errorf("%s: %w", f.names[i], err)
			}
		}(i, w)
	}
	wg.Wait()
	return errors.Join(errs...)
}
