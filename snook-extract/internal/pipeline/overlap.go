package pipeline

import (
	"errors"
	"fmt"
	"io"
	"sync"

	"github.com/apache/arrow-go/v18/arrow"
)

// Run drives one source through the stages into one output, three stages at
// once, and reports how many rows arrived. Batches reach the writer in read
// order, so the files are byte for byte what RunSerial wrote.
//
// Ownership: Reader.Next says a batch is the caller's only until Next is called
// again, and the Parquet source means it. Batches are retained on the way in
// and released after the write; a transform may return its input unchanged, so
// the output is released only when it is a different record.
//
// See docs/design-decisions.md.
func Run(r Reader, transforms []Transform, w Writer) (int64, error) {
	// Structural refusals first, before the source is touched: a protected
	// column the source does not produce should cost nothing to discover.
	for _, t := range transforms {
		c, ok := t.(Checker)
		if !ok {
			continue
		}
		if err := c.Check(r.Schema()); err != nil {
			_ = w.Close()
			return 0, fmt.Errorf("%s: %w", t.Name(), err)
		}
	}

	// One batch per seam: enough to keep three stages busy, no more, because
	// every batch in flight is resident.
	const depth = 1

	read := make(chan staged, depth)
	write := make(chan staged, depth)

	// stop tells upstream to give up. Once-guarded: either goroutine may fail.
	stop := make(chan struct{})
	var once sync.Once
	halt := func() { once.Do(func() { close(stop) }) }

	var readErr, tfErr error

	go func() {
		defer close(read)
		for {
			rec, err := r.Next()
			if errors.Is(err, io.EOF) {
				return
			}
			if err != nil {
				readErr = fmt.Errorf("read: %w", err)
				return
			}
			rec.Retain()
			select {
			case read <- staged{src: rec}:
			case <-stop:
				rec.Release()
				return
			}
		}
	}()

	go func() {
		defer close(write)
		// Leave nothing retained and the reader unblocked.
		defer func() {
			for b := range read {
				b.release()
			}
		}()

		for b := range read {
			out := b.src
			var err error
			for _, t := range transforms {
				out, err = t.Apply(out)
				if err != nil {
					tfErr = fmt.Errorf("%s: %w", t.Name(), err)
					b.release()
					halt()
					return
				}
			}
			b.out = out
			select {
			case write <- b:
			case <-stop:
				b.release()
				return
			}
		}
	}()

	// Write runs here, so Run still blocks and still owns the writer.
	var rows int64
	var writeErr error
	for b := range write {
		if writeErr == nil {
			if err := w.Write(b.out); err != nil {
				writeErr = fmt.Errorf("write: %w", err)
				halt()
			} else {
				rows += b.out.NumRows()
			}
		}
		b.release()
	}

	// Earliest stage first: the one RunSerial would have stopped at.
	for _, err := range []error{readErr, tfErr, writeErr} {
		if err != nil {
			_ = w.Close()
			return rows, err
		}
	}
	if err := w.Close(); err != nil {
		return rows, fmt.Errorf("write: %w", err)
	}
	return rows, nil
}

// staged carries the reader's record and the transformed one, so each is
// released exactly once.
type staged struct {
	src arrow.Record
	out arrow.Record
}

func (b staged) release() {
	if b.out != nil && b.out != b.src {
		b.out.Release()
	}
	if b.src != nil {
		b.src.Release()
	}
}
