package runner

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// What two runs of a contract put at the destination never has one name: a
// table there can name the first run's file, and the second would replace its
// rows. artio-ship and the mirrors use the file's own name, and the loader
// commits the file by that name.
func TestTwoRunsNeverPutTheirFilesInOnePlace(t *testing.T) {
	for _, tc := range []struct {
		name, flow string
		parallel   int
	}{
		{"one file", contract.FlowExtractTransferIngest, 0},
		{"in parallel", contract.FlowExtractTransferIngest, 4},
		{"the sender's file, with one name each day", contract.FlowTransferIngest, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir, opts, c, contractPath := committedRunFixture(t)
			c.Extract.Parallel = tc.parallel
			if tc.flow == contract.FlowTransferIngest {
				c = testContract(tc.flow, filepath.Join(dir, "daily.parquet"))
				writeExtractManifest(t, c.Source.Path+".manifest.json", c.Source.Path, c.Fingerprint(), nil)
			}
			t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
			said := filepath.Join(dir, "said")
			t.Setenv("TEST_SAID", said)
			for _, tool := range []string{"artio-ship", "artio-load"} {
				script := "#!/bin/sh\necho \"" + tool + " $*\" >> \"$TEST_SAID\"\nTEST_PARQ_TOOL=" + tool +
					" exec \"$TEST_PARQ_BINARY\" -test.run=TestToolProcess -- \"$@\"\n"
				if err := os.WriteFile(filepath.Join(opts.BinDir, tool), []byte(script), 0o750); err != nil {
					t.Fatal(err)
				}
			}
			places := map[string]bool{}
			for run := 1; run <= 2; run++ {
				if err := os.RemoveAll(said); err != nil {
					t.Fatal(err)
				}
				if err := Run(c, contractPath, opts); err != nil {
					t.Fatal(err)
				}
				shipped, committed := "", ""
				for _, l := range lines(t, said) {
					args := strings.Fields(l)
					switch {
					case args[0] == "artio-ship":
						shipped = "s3://landing/" + flagValue(args, "--dest-path")
						places[shipped+"/"+filepath.Base(flagValue(args, "--source"))] = true
					case args[1] == "append":
						committed = flagValue(args, "-object-prefix")
					}
				}
				if shipped != committed {
					t.Fatalf("run %d sent its files to %s, and the loader looks in %s", run, shipped, committed)
				}
			}
			if len(places) != 2 {
				t.Fatalf("two runs put their files in %v", places)
			}
		})
	}
}

// A batch that an earlier run left owed is looked for where that run put it.
func TestAnOwedBatchIsLookedForWhereItsRunPutIt(t *testing.T) {
	c := testContract(contract.FlowTransferIngest, "/in/daily.parquet")
	if got := landedBy(c, "/state/customer/runs/20261228T000000Z", "s3://landing/customer/"); got != "s3://landing/customer/20261228T000000Z" {
		t.Fatal(got)
	}
	// What configures the store stays behind the path, as the loader has it.
	if got := landedBy(c, "/runs/r1", "s3://landing/raw data/customer/?endpoint=https://s3.example:9000&region=eu"); got != "s3://landing/raw data/customer/r1?endpoint=https://s3.example:9000&region=eu" {
		t.Fatal(got)
	}
	// A transfer's path is no URL, whatever is in it.
	if got := landedBy(c, "/runs/r1", "customer/a?b"); got != "customer/a?b/r1" {
		t.Fatal(got)
	}
	if got := landedBy(c, "/state/customer/runs/x", contract.TablePrefix); got != contract.TablePrefix {
		t.Fatal(got)
	}
	c = testContract(contract.FlowExtractTransferIngest, "")
	if got := landedBy(c, "/state/customer/runs/x", "s3://landing/customer"); got != "s3://landing/customer" {
		t.Fatal(got)
	}
}
