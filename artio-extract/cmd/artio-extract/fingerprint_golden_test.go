package main

import (
	"encoding/json"
	"flag"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"

	"github.com/xogtatech/gomainframe/copybook"
	"github.com/xogtatech/gomainframe/db2"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// The layout fingerprint is how a dataset notices that its copybook changed,
// so changing how it is computed is itself a layout change for every dataset
// that already has one. These goldens were computed before trailing-P scaling
// (ScaleUp) joined the type descriptor, from every copybook and LOAD card in
// this repository: a layout without trailing P must keep exactly the
// fingerprint it had, and only one with trailing P may move.
//
// The four layouts with groups (ms, nonterm, occurs_group, odo) were moved
// once, deliberately, when the manifest started naming the columns the writer
// produces: a group's leaves by their path (og_addr_og_street), and a group
// that OCCURS as the one list column it is written as.

var updateFingerprints = flag.Bool("update-fingerprints", false, "rewrite testdata/fingerprints.golden.json")

const fingerprintGolden = "testdata/fingerprints.golden.json"

// fingerprintCorpus is every schema source in the repository, relative to this
// directory.
var fingerprintCorpus = []string{
	"../../../artio-decode/testdata/*.cpy",
	"../../../artio-decode/testdata/db2/*.ctl",
	"../../../artio-decode/examples/*.cpy",
	"../../../docs/measurements/*/harness/*.cpy",
}

type goldenSchema struct {
	Fingerprint string   `json:"fingerprint"`
	Types       []string `json:"types"`
}

// schemaOf derives the fields the way a run does: parse, resolve fillers with
// the run's defaults, then writtenFields.
func schemaOf(t *testing.T, path string) (goldenSchema, bool) {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var root *copybook.Node
	if strings.HasSuffix(path, ".ctl") {
		root, err = db2.Parse(string(b))
	} else {
		root, err = copybook.Parse(string(b))
	}
	if err != nil {
		t.Fatalf("%s: %v", path, err)
	}
	cfg, _ := cfgFor("", "", "", "")
	copybook.ResolveFillers(root, cfg.DropGroupFillers, cfg.DropValueFillers)
	fields := writtenFields(root, cfg)
	var g goldenSchema
	trailingP := false
	for _, f := range fields {
		g.Types = append(g.Types, f.Name+" "+f.Type)
	}
	var walk func(n *copybook.Node)
	walk = func(n *copybook.Node) {
		if n.Pic != nil && n.Pic.ScaleUp > 0 {
			trailingP = true
		}
		for _, c := range n.Children {
			walk(c)
		}
	}
	walk(root)
	g.Fingerprint = manifest.Fingerprint(fields)
	return g, trailingP
}

func TestLayoutFingerprintsOfTheCorpusAreUnchanged(t *testing.T) {
	var paths []string
	for _, pat := range fingerprintCorpus {
		m, err := filepath.Glob(pat)
		if err != nil {
			t.Fatal(err)
		}
		paths = append(paths, m...)
	}
	sort.Strings(paths)
	if len(paths) < 30 {
		t.Fatalf("found %d schema sources; the corpus has gone missing", len(paths))
	}

	got := map[string]goldenSchema{}
	withP := map[string]bool{}
	for _, p := range paths {
		key := strings.TrimPrefix(filepath.ToSlash(p), "../../../")
		got[key], withP[key] = schemaOf(t, p)
	}
	if *updateFingerprints {
		b, _ := json.MarshalIndent(got, "", "  ")
		if err := os.WriteFile(fingerprintGolden, append(b, '\n'), 0o644); err != nil {
			t.Fatal(err)
		}
		t.Skip("goldens rewritten")
	}

	b, err := os.ReadFile(fingerprintGolden)
	if err != nil {
		t.Fatal(err)
	}
	var want map[string]goldenSchema
	if err := json.Unmarshal(b, &want); err != nil {
		t.Fatal(err)
	}
	if len(want) != len(got) {
		t.Errorf("corpus has %d schema sources, goldens %d", len(got), len(want))
	}
	moved := 0
	for key, w := range want {
		g, ok := got[key]
		if !ok {
			t.Errorf("%s: in the goldens, not in the corpus", key)
			continue
		}
		if !withP[key] {
			if g.Fingerprint != w.Fingerprint || strings.Join(g.Types, "\n") != strings.Join(w.Types, "\n") {
				t.Errorf("%s: no trailing P, yet its fingerprint moved:\n got %s %v\nwant %s %v",
					key, g.Fingerprint, g.Types, w.Fingerprint, w.Types)
			}
			continue
		}
		// Trailing P: only the trailing-P fields' descriptors change.
		moved++
		if g.Fingerprint == w.Fingerprint {
			t.Errorf("%s: has trailing P, but its fingerprint did not change", key)
		}
		for i := range g.Types {
			if g.Types[i] != w.Types[i] && !strings.HasPrefix(g.Types[i], w.Types[i]+":p") {
				t.Errorf("%s: descriptor %q became %q", key, w.Types[i], g.Types[i])
			}
		}
	}
	if moved != 1 {
		t.Errorf("%d corpus layouts carry trailing P, want 1 (pscale.cpy)", moved)
	}
}

func fingerprintOf(t *testing.T, cb string) (string, []manifest.Field) {
	t.Helper()
	root, err := copybook.Parse(cb)
	if err != nil {
		t.Fatal(err)
	}
	cfg, _ := cfgFor("", "", "", "")
	fields := writtenFields(root, cfg)
	return manifest.Fingerprint(fields), fields
}

// Changing 9(2) to 9(2)PPP multiplies every value by 1000: it is a layout
// change, and the fingerprint has to say so. Leading P (a fractional scale)
// already did, through the scale.
func TestPScalingIsInTheFingerprint(t *testing.T) {
	rec := func(pic string) string {
		return "       01  R.\n           05  F  PIC " + pic + ".\n"
	}
	base, baseFields := fingerprintOf(t, rec("9(2)"))
	if baseFields[0].Type != "display:cat1:d2.s0" {
		t.Fatalf("9(2) descriptor %q: the descriptor of a layout without P must not change", baseFields[0].Type)
	}
	for _, pic := range []string{"9(2)PPP", "9(2)P", "PPP9(2)", "VPPP9(2)", "S9(2)PPP"} {
		fp, fields := fingerprintOf(t, rec(pic))
		if fp == base {
			t.Errorf("PIC %s has the fingerprint of PIC 9(2) (%s)", pic, fields[0].Type)
		}
	}
	if _, f := fingerprintOf(t, rec("9(2)PPP")); f[0].Type != "display:cat1:d2.s0:p3" {
		t.Errorf("9(2)PPP descriptor %q, want display:cat1:d2.s0:p3", f[0].Type)
	}
	// PPP and PP are different scalings of the same digits.
	if a, _ := fingerprintOf(t, rec("9(2)PP")); a == func() string { s, _ := fingerprintOf(t, rec("9(2)PPP")); return s }() {
		t.Error("9(2)PP and 9(2)PPP share a fingerprint")
	}
	// Leading P is a scale, as V is: PPP9(2) and V9(5) differ in digits, and
	// PPP9(2) and VPPP9(2) are the same picture.
	a, _ := fingerprintOf(t, rec("PPP9(2)"))
	b, _ := fingerprintOf(t, rec("VPPP9(2)"))
	if a != b {
		t.Error("PPP9(2) and VPPP9(2) are the same picture but fingerprint differently")
	}
}
