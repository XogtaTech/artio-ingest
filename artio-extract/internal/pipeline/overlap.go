package pipeline

import (
	"errors"
	"fmt"
	"io"
	"os"
	"runtime"
	"strconv"
	"strings"
	"sync"

	"github.com/apache/arrow-go/v18/arrow"
)

// Options sizes the overlapped pipeline. Zero in either field means "auto".
type Options struct {
	// TransformWorkers is how many batches are transformed at once. Auto is
	// min(GOMAXPROCS, MaxAutoTransformWorkers).
	TransformWorkers int
	// InFlight bounds the batches resident between read and write — read,
	// being transformed, or waiting to be reordered — so it is the memory
	// budget. Auto is twice the workers.
	InFlight int
}

// MaxAutoTransformWorkers caps the automatic worker count. Past eight the
// limit is the vaults' budget and the writer, not batches waiting their turn;
// an operator who knows otherwise sets the number.
const MaxAutoTransformWorkers = 8

// The environment variables DefaultOptions reads.
const (
	TransformWorkersEnv = "ARTIO_TRANSFORM_WORKERS"
	InFlightEnv         = "ARTIO_IN_FLIGHT"
)

var (
	defaultsMu sync.Mutex
	defaults   Options
)

// SetDefaultOptions is how a command line overrides the environment for every
// later Run. A zero field leaves that setting to the environment (and then to
// auto).
func SetDefaultOptions(o Options) {
	defaultsMu.Lock()
	defaults = o
	defaultsMu.Unlock()
}

// DefaultOptions is what Run uses: SetDefaultOptions where it set a field,
// otherwise ARTIO_TRANSFORM_WORKERS and ARTIO_IN_FLIGHT, otherwise auto (0).
func DefaultOptions() Options {
	o := Options{
		TransformWorkers: envPositive(TransformWorkersEnv),
		InFlight:         envPositive(InFlightEnv),
	}
	defaultsMu.Lock()
	d := defaults
	defaultsMu.Unlock()
	if d.TransformWorkers > 0 {
		o.TransformWorkers = d.TransformWorkers
	}
	if d.InFlight > 0 {
		o.InFlight = d.InFlight
	}
	return o
}

func envPositive(name string) int {
	n, err := strconv.Atoi(strings.TrimSpace(os.Getenv(name)))
	if err != nil || n <= 0 {
		return 0
	}
	return n
}

// Resolved fills in the auto values. Workers never exceed InFlight: a worker
// with no batch it may hold is a goroutine and nothing else.
func (o Options) Resolved() Options {
	if o.TransformWorkers <= 0 {
		o.TransformWorkers = min(runtime.GOMAXPROCS(0), MaxAutoTransformWorkers)
	}
	if o.InFlight <= 0 {
		o.InFlight = 2 * o.TransformWorkers
	}
	if o.TransformWorkers > o.InFlight {
		o.TransformWorkers = o.InFlight
	}
	return o
}

// Run is RunWith at DefaultOptions.
func Run(r Reader, transforms []Transform, w Writer) (int64, error) {
	return RunWith(r, transforms, w, DefaultOptions())
}

// RunWith drives one source through the stages into one output — read,
// TransformWorkers batches being transformed at once, write — and reports how
// many rows arrived. Batches reach the writer in read order, so the files are
// byte for byte what RunSerial wrote.
//
// Each batch is numbered as it is read; the transforms run in order on one
// batch, on whichever worker took it; and the writer takes batches strictly
// by number, holding early arrivals in a reorder buffer. At most InFlight
// batches exist between Next and the end of their write, so memory is bounded
// by InFlight and not by how far one slow batch lets the others run ahead.
//
// This used to be one transform goroutine with one batch per seam. That was
// wrong at scale: a tokenize transform waiting on a vault round trip stalled
// every other batch, which capped a 112-core box at ~87k rows/s with the
// vaults >85% idle (estate-lab/FINDINGS-retrieval.md, "The actual cause").
//
// Transforms are therefore applied concurrently to different batches and must
// be safe for concurrent Apply. The ones in this package are.
//
// Ownership: Reader.Next says a batch is the caller's only until Next is called
// again, and the Parquet source means it. Batches are retained on the way in
// and released after the write; a transform may return its input unchanged, so
// the output is released only when it is a different record.
//
// Failure: the earliest stage wins — a read error over a transform error over
// a write error, as RunSerial would have stopped — and among transform errors
// the earliest batch. Nothing is left retained, the reader is never left
// blocked, and the writer is closed exactly once.
//
// See docs/design-decisions.md.
func RunWith(r Reader, transforms []Transform, w Writer, opt Options) (int64, error) {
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

	opt = opt.Resolved()

	// slots is the in-flight bound: the reader takes one before Next and the
	// writer gives it back once the batch is written (or dropped).
	slots := make(chan struct{}, opt.InFlight)
	read := make(chan staged)
	done := make(chan staged, opt.InFlight)

	// stop tells every stage to give up. Once-guarded: any of them may fail.
	stop := make(chan struct{})
	var once sync.Once
	halt := func() { once.Do(func() { close(stop) }) }
	stopped := func() bool {
		select {
		case <-stop:
			return true
		default:
			return false
		}
	}

	var readErr error

	var tfMu sync.Mutex
	var tfErr error
	tfSeq := ^uint64(0)

	// beforeFailure: a batch read ahead of the earliest transform failure so
	// far is still transformed after the stop. RunSerial would have reached
	// it first, so an error in it is the one to report; the run is failing
	// either way and it costs at most InFlight batches.
	beforeFailure := func(seq uint64) bool {
		tfMu.Lock()
		defer tfMu.Unlock()
		return tfErr != nil && seq < tfSeq
	}

	go func() {
		defer close(read)
		for seq := uint64(0); ; seq++ {
			select {
			case slots <- struct{}{}:
			case <-stop:
				return
			}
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
			case read <- staged{seq: seq, src: rec}:
			case <-stop:
				rec.Release()
				return
			}
		}
	}()

	var workers sync.WaitGroup
	for i := 0; i < opt.TransformWorkers; i++ {
		workers.Add(1)
		go func() {
			defer workers.Done()
			// Ranges to the end even after a stop, so nothing is left retained
			// and the reader is never left blocked on a send.
			for b := range read {
				if stopped() && !beforeFailure(b.seq) {
					b.release()
					continue
				}
				out, err := applyChain(transforms, b.src)
				if err != nil {
					tfMu.Lock()
					if b.seq < tfSeq {
						tfSeq, tfErr = b.seq, err
					}
					tfMu.Unlock()
					b.release()
					halt()
					continue
				}
				b.out = out
				// Never blocks for long: the writer drains done until it is
				// closed, and done holds as many as can be in flight.
				done <- b
			}
		}()
	}
	go func() {
		workers.Wait()
		close(done)
	}()

	// Write runs here, so Run still blocks and still owns the writer.
	var rows int64
	var writeErr error
	pending := make(map[uint64]staged, opt.InFlight)
	var next uint64
	for b := range done {
		pending[b.seq] = b
		for {
			nb, ok := pending[next]
			if !ok {
				break
			}
			delete(pending, next)
			next++
			if writeErr == nil && !stopped() {
				if err := w.Write(nb.out); err != nil {
					writeErr = fmt.Errorf("write: %w", err)
					halt()
				} else {
					rows += nb.out.NumRows()
				}
			}
			nb.release()
			<-slots
		}
	}
	// Whatever sits behind a batch that failed in a transform.
	for _, b := range pending {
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

// applyChain runs the transforms in order on one batch. A record made by one
// transform and replaced by the next is released here: only src and the final
// output leave, and on failure only src does.
func applyChain(transforms []Transform, src arrow.Record) (arrow.Record, error) {
	cur := src
	for _, t := range transforms {
		next, err := t.Apply(cur)
		if err != nil {
			if cur != src {
				cur.Release()
			}
			return nil, fmt.Errorf("%s: %w", t.Name(), err)
		}
		if cur != src && next != cur {
			cur.Release()
		}
		cur = next
	}
	return cur, nil
}

// staged carries the reader's record and the transformed one, so each is
// released exactly once, and the read order the writer restores.
type staged struct {
	seq uint64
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
