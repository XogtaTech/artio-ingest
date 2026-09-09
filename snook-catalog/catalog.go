// Package catalog is what the platform knows about an Iceberg catalog: which
// protocol a provider speaks, and what it can be asked to do.
//
// It exists because both engines knew it separately. The loader had a
// provider-to-type function and a capability table; the ETL engine had a map
// of the same providers to the same types, whose comment said it spelled them
// that way "because the loader's catalog profiles spell them that way", and a
// hand-written copy of the rule about Unity Catalog and name mappings —
// discovered once, against a live workspace, and written down twice in two
// repositories with two independently composed explanations.
//
// Two copies of a fact do not stay equal. These two had already drifted in
// both directions before this package existed, and the drift was invisible
// because nothing compared them.
//
// What belongs here is what is true of the catalog: the protocol it serves and
// the restrictions it has. What does not belong here is which providers an
// engine chooses to support — that is a fact about the engine, the two engines
// legitimately differ, and pulling it in would make this package a gate rather
// than a record.
package catalog

import (
	"sort"
	"strings"
)

// Protocol is the catalog type an Iceberg client dispatches on for a provider,
// and whether this package knows the provider at all.
//
// Polaris and Unity both serve the Iceberg REST protocol and open exactly as
// rest; the provider name is kept by the caller because the difference matters
// to what may be asked of them, which is what Of answers. BigLake is its own
// type here: the loader opens it as REST once it has minted Google's token and
// named the warehouse, which is a step rather than a protocol.
func Protocol(provider string) (string, bool) {
	switch normalise(provider) {
	case "rest":
		return "rest", true
	case "polaris", "unity":
		return "rest", true
	case "glue":
		return "glue", true
	case "hive":
		return "hive", true
	case "sql":
		return "sql", true
	case "biglake":
		return "biglake", true
	case "hadoop", "iceberg-hadoop":
		// A warehouse on a filesystem, committing by rename. Named here
		// because a document may say it and an engine has to be able to
		// resolve it; whether an engine offers it is that engine's business.
		return "hadoop", true
	}

	return "", false
}

// Providers lists the providers this package has an opinion about, in a stable
// order. An engine's own supported set is usually a subset.
func Providers() []string {
	p := []string{"biglake", "glue", "hadoop", "hive", "polaris", "rest", "sql", "unity"}
	sort.Strings(p)

	return p
}

func normalise(provider string) string {
	return strings.ToLower(strings.TrimSpace(provider))
}
