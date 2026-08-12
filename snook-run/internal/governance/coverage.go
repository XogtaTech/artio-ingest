package governance

import (
	"fmt"
	"sort"
	"strings"
)

// Coverage checks that the source-to-target column mapping actually resolves.
//
// The column lineage facet is only as good as the names in it. A derivation
// naming CARD_NUMBER when the source schema has CARD_NUM emits perfectly well,
// posts 201, and draws an edge to a column that does not exist — a lineage graph
// that looks complete and is wrong. Nothing upstream catches it, because neither
// the schema facet nor the lineage facet is validated against the other.
//
// So they are checked against each other here. The 1-1 mapping is asserted
// rather than assumed.
type Coverage struct {
	// UnknownSourceFields are derivations pointing at input columns the input
	// schema does not contain. Always a bug: the edge would dangle.
	UnknownSourceFields []string

	// UnmappedOutputs are output columns with no derivation. The lineage graph
	// simply omits them, so an assessor asking "where did this come from?" gets
	// no answer — including for a column that should have been tokenized.
	UnmappedOutputs []string

	// DroppedInputs are input columns no output derives from. Usually
	// legitimate — not every source column is carried — but worth reporting,
	// because a *tokenized* source column silently not carried is a different
	// matter from a spare address line.
	DroppedInputs []string
}

// Complete reports whether the mapping is sound: every derivation resolves and
// every output column is accounted for. Dropped inputs do not make it unsound.
func (c Coverage) Complete() bool {
	return len(c.UnknownSourceFields) == 0 && len(c.UnmappedOutputs) == 0
}

// Err returns a non-nil error describing the unsound parts, or nil.
func (c Coverage) Err() error {
	if c.Complete() {
		return nil
	}
	var parts []string
	if len(c.UnknownSourceFields) > 0 {
		parts = append(parts, fmt.Sprintf("derivations name input columns that do not exist: %s",
			strings.Join(c.UnknownSourceFields, ", ")))
	}
	if len(c.UnmappedOutputs) > 0 {
		parts = append(parts, fmt.Sprintf("output columns with no recorded source: %s",
			strings.Join(c.UnmappedOutputs, ", ")))
	}
	return fmt.Errorf("column lineage is incomplete: %s", strings.Join(parts, "; "))
}

// CheckCoverage compares one output dataset's derivations against the schemas at
// both ends.
func CheckCoverage(input, output LineageDataset) Coverage {
	inputFields := make(map[string]bool, len(input.Fields))
	for _, f := range input.Fields {
		inputFields[f.Name] = true
	}
	outputFields := make(map[string]bool, len(output.Fields))
	for _, f := range output.Fields {
		outputFields[f.Name] = true
	}

	derivedOutputs := make(map[string]bool, len(output.ColumnDerivations))
	referencedInputs := make(map[string]bool, len(output.ColumnDerivations))

	var coverage Coverage
	for _, d := range output.ColumnDerivations {
		if d.Output != "" {
			derivedOutputs[d.Output] = true
		}
		if d.InputField == "" {
			continue
		}
		referencedInputs[d.InputField] = true
		// Only checkable against the default input; a derivation naming another
		// dataset is out of scope here.
		if d.InputDataset == "" && len(inputFields) > 0 && !inputFields[d.InputField] {
			coverage.UnknownSourceFields = append(coverage.UnknownSourceFields,
				fmt.Sprintf("%s -> %s", d.InputField, d.Output))
		}
	}

	for name := range outputFields {
		if !derivedOutputs[name] {
			coverage.UnmappedOutputs = append(coverage.UnmappedOutputs, name)
		}
	}
	for name := range inputFields {
		if !referencedInputs[name] {
			coverage.DroppedInputs = append(coverage.DroppedInputs, name)
		}
	}

	sort.Strings(coverage.UnknownSourceFields)
	sort.Strings(coverage.UnmappedOutputs)
	sort.Strings(coverage.DroppedInputs)
	return coverage
}
