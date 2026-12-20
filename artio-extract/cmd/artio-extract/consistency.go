// SPDX-License-Identifier: Apache-2.0

package main

import (
	"fmt"
	"strings"

	"github.com/xogtatech/artio-connect/connectv2"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// Read consistency: which state of the source the landed rows represent,
// taken together across every split the connector read.
//
// -consistency snapshot is the contract requiring one point-in-time view:
// it is Artio's own setting, so a connector that cannot give one is refused
// before anything is read. Without it, the read is whatever the connector
// gives, and the manifest says which — snapshot with the snapshot's ID, or
// best_effort.

// parseConsistency reads -consistency: "" or best_effort requires nothing;
// snapshot requires a snapshot read.
func parseConsistency(s string) (connectv2.Consistency, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "", string(connectv2.ConsistencyBestEffort):
		return "", nil
	case string(connectv2.ConsistencySnapshot):
		return connectv2.ConsistencySnapshot, nil
	}

	return "", fmt.Errorf("-consistency %q: want %s or %s", s, connectv2.ConsistencySnapshot, connectv2.ConsistencyBestEffort)
}

// requireSnapshotPath refuses, before reading, a snapshot requirement the
// chosen path cannot meet: contract v1 has no snapshot reads at all.
func requireSnapshotPath(want connectv2.Consistency, version int, kind string) error {
	if want != connectv2.ConsistencySnapshot || version == contractV2 {
		return nil
	}

	return fmt.Errorf("-consistency snapshot needs -contract=v2 and a connector with a v2 side that declares "+
		"snapshot reads; %s is read through contract v1, which has none. Nothing was read", kind)
}

// recordConsistency puts the read's effective consistency, and its snapshot
// when it had one, in the manifest. A v1 read is best effort.
func recordConsistency(m *manifest.Manifest, v2 *v2Rows) {
	m.Source.Consistency = string(connectv2.ConsistencyBestEffort)
	if v2 == nil {
		return
	}
	if c := v2.read.Plan.Consistency; c != "" {
		m.Source.Consistency = string(c)
	}
	m.Source.Snapshot = v2.read.Plan.Snapshot
}
