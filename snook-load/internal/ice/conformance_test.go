package ice

import (
	"context"
	"fmt"
	"os"
	"strings"
	"testing"

	"github.com/apache/iceberg-go"
	icecatalog "github.com/apache/iceberg-go/catalog"
	_ "github.com/apache/iceberg-go/catalog/hadoop"
	"github.com/apache/iceberg-go/table"

	"github.com/XogtaTech/snook-load/internal/catalogprofile"
)

// Re-running the experiments the capability table was written from.
//
// catalogprofile.Of says what each catalog can be asked to do, and two of its
// entries are not derivable from anything — they were found by committing
// against a live Unity workspace and reading the error. A claim of that kind
// decays: the provider changes, the note stays, and the platform goes on
// working around a restriction that was lifted. The date in the table is a
// warning, not a defence.
//
// This is the defence. Each capability has a probe that performs the operation
// and reports what the catalog did, so the belief can be checked against the
// catalog rather than against a comment. The local Hadoop catalog is always
// available and answers for the permissive default; the named providers answer
// when the environment can reach them, and are listed as unverified when it
// cannot — which is itself the useful output, because "we have never rechecked
// Unity from CI" is a fact worth seeing.
//
// To check a real catalog:
//
//	SNOOK_CONFORMANCE_PROVIDER=unity \
//	SNOOK_CONFORMANCE_URI=https://…/api/2.1/unity-catalog/iceberg \
//	SNOOK_CONFORMANCE_TABLE=main.snook_conformance \
//	SNOOK_CONFORMANCE_PROPS='token=…,warehouse=…' \
//	go test ./internal/ice -run Conformance -v

// probe is one capability's experiment: it does the thing and says whether the
// catalog allowed it.
type probe func(t *testing.T, h *Handle, file string) (bool, error)

func probes() map[catalogprofile.Capability]probe {
	return map[catalogprofile.Capability]probe{
		// Two snapshots in one update: a removal and an addition committed
		// together, which is what a partition replacement is. MergeDelete with
		// the split disabled produces exactly that request.
		catalogprofile.MultipleSnapshotsPerCommit: func(t *testing.T, h *Handle, file string) (bool, error) {
			t.Helper()
			h.oneSnapshotPerCommit = false
			filter, err := h.PartitionEqual("day", "d1")
			if err != nil {
				// Unpartitioned fixture: any always-true removal will do, and
				// what is being probed is the shape of the request.
				filter = iceberg.AlwaysTrue{}
			}
			shape, err := h.MergeDelete(context.Background(), filter, []string{file},
				map[string]string{"snook-load.conformance": "multiple-snapshots"})
			if err != nil {
				return false, err
			}
			if shape != CommitAtomic {
				return false, fmt.Errorf("the probe did not send one update: shape %s", shape)
			}

			return true, nil
		},

		// The default name mapping: iceberg-go writes
		// schema.name-mapping.default whenever a table has none, so this probe
		// is an ordinary append with that write left switched on.
		catalogprofile.AcceptsNameMapping: func(t *testing.T, h *Handle, file string) (bool, error) {
			t.Helper()
			was := table.SuppressDefaultNameMapping
			table.SuppressDefaultNameMapping = false
			defer func() { table.SuppressDefaultNameMapping = was }()

			if err := h.AppendFiles(context.Background(), []string{file},
				map[string]string{"snook-load.conformance": "name-mapping"}); err != nil {
				return false, err
			}
			if err := h.Reload(context.Background()); err != nil {
				return false, err
			}
			// Accepted the commit but dropped the property: the catalog has
			// not refused, and it has not kept it either. Worth telling apart,
			// because the platform's reason for omitting the mapping is that
			// Unity refuses the request — not that it ignores it.
			if h.Tbl.NameMapping() == nil {
				return false, fmt.Errorf("the commit succeeded and the table has no name mapping")
			}

			return true, nil
		},
	}
}

// conformanceTarget is a catalog to check, and the provider name whose claims
// it answers for.
type conformanceTarget struct {
	provider string
	open     func(t *testing.T) (*Handle, string)
}

func localHadoopTarget(t *testing.T) (*Handle, string) {
	t.Helper()
	ctx := context.Background()
	warehouse := t.TempDir()
	cat, err := icecatalog.Load(ctx, "conformance", iceberg.Properties{
		"type": "hadoop", "warehouse": warehouse,
	})
	if err != nil {
		t.Fatal(err)
	}
	schema := iceberg.NewSchema(0,
		iceberg.NestedField{ID: 1, Name: "id", Type: iceberg.PrimitiveTypes.String},
		iceberg.NestedField{ID: 2, Name: "day", Type: iceberg.PrimitiveTypes.String},
	)
	if err := cat.CreateNamespace(ctx, table.Identifier{"raw"}, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := cat.CreateTable(ctx, table.Identifier{"raw", "conformance"}, schema); err != nil {
		t.Fatal(err)
	}
	h, err := Open(ctx, "hadoop", "", "raw.conformance", map[string]string{"warehouse": warehouse})
	if err != nil {
		t.Fatal(err)
	}

	return h, dayTwoFile(t, warehouse, [][2]string{{"a", "d2"}, {"b", "d2"}})
}

// envTarget is the catalog the environment names, when it names one.
func envTarget() (conformanceTarget, bool) {
	provider := strings.TrimSpace(os.Getenv("SNOOK_CONFORMANCE_PROVIDER"))
	ident := strings.TrimSpace(os.Getenv("SNOOK_CONFORMANCE_TABLE"))
	if provider == "" || ident == "" {
		return conformanceTarget{}, false
	}

	return conformanceTarget{provider: provider, open: func(t *testing.T) (*Handle, string) {
		t.Helper()
		props := map[string]string{}
		for _, pair := range strings.Split(os.Getenv("SNOOK_CONFORMANCE_PROPS"), ",") {
			if k, v, ok := strings.Cut(pair, "="); ok {
				props[strings.TrimSpace(k)] = strings.TrimSpace(v)
			}
		}
		catalogType, resolved, err := catalogprofile.Iceberg(provider, props)
		if err != nil {
			t.Fatal(err)
		}
		h, err := Open(context.Background(), catalogType,
			os.Getenv("SNOOK_CONFORMANCE_URI"), ident, resolved)
		if err != nil {
			t.Fatalf("open %s: %v", provider, err)
		}
		file := strings.TrimSpace(os.Getenv("SNOOK_CONFORMANCE_FILE"))
		if file == "" {
			t.Fatal("SNOOK_CONFORMANCE_FILE must name a parquet file already at the table's storage")
		}

		return h, file
	}}, true
}

func TestCatalogCapabilitiesConformance(t *testing.T) {
	targets := []conformanceTarget{{provider: "hadoop", open: localHadoopTarget}}
	if env, ok := envTarget(); ok {
		targets = append(targets, env)
	}

	checked := map[string]bool{}
	for _, target := range targets {
		checked[strings.ToLower(target.provider)] = true
		for capability, run := range probes() {
			t.Run(target.provider+"/"+string(capability), func(t *testing.T) {
				h, file := target.open(t)
				want := catalogprofile.Of(target.provider, capability)

				got, err := run(t, h, file)
				if !got && err == nil {
					t.Fatal("the probe reported no and gave no reason")
				}
				if got != want.Available {
					t.Errorf("the table says %s %s=%v (%s, checked %q) and the catalog says %v: %v",
						target.provider, capability, want.Available, want.Basis, want.Checked, got, err)
				}
			})
		}
	}

	// What was not checked is the interesting half. Named rather than
	// silently skipped: a capability table whose only verified row is the
	// local filesystem should say so out loud.
	var unverified []string
	for _, p := range catalogprofile.Providers() {
		if !checked[p] {
			unverified = append(unverified, p)
		}
	}
	if len(unverified) > 0 {
		t.Logf("declared but not verified on this run: %s", strings.Join(unverified, ", "))
		t.Logf("set SNOOK_CONFORMANCE_PROVIDER, _URI, _TABLE, _PROPS and _FILE to check one of them")
	}
}

// Whatever else changes, the table has to stay answerable: a claim found by
// experiment carries the day it was found, and a restriction is described in
// one place so an error message and a document cannot disagree about it.
func TestEveryClaimSaysHowItIsKnown(t *testing.T) {
	for _, c := range catalogprofile.Capabilities() {
		for _, p := range append(catalogprofile.Providers(), "hadoop", "") {
			s := catalogprofile.Of(p, c)
			if s.Why == "" {
				t.Errorf("%s/%s: no reason given", p, c)
			}
			if s.Basis == catalogprofile.ByExperiment && s.Checked == "" {
				t.Errorf("%s/%s: found by experiment and carries no date", p, c)
			}
			if s.Basis != catalogprofile.ByExperiment && s.Checked != "" {
				t.Errorf("%s/%s: carries a date %q but was not found by experiment",
					p, c, s.Checked)
			}
		}
	}
}

// A restriction is listed once. The split-commit path and anything that
// explains it to an operator read the same list, so they cannot drift.
func TestRestrictionsAreListedInOnePlace(t *testing.T) {
	got := catalogprofile.Restricted(catalogprofile.MultipleSnapshotsPerCommit)
	if len(got) != 1 || got[0] != "unity" {
		t.Errorf("restricted providers = %v, want [unity]", got)
	}
	for _, p := range got {
		if !oneSnapshotPerCommit(p) {
			t.Errorf("%s is listed as restricted and the commit path does not split for it", p)
		}
	}
	for _, p := range catalogprofile.Providers() {
		if catalogprofile.Of(p, catalogprofile.MultipleSnapshotsPerCommit).Available && oneSnapshotPerCommit(p) {
			t.Errorf("%s is not listed as restricted and the commit path splits for it anyway", p)
		}
	}
}
