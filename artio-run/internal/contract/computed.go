package contract

import (
	"fmt"
	"strings"
	"time"
)

// Added columns: values the pipeline knows and the record does not carry.
//
// A process timestamp, the source system's name, the batch date the scheduler
// passed in. They are constant for the whole run by design. Per-row expressions
// would need an evaluator, a type system and a failure story for row 40,000;
// a constant needs none of that, and the value that reached the file is visible
// in the run manifest's argv rather than reconstructed from a rule.

// AddedColumn is a destination column with no source column behind it.
type AddedColumn struct {
	Name string `yaml:"name" json:"name"`
	// Type is the destination type: string | long | date | timestamp.
	Type string `yaml:"type" json:"type"`
	// Value is a literal, or a ${...} reference resolved at run time.
	Value string `yaml:"value" json:"value"`
}

// AddedTypes is the closed set. Deliberately small: every one of these has an
// unambiguous textual form, so what the contract says and what lands in the
// table cannot drift apart through a formatting choice.
var AddedTypes = map[string]bool{
	"string": true, "long": true, "date": true, "timestamp": true,
}

// Run-time references an added column's value may use.
const (
	RefRunStartedAt = "${run.started_at}" // RFC3339, UTC
	RefRunDate      = "${run.date}"       // YYYY-MM-DD, UTC
	RefRunID        = "${run.id}"         // the native run ID
	RefContractName = "${contract.name}"
	// RefBusinessDate is the day the data is for, as the sender said it in
	// the control file (business_date / effective_date) or the operator on
	// the command line; the run's own date when nobody said. A feed that
	// arrives after midnight is still yesterday's business, and an SCD2
	// version should start on that day, not on the day the file was read.
	RefBusinessDate = "${run.business_date}" // YYYY-MM-DD
)

// KnownRefs is what a value may reference, and what each yields.
var KnownRefs = map[string]string{
	RefRunStartedAt: "when the run started, RFC3339 UTC",
	RefRunDate:      "the run's date, YYYY-MM-DD UTC",
	RefRunID:        "the run's native ID",
	RefContractName: "this contract's name",
	RefBusinessDate: "the business (effective) date the control file or -business-date named, YYYY-MM-DD; the run's date otherwise",
}

// RunValues are the substitutions for one run.
type RunValues struct {
	StartedAt    time.Time
	RunID        string
	ContractName string
	// BusinessDate is YYYY-MM-DD, or empty for the run's own date.
	BusinessDate string
}

// EffectiveDate is what ${run.business_date} resolves to.
func (v RunValues) EffectiveDate() string {
	if v.BusinessDate != "" {
		return v.BusinessDate
	}
	return v.StartedAt.UTC().Format("2006-01-02")
}

// NormalizeBusinessDate accepts YYYY-MM-DD or YYYYMMDD and returns
// YYYY-MM-DD; anything else is refused with the value named.
func NormalizeBusinessDate(value string) (string, error) {
	value = strings.TrimSpace(value)
	if value == "" {
		return "", nil
	}
	for _, layout := range []string{"2006-01-02", "20060102"} {
		if t, err := time.Parse(layout, value); err == nil {
			return t.Format("2006-01-02"), nil
		}
	}
	return "", fmt.Errorf("business date %q is not YYYY-MM-DD", value)
}

// Resolve substitutes the ${...} references in an added column's value.
//
// An unknown reference is an error rather than being left as literal text. A
// column silently containing the string "${run.startd_at}" for every row of
// every run is the kind of thing nobody notices until someone tries to use it.
func (v RunValues) Resolve(value string) (string, error) {
	if !strings.Contains(value, "${") {
		return value, nil
	}
	replacements := map[string]string{
		RefRunStartedAt: v.StartedAt.UTC().Format(time.RFC3339),
		RefRunDate:      v.StartedAt.UTC().Format("2006-01-02"),
		RefRunID:        v.RunID,
		RefContractName: v.ContractName,
		RefBusinessDate: v.EffectiveDate(),
	}
	out := value
	for ref, actual := range replacements {
		out = strings.ReplaceAll(out, ref, actual)
	}
	if i := strings.Index(out, "${"); i >= 0 {
		end := strings.Index(out[i:], "}")
		unknown := out[i:]
		if end >= 0 {
			unknown = out[i : i+end+1]
		}
		return "", fmt.Errorf("unknown reference %s in value %q", unknown, value)
	}
	return out, nil
}

// validateAdded checks the added-column block.
func (c *Contract) validateAdded() error {
	if len(c.Schema.Added) == 0 {
		return nil
	}

	// Destination names already claimed by source columns, so an added column
	// cannot quietly shadow one.
	taken := map[string]string{}
	for _, f := range c.Schema.Fields {
		if f.Skip {
			continue
		}
		taken[strings.ToUpper(f.TargetName())] = f.Name
	}

	for _, a := range c.Schema.Added {
		if a.Name == "" {
			return fmt.Errorf("schema.added has an entry with no name")
		}
		if !targetNamePattern.MatchString(a.Name) {
			return fmt.Errorf(
				"schema.added[%s].name is not a plain identifier: letters, digits and "+
					"underscore, not starting with a digit", a.Name)
		}
		if !AddedTypes[a.Type] {
			return fmt.Errorf(
				"schema.added[%s].type %q is not one of string|long|date|timestamp",
				a.Name, a.Type)
		}
		if a.Value == "" {
			return fmt.Errorf(
				"schema.added[%s].value is empty; a column of empty strings is almost "+
					"certainly not what was meant, so it has to be written out "+
					"explicitly as a quoted value", a.Name)
		}
		key := strings.ToUpper(a.Name)
		if src, dup := taken[key]; dup {
			return fmt.Errorf(
				"schema.added[%s] collides with source column %q, which already "+
					"targets that destination column", a.Name, src)
		}
		taken[key] = "schema.added"

		// Catch a bad reference now rather than at run time: the contract is
		// validated in CI, the run happens at 3am.
		probe := RunValues{StartedAt: time.Unix(0, 0), RunID: "probe", ContractName: c.Name}
		if _, err := probe.Resolve(a.Value); err != nil {
			known := make([]string, 0, len(KnownRefs))
			for ref := range KnownRefs {
				known = append(known, ref)
			}
			return fmt.Errorf("schema.added[%s]: %w (known: %s)",
				a.Name, err, strings.Join(known, ", "))
		}
	}

	// Same constraint as alias and skip, for the same reason.
	switch c.Flow() {
	case FlowIngestOnly, FlowTransferIngest:
		return fmt.Errorf(
			"schema.added is set, but flow %q has no step that writes the data: "+
				"the source files are added to the table as-is, so a column cannot "+
				"be added to them", c.Flow())
	}
	return nil
}
