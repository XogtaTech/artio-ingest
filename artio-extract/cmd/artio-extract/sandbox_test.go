// SPDX-License-Identifier: Apache-2.0

package main

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	"github.com/xogtatech/artio-connect/process"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// An installed connector's sandbox is recorded in the manifest field for
// field, beside the transport: the mode, the kernel's Landlock ABI and each
// restriction not enforced, as a strict-degraded load on an older kernel
// reports them.
func TestManifestRecordsTheConnectorSandbox(t *testing.T) {
	box := process.SandboxReport{
		Mode: "strict-degraded", OS: "linux", LandlockABI: 4, Seccomp: true,
		NotEnforced: []string{"device ioctls (Landlock ABI 5): a connector may issue ioctls on devices it can open"},
		Substituted: []string{"signal scope (Landlock ABI 6): seccomp allows signals to the connector's own process only"},
		Note:        "sandbox (strict-degraded): landlock ABI 4, seccomp",
	}
	m := manifest.New("connect", "")
	recordSandbox(m, box, true)
	got := m.Source.Sandbox
	if got == nil {
		t.Fatal("no sandbox recorded for an installed connector")
	}
	want := manifest.ConnectorSandbox{Mode: box.Mode, OS: box.OS, LandlockABI: box.LandlockABI, Seccomp: box.Seccomp,
		NotEnforced: box.NotEnforced, Substituted: box.Substituted, Note: box.Note}
	if !reflect.DeepEqual(*got, want) {
		t.Fatalf("recorded %+v\nwant %+v", *got, want)
	}

	// The manifest's JSON is artio-connect's, key for key.
	raw, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Source struct {
			Sandbox map[string]any `json:"sandbox"`
		} `json:"source"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	ref, err := json.Marshal(box)
	if err != nil {
		t.Fatal(err)
	}
	var refDoc map[string]any
	if err := json.Unmarshal(ref, &refDoc); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(doc.Source.Sandbox, refDoc) {
		t.Fatalf("manifest source.sandbox %v\nartio-connect's report %v", doc.Source.Sandbox, refDoc)
	}
	if !strings.Contains(string(raw), `"landlock_abi":4`) || !strings.Contains(string(raw), `"not_enforced":[`) {
		t.Fatalf("manifest JSON: %s", raw)
	}
}

// A compiled-in connector runs in this process, under no connector sandbox:
// nothing is recorded, and the field is absent from the manifest.
func TestManifestRecordsNoSandboxForACompiledInConnector(t *testing.T) {
	m := manifest.New("connect", "")
	recordSandbox(m, process.SandboxReport{}, false)
	if m.Source.Sandbox != nil {
		t.Fatalf("a compiled-in connector has a sandbox: %+v", m.Source.Sandbox)
	}
	for _, c := range []struct{ version, kind string }{{"v1", "memv2eq"}, {"v2", "memv2eq"}} {
		_, m, _ := landedBy(t, c.version, c.kind)
		if m.Source.Sandbox != nil {
			t.Errorf("%s %s (compiled in): sandbox %+v", c.version, c.kind, m.Source.Sandbox)
		}
	}
}
