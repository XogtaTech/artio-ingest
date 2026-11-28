package catalogprofile

import (
	"fmt"
	"sort"
	"strings"
)

// Carrying classification into the catalog.
//
// The contract knows which columns are personal data and what, if anything, is
// done to them. Until that reaches the catalog it is a fact about a YAML file in
// a git repository, and the systems that could act on it — access policies, row
// filters, discovery tooling, the people writing queries — cannot see it.
//
// What a catalog can carry varies more than the word "supported" suggests, so
// the differences are modelled rather than averaged away. Every Iceberg catalog
// takes table properties, which is portable and enough to answer "which columns
// here are sensitive". Some catalogs also have native column tags, which is a
// different thing: tags are what a governed access policy binds to, and a
// property is not. Writing properties and calling it tag support would be the
// kind of claim nobody checks until an access rule silently matches nothing.

// PropertyPrefix namespaces everything written here, so the properties can be
// found, updated and removed as a set without touching anything else on the
// table.
const PropertyPrefix = "artio.classification."

// ColumnPrefix namespaces the per-column entries. Summaries live directly under
// PropertyPrefix, and the two are told apart deliberately: a per-column entry
// can go stale when a column is declassified, whereas a summary is rewritten in
// full every time and so never can.
const ColumnPrefix = PropertyPrefix + "column."

// ClassificationSupport describes how far a provider can carry classification.
type ClassificationSupport struct {
	// Properties is true when table-level properties survive on this catalog.
	Properties bool

	// NativeColumnTags is true when the catalog has first-class column tags
	// that access policies can bind to.
	NativeColumnTags bool

	// NativeVia names the API that would carry those tags, when it is not the
	// Iceberg REST endpoint this platform speaks. Non-empty means "there is a
	// better home for this and we are not writing to it".
	NativeVia string

	// Note is what to tell the operator when the native path is available but
	// not configured. Printed only in that case, so it describes what is
	// missing rather than asserting the tags are never written — the gap
	// should be stated, not left for someone to discover from an access rule
	// that matches nothing.
	Note string
}

// Classification reports what the named provider can carry.
func Classification(provider string) ClassificationSupport {
	switch strings.ToLower(strings.TrimSpace(provider)) {
	case "", "rest", "biglake":
		// BigLake speaks Iceberg REST; table properties land as they do on
		// any REST catalog. Its column-level policy tags live in BigQuery's
		// own API, which this endpoint is not.
		return ClassificationSupport{Properties: true}

	case "polaris":
		// Polaris speaks Iceberg REST, so properties land normally. Its access
		// control is a grant model over catalogs, namespaces and tables rather
		// than column tags, so there is no column-tag API being skipped here.
		return ClassificationSupport{Properties: true}

	case "unity":
		// Unity Catalog reads the Iceberg REST endpoint this platform uses, so
		// properties land. Its column tags — the thing row filters and column
		// masks actually bind to — live behind the Unity REST API and SQL
		// (ALTER TABLE ... ALTER COLUMN ... SET TAGS), which is not this
		// endpoint. Said plainly because "classification is in Unity" would
		// otherwise be read as "the tags are set".
		return ClassificationSupport{
			Properties:       true,
			NativeColumnTags: true,
			NativeVia:        "Unity REST API / ALTER COLUMN SET TAGS",
			Note: "Unity Catalog column tags are set through the Unity API rather " +
				"than the Iceberg REST endpoint, and need credentials. Without them " +
				"the classification is carried in table properties only, and access " +
				"policies that bind to column tags will not see it.",
		}

	case "glue":
		// Glue holds per-column Parameters, which is genuine column-level
		// metadata. They are written through the Glue API rather than the
		// Iceberg catalog protocol, using the default AWS credential chain.
		return ClassificationSupport{
			Properties:       true,
			NativeColumnTags: true,
			NativeVia:        "AWS Glue UpdateTable column Parameters",
		}

	case "hive":
		// Hive Metastore has column comments and nothing structured.
		return ClassificationSupport{
			Properties: true,
			Note: "Hive Metastore has no column-level classification beyond comments; " +
				"the classification is carried in table properties only.",
		}

	case "sql":
		return ClassificationSupport{Properties: true}
	}
	return ClassificationSupport{}
}

// Column is one classified column as it should appear in the catalog.
type Column struct {
	// Name is the DESTINATION column name. A policy binds to what the table
	// calls the column, not to what the source called it.
	Name string
	// Class is pci or pii.
	Class string
	// Mode is vault-token, fpe, or none.
	Mode string
}

// Protected reports whether the value is obscured in the table.
func (c Column) Protected() bool {
	return c.Mode == "vault-token" || c.Mode == "fpe"
}

// Properties renders the classification as catalog table properties.
//
// One property per column plus three summaries. The per-column entries are what
// tooling reads; the summaries are what a person reads, and the unprotected list
// is deliberately one of them — "which sensitive columns are readable here" is
// the question that gets asked, and making somebody reassemble it from
// per-column entries is how it stops being asked.
//
// Deliberately excludes any timestamp. An earlier version stamped the write
// time here, which defeated the whole comparison: the properties differed on
// every run, so every run committed, and "unchanged" could never be reported.
// The timestamp is added by the caller only when something actually changed —
// which also makes it mean the more useful thing, "when did this classification
// last change", rather than "when did a pipeline last run".
func Properties(contractName string, cols []Column) map[string]string {
	out := map[string]string{}
	if len(cols) == 0 {
		return out
	}
	sorted := append([]Column(nil), cols...)
	sort.Slice(sorted, func(i, j int) bool { return sorted[i].Name < sorted[j].Name })

	var all, unprotected []string
	for _, c := range sorted {
		out[ColumnPrefix+c.Name] = c.Class + ":" + c.Mode
		all = append(all, c.Name)
		if !c.Protected() {
			unprotected = append(unprotected, c.Name)
		}
	}
	out[PropertyPrefix+"columns"] = strings.Join(all, ",")
	// Always written, empty when everything is protected. Omitting it would let
	// a previously non-empty value go stale, and a table claiming unprotected
	// columns it no longer has is a worse answer than an explicit "none".
	out[PropertyPrefix+"unprotected"] = strings.Join(unprotected, ",")
	out[PropertyPrefix+"contract"] = contractName
	return out
}

// UpdatedAtKey records when the classification last changed. Written only on a
// change, so it is not part of Properties.
const UpdatedAtKey = PropertyPrefix + "updated-at"

// Changed reports whether the classification differs from what the table holds.
func Changed(current, desired map[string]string) bool {
	for key, value := range desired {
		if current[key] != value {
			return true
		}
	}
	// A column that stopped being classified has to be noticed too, or its
	// property would linger and describe a classification nobody holds.
	for key := range current {
		if !strings.HasPrefix(key, ColumnPrefix) {
			continue
		}
		if current[key] == Declassified {
			continue // already tombstoned
		}
		if _, present := desired[key]; !present {
			return true
		}
	}
	return false
}

// Declassified marks a column the contract used to classify and no longer does.
//
// A tombstone rather than a deletion, for one practical reason and one good
// one. The practical one: iceberg-go v0.6.0 exposes RemoveProperties on the
// metadata builder but not through a transaction, so a property cannot be
// deleted on this path — and writing an empty value instead would leave a key
// that a prefix scan still finds, describing a column with no classification,
// which is worse than either alternative.
//
// The good one: "this was classified PII until someone removed it" is history
// worth keeping. A silent deletion makes a column that was personal data
// yesterday indistinguishable from one that never was.
const Declassified = "declassified"

// Stale returns the namespaced properties the current classification no longer
// covers, marked as declassified.
//
// Without this, dropping a column from the contract leaves the catalog
// asserting a classification nobody holds any more — a label outliving the
// decision that made it.
func Stale(current, desired map[string]string) map[string]string {
	out := map[string]string{}
	for key, value := range current {
		// Per-column entries only. A summary is rewritten in full on every
		// publish, so it is never stale — tombstoning one would put the word
		// "declassified" where a list of column names belongs.
		if !strings.HasPrefix(key, ColumnPrefix) {
			continue
		}
		if value == Declassified {
			continue // already tombstoned; leave it alone
		}
		if _, present := desired[key]; !present {
			out[key] = Declassified
		}
	}
	return out
}

// ParseColumns reads the -classification spec: name=class:mode entries.
func ParseColumns(spec string) ([]Column, error) {
	var out []Column
	for _, entry := range strings.Split(spec, ",") {
		entry = strings.TrimSpace(entry)
		if entry == "" {
			continue
		}
		name, rest, ok := strings.Cut(entry, "=")
		if !ok || name == "" {
			return nil, fmt.Errorf("%q is not name=class:mode", entry)
		}
		class, mode, ok := strings.Cut(rest, ":")
		if !ok || class == "" || mode == "" {
			return nil, fmt.Errorf("%q is not name=class:mode", entry)
		}
		out = append(out, Column{Name: name, Class: class, Mode: mode})
	}
	return out, nil
}
