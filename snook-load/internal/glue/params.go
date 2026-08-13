// Package glue writes column classification into the AWS Glue Data Catalog as
// per-column Parameters.
//
// Glue's Column has a Parameters map, which is genuine column-level metadata —
// unlike an Iceberg table property, which describes the table and leaves the
// reader to work out which column it meant.
package glue

import (
	"fmt"
	"sort"
	"strings"
)

// Parameter keys. Namespaced so the set can be found, updated and removed
// without disturbing anything else on the column, and split into class and
// protection for the same reason Unity's tags are: a rule binds to a key and a
// value, and a packed `pci:vault-token` is a string someone has to parse first.
const (
	ClassKey      = "snook.class"
	ProtectionKey = "snook.protection"
	ContractKey   = "snook.contract"
)

// Prefix is what this platform owns on a column.
const Prefix = "snook."

// Column is one classified column.
type Column struct {
	Name     string
	Class    string
	Mode     string
	Contract string
}

// Parameters renders the column's classification.
//
// Unlike Unity's tags, Glue parameters are ordinary strings, so `vault-token`
// survives as written and the value in the catalog matches the value in the
// contract.
func (c Column) Parameters() map[string]string {
	out := map[string]string{
		ClassKey:      c.Class,
		ProtectionKey: c.Mode,
	}
	if c.Contract != "" {
		out[ContractKey] = c.Contract
	}
	return out
}

// Apply returns the parameter map a column should end up with: everything not
// owned by this platform, plus the classification when there is one.
//
// A column that is no longer classified has this platform's keys removed
// rather than left behind — a stale `snook.class = pii` would keep describing a
// classification the contract has dropped, and unlike an Iceberg table property
// there is no reason to tombstone it, because Glue can genuinely delete a key.
func Apply(existing map[string]string, col *Column) map[string]string {
	out := make(map[string]string, len(existing)+3)
	for key, value := range existing {
		if strings.HasPrefix(key, Prefix) {
			continue // this platform's, rewritten below or dropped
		}
		out[key] = value
	}
	if col != nil {
		for key, value := range col.Parameters() {
			out[key] = value
		}
	}
	return out
}

// Changed reports whether a column's parameters need updating.
//
// Compared before writing because Glue's UpdateTable rewrites the table
// definition: an unnecessary call is a needless chance to clobber something,
// and on an Iceberg-backed table it is a needless conflict with whatever else
// is committing.
func Changed(existing, desired map[string]string) bool {
	if len(existing) != len(desired) {
		return true
	}
	for key, value := range desired {
		if existing[key] != value {
			return true
		}
	}
	return false
}

// Describe renders the classification for a log line, sorted so two identical
// publishes read identically.
func Describe(cols []Column) string {
	parts := make([]string, 0, len(cols))
	for _, c := range cols {
		parts = append(parts, fmt.Sprintf("%s=%s:%s", c.Name, c.Class, c.Mode))
	}
	sort.Strings(parts)
	return strings.Join(parts, ",")
}
