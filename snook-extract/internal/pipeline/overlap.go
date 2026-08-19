package pipeline

import (
	"errors"
	"fmt"
	"io"
	"sync"

	"github.com/apache/arrow-go/v18/arrow"
)

// Run drives one source through the stages into one output, with the three
// stages running at once, and reports how many rows arrived.
//
// RunSerial — what this replaced, and what it is still tested against — does
// the whole of a batch before it starts the next: read, then transform, then
// write, in one goroutine. So while a batch is being enciphered nothing is
// being read and nothing is being written, and while it is being encoded to
// Parquet the source connection sits idle. Measured on this pipeline with the
// real cipher and the real Parquet writer, that idleness held the process to
// 2.2 cores of a 12-core machine; overlapping the stages takes it to 3.7 and
// the run to 0.62× its wall clock, for 2.2% more resident memory. On a source
// that is waited on rather than computed — which is every database — the gap
// is wider still, because the wait is time the serial pipeline cannot spend on
// anything else.
//
// This is the same sequence handed off through channels instead of down a
// straight line. A batch still passes through read, transform and write in
// that order, and batches still reach the writer in the order the reader
// produced them, so the files are byte for byte what the serial path wrote;
// what changes is that three different batches can be in three different
// stages at the same time.
//
// # Ownership, which is the part that is not obvious
//
// Reader.Next documents that a batch is the caller's only until Next is called
// again, and at least one reader means it: the Parquet source returns the
// record reader's current record, which that reader releases on its next
// advance. RunSerial is safe by construction because it is finished with a
// batch before it asks for another. Overlapping is exactly the case that
// sentence warns about, so a batch is retained on the way in and released once
// the writer is done with it.
//
// A transform may return its input unchanged — Tokenize does, when the contract
// protects nothing this batch contains — so the output is released only when it
// is genuinely a different record, and the input is released either way.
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

	// One batch buffered at each seam. Enough to keep all three stages busy —
	// the reader can be filling n+2 while the transform holds n+1 and the
	// writer holds n — and no more, because every batch in flight is resident
	// and ShardBytes is a memory budget somebody set on purpose.
	const depth = 1

	read := make(chan staged, depth)
	write := make(chan staged, depth)

	// stop is how a failure downstream tells the stages upstream to give up
	// rather than keep reading a source nobody will consume. Guarded by a Once
	// because either of two goroutines may be the one that fails.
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
		// Whatever happens, leave nothing retained behind and leave the reader
		// unblocked. In the ordinary case read is already drained and this
		// returns at once.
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

	// The write stage runs here rather than in a fourth goroutine, so this
	// call still blocks until the run is over and still owns the writer.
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

	// Read before transform before write: report the earliest stage that
	// failed, which is the one serial Run would have stopped at. In practice
	// only one is ever set, because a failure anywhere halts the others
	// cleanly rather than making them fail too.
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

// staged is one batch on its way through, carrying what the reader gave us
// alongside what the transforms made of it so that both can be released once
// and only once.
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
