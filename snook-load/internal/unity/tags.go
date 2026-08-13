// Package unity writes column classification into Unity Catalog as native
// column tags.
//
// Table properties already carry the classification, and they are portable, but
// they are not what governance binds to. A Unity column mask or row filter
// attaches to a column TAG; a policy written against a table property matches
// nothing. A classification that stops at properties is visible to a person
// reading the table and invisible to the thing meant to act on it.
//
// # Which Unity Catalog
//
// Two products share the name. This targets Databricks-managed Unity Catalog.
// The open-source Unity Catalog (unitycatalog.io) has no tag support at all —
// its OpenAPI spec as of v0.5.1 contains no tag paths and ColumnInfo has no tag
// field — so there is nothing to call there, and that is a fact about the
// product rather than a gap in this client.
package unity

import (
	"fmt"
	"regexp"
	"strings"
)

// Tag keys. Two keys rather than one compound value, because a policy binds to
// a key and a value: `snook_class = 'pci'` is a governance rule someone can
// write, and `snook_classification = 'pci:vault-token'` is a string they have to
// parse first. The split is the difference between a tag that is usable and one
// that merely records something.
const (
	// ClassKey is the sensitivity: pci or pii.
	ClassKey = "snook_class"

	// ProtectionKey is what is done to the value.
	//
	// Worth tagging separately, and worth tagging even when nothing is done. A
	// mask policy over pii columns wants to skip the ones already tokenized,
	// and a reviewer hunting for exposure wants exactly the opposite — both
	// questions need this key present, not inferred from its absence.
	ProtectionKey = "snook_protection"

	// ContractKey names the contract that made the assertion, so a tag can be
	// traced back to the file that produced it.
	ContractKey = "snook_contract"
)

// Unity's limits, enforced here so a rejection is explained in our terms rather
// than surfacing as an opaque 400 from the API.
const (
	MaxKeyLength   = 256
	MaxValueLength = 256
)

// prohibited characters in a Unity tag key or value: . , - = / : and
// leading or trailing spaces.
//
// The hyphen is the one that matters here and it is easy to miss: this
// platform's own protection modes are spelled `vault-token` and `classified-
// clear`, so the obvious tag value is rejected by Unity. Values are normalised
// rather than passed through and left to fail at the API.
var prohibited = regexp.MustCompile(`[.,\-=/:]`)

// tagSafe converts a value into something Unity will accept.
//
// Deliberately lossy in one direction only — separators become underscores —
// so `vault-token` becomes `vault_token` and stays legible. A value that
// normalises to nothing is an error rather than an empty tag, because an empty
// tag value reads as "no protection recorded" rather than "the value was
// unrepresentable".
func tagSafe(value string) (string, error) {
	out := prohibited.ReplaceAllString(strings.TrimSpace(value), "_")
	out = strings.Join(strings.Fields(out), "_")
	// At least one letter or digit, not merely non-empty: a value of "-.-"
	// normalises to "___", which is technically acceptable to Unity and
	// meaningless to anyone reading it.
	if !hasAlphanumeric(out) {
		return "", fmt.Errorf("%q contains nothing Unity accepts in a tag value", value)
	}
	if len(out) > MaxValueLength {
		out = out[:MaxValueLength]
	}
	return out, nil
}

// Column is one classified column to tag.
type Column struct {
	Name     string
	Class    string
	Mode     string
	Contract string
}

// Tags renders the tag key/value pairs, normalised for Unity.
func (c Column) Tags() (map[string]string, error) {
	class, err := tagSafe(c.Class)
	if err != nil {
		return nil, fmt.Errorf("class: %w", err)
	}
	mode, err := tagSafe(c.Mode)
	if err != nil {
		return nil, fmt.Errorf("protection: %w", err)
	}
	out := map[string]string{ClassKey: class, ProtectionKey: mode}
	if c.Contract != "" {
		// A contract name is free text and routinely contains hyphens
		// (customers-ebcdic), which Unity rejects outright.
		contract, err := tagSafe(c.Contract)
		if err != nil {
			return nil, fmt.Errorf("contract: %w", err)
		}
		out[ContractKey] = contract
	}
	return out, nil
}

// TagKeys is every key this platform owns on a column, in a stable order.
// Used when clearing the tags of a column the contract no longer classifies.
func TagKeys() []string {
	return []string{ClassKey, ProtectionKey, ContractKey}
}

// identifier is what may appear in a Unity entity name part.
var identifier = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)

// EntityName builds the four-part name Unity identifies a column by:
// catalog.schema.table.column.
//
// A three-part table is required, and a two-part one is an error rather than
// something to guess a catalog for. Guessing would tag a column in a different
// catalog that happens to have the same schema and table name — a silent
// mis-tag is worse than a refusal, because the policy that binds to it would
// then be protecting the wrong data while appearing to work.
func EntityName(table, column string) (string, error) {
	parts := strings.Split(table, ".")
	if len(parts) != 3 {
		return "", fmt.Errorf(
			"Unity column tags need a three-part table (catalog.schema.table), got %q; "+
				"set destination.table to include the catalog", table)
	}
	for _, part := range append(parts, column) {
		if !identifier.MatchString(part) {
			return "", fmt.Errorf("%q is not a plain identifier", part)
		}
	}
	return table + "." + column, nil
}

// hasAlphanumeric reports whether the value carries any actual content.
func hasAlphanumeric(s string) bool {
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') {
			return true
		}
	}
	return false
}
