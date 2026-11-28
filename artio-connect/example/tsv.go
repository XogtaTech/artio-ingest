// Package example is a connector written only against the published contract,
// which is the point of it: if this needs anything from inside artio-extract,
// the contract is not a contract.
//
// It reads tab-separated files. Deliberately small — a reader for a format
// nobody has to argue about, so what is on display is the shape rather than
// the parsing.
package example

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"strings"

	"github.com/XogtaTech/artio-connect"
)

func init() {
	connect.Register(connect.Registration{
		Kind:     "tsv",
		Contract: connect.Version,
		Describe: "tab-separated text with a header row",
		Open:     Open,
	})
}

// Open reads the header and prepares to stream the rest.
func Open(ctx context.Context, cfg connect.Config) (connect.Source, error) {
	// Checked even though opening a local file is fast: the contract says a
	// connector honours cancellation, and a connector that only honours it
	// where it is slow honours it nowhere anybody can rely on.
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	f, err := os.Open(cfg.Location)
	if err != nil {
		return nil, fmt.Errorf("tsv: %w", err)
	}
	sc := bufio.NewScanner(f)
	// A line cap, because the file comes from outside. Without one a file with
	// no newlines is read entirely into memory before anything notices.
	sc.Buffer(make([]byte, 0, 64<<10), 8<<20)
	if !sc.Scan() {
		f.Close()
		if err := sc.Err(); err != nil {
			return nil, fmt.Errorf("tsv: reading header: %w", err)
		}
		return nil, fmt.Errorf("tsv: %s is empty; a header row is required", cfg.Location)
	}

	return &tsv{f: f, sc: sc, cols: strings.Split(sc.Text(), "\t")}, nil
}

type tsv struct {
	f      *os.File
	sc     *bufio.Scanner
	cols   []string
	done   bool
	closed bool
}

func (t *tsv) Columns() []string { return t.cols }

func (t *tsv) Next() ([]string, []bool, error) {
	// EOF is sticky: once ended, stay ended however many times we are asked.
	if t.done {
		return nil, nil, connect.EOF
	}
	if !t.sc.Scan() {
		t.done = true
		if err := t.sc.Err(); err != nil {
			return nil, nil, fmt.Errorf("tsv: %w", err)
		}
		return nil, nil, connect.EOF
	}

	fields := strings.Split(t.sc.Text(), "\t")
	values := make([]string, len(t.cols))
	present := make([]bool, len(t.cols))
	for i := range t.cols {
		if i < len(fields) {
			values[i], present[i] = fields[i], true
		}
		// Beyond the row's width the field is absent, not empty — a short
		// line means the trailing columns were not provided, and present
		// stays false to say so.
	}

	return values, present, nil
}

func (t *tsv) Close() error {
	if t.closed {
		return nil // safe twice; the platform closes on both paths
	}
	t.closed = true

	return t.f.Close()
}
