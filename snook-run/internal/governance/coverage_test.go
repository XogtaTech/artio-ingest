package governance

import "testing"

func TestCoverageAcceptsAWellFormedMapping(t *testing.T) {
	run := sampleRun()
	c := CheckCoverage(run.Inputs[0], run.Outputs[0])
	if !c.Complete() {
		t.Fatalf("sample run should be complete: %v", c.Err())
	}
	if len(c.DroppedInputs) != 0 {
		t.Errorf("DroppedInputs = %v, want none", c.DroppedInputs)
	}
}

// TestCoverageCatchesATypo is the case that motivated this. A derivation naming
// CARD_NUMBER when the source has CARD_NUM emits fine, posts 201, and draws an
// edge to a column that does not exist — a graph that looks complete and is
// wrong.
func TestCoverageCatchesATypo(t *testing.T) {
	run := sampleRun()
	run.Outputs[0].ColumnDerivations[0].InputField = "CARD_NUMBER" // source has CARD_NUM

	c := CheckCoverage(run.Inputs[0], run.Outputs[0])
	if c.Complete() {
		t.Fatal("a dangling source reference was accepted")
	}
	if len(c.UnknownSourceFields) != 1 {
		t.Errorf("UnknownSourceFields = %v", c.UnknownSourceFields)
	}
	if c.Err() == nil {
		t.Error("Err() returned nil for an unsound mapping")
	}
}

// TestCoverageCatchesAnUnmappedOutput: an output column with no derivation is
// absent from the graph entirely, so "where did this come from?" has no answer —
// including for a column that should have been tokenized.
func TestCoverageCatchesAnUnmappedOutput(t *testing.T) {
	run := sampleRun()
	run.Outputs[0].ColumnDerivations = run.Outputs[0].ColumnDerivations[:2] // drop branch

	c := CheckCoverage(run.Inputs[0], run.Outputs[0])
	if c.Complete() {
		t.Fatal("an output column with no source was accepted")
	}
	if len(c.UnmappedOutputs) != 1 || c.UnmappedOutputs[0] != "branch" {
		t.Errorf("UnmappedOutputs = %v, want [branch]", c.UnmappedOutputs)
	}
}

// TestDroppedInputsAreReportedNotFailed: not carrying a source column is
// legitimate, so it is reported rather than treated as an error.
func TestDroppedInputsAreReportedNotFailed(t *testing.T) {
	run := sampleRun()
	run.Inputs[0].Fields = append(run.Inputs[0].Fields, LineageField{Name: "ADDR_LINE_2", Type: "string"})

	c := CheckCoverage(run.Inputs[0], run.Outputs[0])
	if !c.Complete() {
		t.Errorf("dropping a source column should not make the mapping unsound: %v", c.Err())
	}
	if len(c.DroppedInputs) != 1 || c.DroppedInputs[0] != "ADDR_LINE_2" {
		t.Errorf("DroppedInputs = %v, want [ADDR_LINE_2]", c.DroppedInputs)
	}
}

// TestEveryMaskedColumnResolves ties the two halves together: every column the
// run claims to have masked must trace to a real source column. A masked column
// with a dangling source is the worst combination — it asserts protection over
// something the graph cannot even locate.
func TestEveryMaskedColumnResolves(t *testing.T) {
	run := sampleRun()
	facet := BuildColumnLineage("p", run.Outputs[0].ColumnDerivations, run.Inputs[0])

	inputFields := map[string]bool{}
	for _, f := range run.Inputs[0].Fields {
		inputFields[f.Name] = true
	}

	for _, column := range facet.MaskedColumns() {
		for _, in := range facet.Fields[column].InputFields {
			if !inputFields[in.Field] {
				t.Errorf("masked column %s traces to %s, which is not in the source schema",
					column, in.Field)
			}
		}
	}
}
