// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	connect "github.com/xogtatech/artio-connect"
	"github.com/xogtatech/artio-connect/connectv2"
	"github.com/xogtatech/artio-connect/connectv2/memory"
)

func TestParseConsistency(t *testing.T) {
	for in, want := range map[string]connectv2.Consistency{"": "", "best_effort": "", "snapshot": connectv2.ConsistencySnapshot,
		" Snapshot ": connectv2.ConsistencySnapshot} {
		if got, err := parseConsistency(in); err != nil || got != want {
			t.Errorf("parseConsistency(%q) = %q, %v", in, got, err)
		}
	}
	if _, err := parseConsistency("serializable"); err == nil {
		t.Error("serializable was accepted")
	}
}

// The manifest records what the read gave: a snapshot and its ID when one
// was required and given, best_effort otherwise, and best_effort for a v1
// read, which has no snapshots.
func TestManifestRecordsConsistency(t *testing.T) {
	_, m, log := landedBy(t, "v2", "memv2eq", "-options", `{"splits":"4"}`, "-consistency", "snapshot")
	if m.Source.Consistency != "snapshot" || m.Source.Snapshot != "v0" || m.Output.Rows != 500 {
		t.Errorf("a snapshot read: consistency %q snapshot %q, %d rows", m.Source.Consistency, m.Source.Snapshot, m.Output.Rows)
	}
	if !strings.Contains(log, "snapshot at v0") {
		t.Errorf("the log does not say the read was a snapshot: %s", log)
	}
	for _, c := range []struct{ version, kind string }{{"v2", "memv2eq"}, {"v2", "memv2plain"}, {"v1", "memv2eq"}} {
		_, m, _ := landedBy(t, c.version, c.kind)
		if m.Source.Consistency != "best_effort" || m.Source.Snapshot != "" {
			t.Errorf("%s %s: consistency %q snapshot %q", c.version, c.kind, m.Source.Consistency, m.Source.Snapshot)
		}
	}
}

// A contract that requires a snapshot is refused before anything is read
// when the connector, or the contract version, cannot give one: no rows
// read, no file and no manifest written.
func TestSnapshotRequiredIsRefusedBeforeReading(t *testing.T) {
	for _, c := range []struct{ version, kind, want string }{
		{"v2", "memv2plain", "does not declare snapshot reads"},
		{"v1", "memv2eq", "needs -contract=v2"},
		{"v2", "memv2opened", "does not declare snapshot reads"},
	} {
		out := filepath.Join(t.TempDir(), "t.parquet")
		_, stderr, rc := runQuiet(t, "-contract", c.version, "-kind", c.kind, "-location", "T", "-out", out,
			"-table", "t", "-consistency", "snapshot", "-drop", "NAME")
		if rc == 0 || !strings.Contains(stderr, c.want) {
			t.Errorf("%s %s: exit %d, %s", c.version, c.kind, rc, stderr)
		}
		if _, err := os.Stat(out + ".manifest.json"); err == nil {
			t.Errorf("%s %s: a manifest was written", c.version, c.kind)
		}
	}
	if opened.Load() != 0 {
		t.Errorf("a connector that cannot give a snapshot was planned or opened %d times", opened.Load())
	}
}

// memv2opened is the reference connector without snapshot reads, counting
// every Plan and Open: a refused read must not reach it.
func init() {
	inner := memory.New("memv2opened", map[string]memory.Table{"T": v2Table(10)})
	reg := inner
	reg.Capabilities.Snapshot = false
	reg.Plan = func(ctx context.Context, cfg connect.Config, req connectv2.ReadRequest) (connectv2.Plan, error) {
		opened.Add(1)
		return inner.Plan(ctx, cfg, req)
	}
	reg.Open = func(ctx context.Context, cfg connect.Config, req connectv2.OpenRequest) (connectv2.Source, error) {
		opened.Add(1)
		return inner.Open(ctx, cfg, req)
	}
	connectv2.Register(reg)
}

var opened atomic.Int64
