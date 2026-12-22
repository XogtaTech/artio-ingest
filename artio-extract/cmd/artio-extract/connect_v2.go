package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"math"
	"strings"
	"sync"

	connect "github.com/xogtatech/artio-connect"
	"github.com/xogtatech/artio-connect/connectv2"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// Contract v2: reading a connector through artio-connect's connectv2
// package, stable under artio-connect's semantic versioning and here since
// Artio Ingest v1.8.0.
//
// What v2 changes is how the rows are fetched, never what lands. The host
// turns every typed value back into its v1 text form (connectv2.FormatText,
// the function connectv2.ToV1 uses to present a v2 connector to a v1
// platform), so the rows handed to the tokenize, validate and write stages
// are the rows the v1 path hands them, in the same order. What v2 buys:
//
//   - projection: the columns -drop names are not asked for. They stay in the
//     file's schema, every value NULL, so the manifest's fields and the
//     contract fingerprint are those of the v1 run; artio-load skips them
//     either way.
//   - filters: the watermark's lower bound is sent as a filter. The connector
//     applies what it can and says which; connectv2.Prepare evaluates the rest
//     here, so the rows are the same whatever the connector pushed down.
//   - partitions: the plan's splits are opened ahead and read into bounded
//     buffers by up to -transform-workers readers at once, so one split's
//     start-up and the source's latency overlap the one being landed. Rows
//     are landed in plan order, which is the order connectv2.ToV1 — and so
//     the v1 path — reads them in.
//   - watermark: the largest value read of -watermark-column is recorded in
//     the manifest, and the next run's -since-* bound is sent as a filter.
//
// Resume tokens are not used: a run's shards are written as one unit and a
// restarted run starts its output over, so there is nowhere yet to keep a
// per-split position that would survive the restart.

const (
	contractV1 = 1
	contractV2 = 2
)

// parseContract reads -contract: v1 (the default) or v2.
func parseContract(s string) (int, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "", "v1", "1":
		return contractV1, nil
	case "v2", "2":
		return contractV2, nil
	}
	return 0, fmt.Errorf("-contract %q: want v1 or v2", s)
}

// v2BatchRows is how many rows one NextBatch asks for, and v2Buffered how
// many batches a split read ahead of the one being landed may hold.
const (
	v2BatchRows = 1024
	v2Buffered  = 16
)

// v2Request is what a v2 read is asked for, in the platform's terms.
type v2Request struct {
	// Drop are the columns to leave out (-drop): not requested, and landed
	// as NULL in their place.
	Drop []string

	// WatermarkColumn, when set, is the column whose largest value read is
	// recorded; Since, when set, is the exclusive lower bound on it, in the
	// v1 text form of the column's type.
	WatermarkColumn string
	Since           *string

	// Filter is a further conjunction, for tests; no flag sets it.
	Filter []connectv2.Expr

	// Readers is how many splits are read at once (at least one).
	Readers int

	// Consistency, when snapshot, requires a snapshot read: Prepare refuses
	// a connector that does not declare one before it plans anything.
	Consistency connectv2.Consistency
}

// v2Negotiated is what the connector and the host agreed, for the log line
// and the tests.
type v2Negotiated struct {
	Capabilities connectv2.Capabilities
	Columns      []string // the projection sent; nil for every column
	Pushed       []string // filter elements the connector applied
	Residual     []string // filter elements evaluated here
	Splits       int
	Readers      int
	Watermark    string // the column the plan offers as a watermark, if any
	Consistency  connectv2.Consistency
	Snapshot     string // the snapshot a snapshot read reads at
	Transport    string // the transport the connector reported, or "unreported"
}

func (n v2Negotiated) String() string {
	c := n.Capabilities
	caps := []string{}
	for _, x := range []struct {
		on   bool
		name string
	}{{c.Projection, "projection"}, {c.Filter, "filter"}, {c.Partitions, "partitions"},
		{c.Resume, "resume"}, {c.Watermark, "watermark"}, {c.Snapshot, "snapshot"}} {
		if x.on {
			caps = append(caps, x.name)
		}
	}
	proj := "all columns"
	if n.Columns != nil {
		proj = fmt.Sprintf("%d columns", len(n.Columns))
	}
	cons := string(n.Consistency)
	if n.Snapshot != "" {
		cons += " at " + n.Snapshot
	}
	return fmt.Sprintf("capabilities [%s]; asked for %s; filter pushed %q, kept here %q; %d split(s), %d read at once; %s; transport=%s",
		strings.Join(caps, " "), proj, n.Pushed, n.Residual, n.Splits, n.Readers, cons, n.Transport)
}

// v2Rows is a v2 read presented as the text rows the extract stages take
// (fileextract.RowSource).
type v2Rows struct {
	ctx    context.Context // the caller's; cancelling it fails the read
	inner  context.Context // the sources'; cancelled by Close
	cancel context.CancelFunc
	read   *connectv2.Read
	kind   string

	Negotiated v2Negotiated

	columns []string // what lands, in the v1 order
	from    []int    // per landed column, its index in the read's schema; -1 for a dropped one
	schema  connectv2.Schema

	feeds   []*v2Feed
	readers int
	started int
	wg      sync.WaitGroup
	cur     int

	batch   *connectv2.Batch
	at      int
	values  []string
	present []bool
	err     error
	closed  bool

	wm      int // index of the watermark column in the read's schema, or -1
	wmType  connectv2.Type
	wmMax   connectv2.Value
	wmName  string
	wmSince *string
}

// v2Feed is one split being read ahead: ready is closed once the split is
// open (schema set) or has failed to open (err set); batches arrive on ch,
// which is closed at the split's end with err set if it failed.
type v2Feed struct {
	ready  chan struct{}
	ch     chan *connectv2.Batch
	schema connectv2.Schema
	err    error
}

// openV2 plans a read through reg and starts reading it.
func openV2(ctx context.Context, reg connectv2.Registration, cfg connect.Config, req v2Request) (*v2Rows, error) {
	if req.Readers < 1 {
		req.Readers = 1
	}
	if req.Consistency == connectv2.ConsistencySnapshot && !reg.Capabilities.Snapshot {
		return nil, fmt.Errorf("-consistency snapshot: connector %s does not declare snapshot reads (one "+
			"point-in-time view across every split); nothing was read", reg.Kind)
	}
	drop := map[string]bool{}
	for _, d := range req.Drop {
		drop[d] = true
	}
	if req.WatermarkColumn != "" && drop[req.WatermarkColumn] {
		return nil, fmt.Errorf("the watermark column %s is dropped", req.WatermarkColumn)
	}

	// The whole schema is needed before planning when a column is dropped
	// (to keep its place in the file) or a watermark is kept (to type its
	// bound). Otherwise the read is planned once, for everything.
	var full connectv2.Schema
	if len(drop) > 0 || req.WatermarkColumn != "" {
		s, err := wholeSchema(ctx, reg, cfg)
		if err != nil {
			return nil, err
		}
		full = s
	}

	rr := connectv2.ReadRequest{Filter: append([]connectv2.Expr(nil), req.Filter...), Consistency: req.Consistency}
	if len(drop) > 0 {
		for _, c := range full.Columns {
			if !drop[c.Name] {
				rr.Columns = append(rr.Columns, c.Name)
			}
		}
		if len(rr.Columns) == 0 {
			rr.Columns = nil // every column dropped: nothing to project to
		}
	}
	var wmType connectv2.Type
	if req.WatermarkColumn != "" {
		i := full.Index(req.WatermarkColumn)
		if i < 0 {
			return nil, fmt.Errorf("the watermark column %s is not a column of the source", req.WatermarkColumn)
		}
		wmType = full.Columns[i].Type
		if wmType.Kind == connectv2.KindBool {
			return nil, fmt.Errorf("the watermark column %s is a bool, which cannot order rows", req.WatermarkColumn)
		}
		if req.Since != nil {
			v, err := connectv2.ParseText(*req.Since, wmType)
			if err != nil {
				return nil, fmt.Errorf("the watermark lower bound %q is not a %s: %w", *req.Since, wmType, err)
			}
			rr.Filter = append(rr.Filter, connectv2.Gt(req.WatermarkColumn, v))
		}
	}

	read, err := connectv2.Prepare(ctx, reg, cfg, rr)
	if err != nil {
		return nil, err
	}
	inner, cancel := context.WithCancel(ctx)
	r := &v2Rows{ctx: ctx, inner: inner, cancel: cancel, read: read, kind: reg.Kind,
		readers: min(req.Readers, len(read.Plan.Splits)), wm: -1,
		wmName: req.WatermarkColumn, wmType: wmType, wmSince: req.Since}
	r.Negotiated = v2Negotiated{Capabilities: reg.Capabilities, Columns: read.Sent.Columns,
		Splits: len(read.Plan.Splits), Readers: r.readers, Watermark: read.Plan.Watermark,
		Consistency: read.Plan.Consistency, Snapshot: read.Plan.Snapshot,
		Transport: read.Plan.ReportedTransport().Value}
	for i, f := range read.Sent.Filter {
		if read.Plan.Applied[i] {
			r.Negotiated.Pushed = append(r.Negotiated.Pushed, f.String())
		} else {
			r.Negotiated.Residual = append(r.Negotiated.Residual, f.String())
		}
	}

	r.feeds = make([]*v2Feed, len(read.Plan.Splits))
	for i := range r.feeds {
		r.feeds[i] = &v2Feed{ready: make(chan struct{}), ch: make(chan *connectv2.Batch, v2Buffered)}
	}
	for r.started < r.readers {
		r.start()
	}
	// The first split's schema is the read's: every other must match it.
	first := r.feeds[0]
	select {
	case <-first.ready:
	case <-ctx.Done():
		_ = r.Close()
		return nil, ctx.Err()
	}
	if first.err != nil {
		err := first.err
		_ = r.Close()
		return nil, err
	}
	r.schema = first.schema

	if len(drop) > 0 {
		r.columns = full.Names()
		r.from = make([]int, len(full.Columns))
		for i, c := range full.Columns {
			r.from[i] = r.schema.Index(c.Name)
			if r.from[i] < 0 && !drop[c.Name] {
				_ = r.Close()
				return nil, fmt.Errorf("connector %s: column %s was asked for and not returned", reg.Kind, c.Name)
			}
			if drop[c.Name] && rr.Columns != nil {
				r.from[i] = -1
			}
		}
	} else {
		r.columns = r.schema.Names()
		r.from = make([]int, len(r.columns))
		for i := range r.from {
			r.from[i] = i
		}
	}
	if req.WatermarkColumn != "" {
		r.wm = r.schema.Index(req.WatermarkColumn)
		if r.wm < 0 {
			_ = r.Close()
			return nil, fmt.Errorf("connector %s: the watermark column %s was not returned", reg.Kind, req.WatermarkColumn)
		}
		if r.schema.Columns[r.wm].Type != wmType {
			_ = r.Close()
			return nil, fmt.Errorf("connector %s: the watermark column %s changed type between plans", reg.Kind, req.WatermarkColumn)
		}
	}
	r.values = make([]string, len(r.columns))
	r.present = make([]bool, len(r.columns))

	return r, nil
}

// wholeSchema is the source's every column, in its order: the plan's when it
// says, otherwise the first split's, opened and closed unread.
func wholeSchema(ctx context.Context, reg connectv2.Registration, cfg connect.Config) (connectv2.Schema, error) {
	read, err := connectv2.Prepare(ctx, reg, cfg, connectv2.ReadRequest{})
	if err != nil {
		return connectv2.Schema{}, err
	}
	if s, ok := read.Schema(); ok {
		return s, nil
	}
	src, err := read.Open(ctx, 0, nil)
	if err != nil {
		return connectv2.Schema{}, err
	}
	s := src.Schema()
	if err := src.Close(); err != nil {
		return connectv2.Schema{}, err
	}
	return s, nil
}

// start begins reading the next split not yet started.
func (r *v2Rows) start() {
	i := r.started
	r.started++
	r.wg.Add(1)
	go r.readSplit(i, r.feeds[i])
}

// readSplit reads one split into its feed. The Source is used and closed on
// this goroutine only, as the contract requires.
func (r *v2Rows) readSplit(i int, f *v2Feed) {
	defer r.wg.Done()
	defer close(f.ch)
	src, err := r.read.Open(r.inner, i, nil)
	if err != nil {
		f.err = err
		close(f.ready)
		return
	}
	f.schema = src.Schema()
	close(f.ready)
	for {
		b, err := src.NextBatch(v2BatchRows)
		if err == io.EOF {
			break
		}
		if err != nil {
			f.err = err
			break
		}
		select {
		case f.ch <- b.Clone(): // the connector's until its next call
			continue
		case <-r.inner.Done():
			f.err = r.inner.Err()
		}
		break
	}
	if err := src.Close(); err != nil && f.err == nil {
		f.err = fmt.Errorf("connector %s: closing split %s: %w", r.kind, r.read.Plan.Splits[i].ID, err)
	}
}

func (r *v2Rows) Columns() []string { return r.columns }

func (r *v2Rows) fail(err error) ([]string, []bool, error) {
	if err != io.EOF && errors.Is(err, io.EOF) {
		err = fmt.Errorf("an error wrapping io.EOF is not the end: %w", err)
	}
	r.err = err
	r.cancel()
	return nil, nil, err
}

func (r *v2Rows) Next() ([]string, []bool, error) {
	if r.closed {
		return nil, nil, errors.New("Next after Close")
	}
	if r.err != nil {
		return nil, nil, r.err
	}
	// A cancelled read fails at once, rather than handing over what was read
	// ahead before the cancellation.
	if err := r.ctx.Err(); err != nil {
		return r.fail(err)
	}
	for r.batch == nil || r.at >= r.batch.Rows {
		if r.cur >= len(r.feeds) {
			r.err = io.EOF
			return nil, nil, io.EOF
		}
		f := r.feeds[r.cur]
		select {
		case <-f.ready:
		case <-r.ctx.Done():
			return r.fail(r.ctx.Err())
		}
		var b *connectv2.Batch
		var ok bool
		select {
		case b, ok = <-f.ch:
		case <-r.ctx.Done():
			return r.fail(r.ctx.Err())
		}
		if !ok {
			if f.err != nil {
				return r.fail(f.err)
			}
			r.cur++
			if r.started < len(r.feeds) {
				r.start()
			}
			if r.cur < len(r.feeds) {
				g := r.feeds[r.cur]
				select {
				case <-g.ready:
				case <-r.ctx.Done():
					return r.fail(r.ctx.Err())
				}
				if g.err == nil && !g.schema.Equal(r.schema) {
					return r.fail(fmt.Errorf("connector %s: split %s has a different schema from the first",
						r.kind, r.read.Plan.Splits[r.cur].ID))
				}
			}
			continue
		}
		if r.wm >= 0 {
			if err := r.track(b); err != nil {
				return r.fail(err)
			}
		}
		r.batch, r.at = b, 0
	}
	for o, c := range r.from {
		if c < 0 {
			r.values[o], r.present[o] = "", false
			continue
		}
		col := r.schema.Columns[c]
		v := r.batch.Value(col.Type, c, r.at)
		if v.IsNull() {
			r.values[o], r.present[o] = "", false
			continue
		}
		s, err := connectv2.FormatText(v, col.Type)
		if err != nil {
			return r.fail(fmt.Errorf("connector %s: column %q: %w", r.kind, col.Name, err))
		}
		r.values[o], r.present[o] = s, true
	}
	r.at++

	return r.values, r.present, nil
}

// Close stops every split still being read and waits for them to close.
func (r *v2Rows) Close() error {
	if r.closed {
		return nil
	}
	r.closed = true
	r.cancel()
	r.wg.Wait()
	return nil
}

// track keeps the largest watermark value seen, refusing a NULL: a row with
// no watermark could never be found by the next run's bound.
func (r *v2Rows) track(b *connectv2.Batch) error {
	for i := 0; i < b.Rows; i++ {
		v := b.Value(r.wmType, r.wm, i)
		if v.IsNull() {
			return fmt.Errorf("the watermark column %s is NULL in a row; a watermark must never be", r.wmName)
		}
		if v.Kind == connectv2.KindFloat64 && math.IsNaN(v.Float) {
			return fmt.Errorf("the watermark column %s is NaN in a row, which nothing orders", r.wmName)
		}
		if r.wmMax.IsNull() || greater(r.wmType, v, r.wmMax) {
			if v.Bytes != nil {
				v.Bytes = append([]byte(nil), v.Bytes...)
			}
			r.wmMax = v
		}
	}
	return nil
}

// greater reports a > b for two non-null values of type t, as the
// contract's filters order them (connectv2.Eval).
func greater(t connectv2.Type, a, b connectv2.Value) bool {
	switch t.Kind {
	case connectv2.KindInt64, connectv2.KindDate, connectv2.KindTime:
		return a.Int > b.Int
	case connectv2.KindFloat64:
		return a.Float > b.Float
	case connectv2.KindString:
		return a.Str > b.Str
	case connectv2.KindBytes:
		return bytes.Compare(a.Bytes, b.Bytes) > 0
	case connectv2.KindTimestamp, connectv2.KindTimestampTZ:
		return a.Time.After(b.Time)
	}
	// Decimals, by value across their text forms: the contract's own rule.
	s := connectv2.Schema{Columns: []connectv2.Column{{Name: "w", Type: t}}}
	return connectv2.Eval(connectv2.Gt("w", b), s, []connectv2.Value{a})
}

// watermark is what the manifest records: the largest value read, or the
// lower bound when the run read nothing past it (so the next run continues
// from the same place). Nil when no watermark column was asked for, or none
// was read and there was no bound.
func (r *v2Rows) watermark() (*manifest.Watermark, error) {
	if r.wmName == "" {
		return nil, nil
	}
	if r.wmMax.IsNull() {
		if r.wmSince == nil {
			return nil, nil
		}
		return &manifest.Watermark{Column: r.wmName, Value: *r.wmSince}, nil
	}
	s, err := connectv2.FormatText(r.wmMax, r.wmType)
	if err != nil {
		return nil, err
	}
	return &manifest.Watermark{Column: r.wmName, Value: s}, nil
}

// v2RequestFrom reads the incremental flags as the sql path does: the lower
// bound from -since-manifest or from -since-watermark-column and -value, not
// both, and its column the same as -watermark-column when both are given.
func v2RequestFrom(drop []string, wmCol, sinceManifest, sinceColumn, sinceValue string) (v2Request, error) {
	req := v2Request{Drop: drop, WatermarkColumn: wmCol}
	if sinceManifest != "" && sinceColumn != "" {
		return req, errors.New("give -since-manifest or -since-watermark-column, not both")
	}
	col, value := sinceColumn, sinceValue
	if sinceManifest != "" {
		pm, err := manifest.Load(sinceManifest)
		if err != nil {
			return req, fmt.Errorf("read since-manifest: %w", err)
		}
		if pm.Watermark == nil {
			return req, fmt.Errorf("since-manifest %s records no watermark", sinceManifest)
		}
		col, value = pm.Watermark.Column, pm.Watermark.Value
	}
	if col == "" {
		return req, nil
	}
	if req.WatermarkColumn == "" {
		req.WatermarkColumn = col
	} else if req.WatermarkColumn != col {
		return req, fmt.Errorf("watermark column mismatch: -watermark-column %s vs the lower bound's %s", req.WatermarkColumn, col)
	}
	req.Since = &value
	return req, nil
}

// describeFilter renders a conjunction for the manifest, a comparison's
// literal in its v1 text form (VERSION > 1898) as the sql path records its
// WHERE; anything else as connectv2 writes it.
func describeFilter(f []connectv2.Expr) string {
	sym := map[connectv2.Op]string{connectv2.OpEq: "=", connectv2.OpNe: "<>", connectv2.OpLt: "<",
		connectv2.OpLe: "<=", connectv2.OpGt: ">", connectv2.OpGe: ">="}
	parts := make([]string, len(f))
	for i, e := range f {
		parts[i] = e.String()
		if s, ok := sym[e.Op]; ok && !e.Value.IsNull() {
			if text, err := connectv2.FormatText(e.Value, connectv2.Type{Kind: e.Value.Kind}); err == nil {
				parts[i] = e.Column + " " + s + " " + text
			}
		}
	}
	return strings.Join(parts, " AND ")
}
