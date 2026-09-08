package catalogprofile

import (
	"sort"
	"strings"
)

// What a catalog can be asked to do, and how we know.
//
// Some of what the platform needs to know about a catalog, the catalog will
// tell it. A table's format version is in its metadata; whether it holds
// delete files follows from that; an Iceberg REST catalog lists its own
// endpoints at /v1/config, which is how a read-only catalog is refused before
// a run rather than during one. Those answers are asked for at the time they
// are needed and are always current.
//
// The rest is folklore. Unity Catalog refuses an update that adds more than
// one snapshot; Unity Catalog refuses a commit carrying the default name
// mapping. Neither is in the Iceberg specification, neither is reported by
// /v1/config, and both were found the way such things are found — a commit
// failed against a live workspace and somebody read the error. Written into
// the code as a comparison against the provider's name, that knowledge has no
// date on it, no way to be rechecked, and no way to be wrong out loud: the day
// Databricks lifts the restriction, the platform goes on splitting commits
// into two snapshots for a catalog that would have taken one, and nothing
// says so.
//
// So each of these carries what it is, whether we believe it, how the belief
// was arrived at, and — when it came from an experiment — the day the
// experiment was run. The probes in the ice package re-run those experiments
// against any catalog that is reachable, so the table can be checked rather
// than trusted.
type Capability string

const (
	// MultipleSnapshotsPerCommit: may one update add more than one snapshot?
	// A partition replacement is a removal and an addition, and doing them in
	// one commit is what keeps a reader from seeing the table between them.
	MultipleSnapshotsPerCommit Capability = "multiple-snapshots-per-commit"

	// AcceptsNameMapping: will a commit carrying schema.name-mapping.default
	// be accepted? iceberg-go writes that property whenever a table has none,
	// so a catalog that refuses it cannot be appended to at all while the
	// write is unconditional.
	AcceptsNameMapping Capability = "accepts-name-mapping"
)

// Capabilities lists every capability this table has an opinion about, in a
// stable order, so a conformance run covers all of them without being told
// what they are.
func Capabilities() []Capability {
	return []Capability{MultipleSnapshotsPerCommit, AcceptsNameMapping}
}

// Basis is how a claim was arrived at, which is what a reader needs to decide
// whether to trust it.
type Basis string

const (
	// ByDefault: nothing about this provider says otherwise, and the Iceberg
	// specification permits it. The weakest claim here — it means only that
	// no one has been surprised yet.
	ByDefault Basis = "default"

	// ByExperiment: someone ran it against the live provider and recorded
	// what happened. Checked carries the date.
	ByExperiment Basis = "experiment"
)

// Support is one provider's answer for one capability.
type Support struct {
	// Available is what the platform believes and behaves as though.
	Available bool
	Basis     Basis
	// Checked is the day a ByExperiment claim was last confirmed against the
	// live provider, as YYYY-MM-DD. Empty for anything else, and a date going
	// stale is the point: a claim nobody has rechecked in a year is a claim
	// about last year's provider.
	Checked string
	// Why is the reason in one sentence, for whoever is deciding whether this
	// is still true.
	Why string
}

// Of reports what the named provider can be asked to do.
//
// Unknown providers get the permissive answer, deliberately: a capability
// table is a record of restrictions that have actually been met, and refusing
// a catalog nobody has tried yet would make this table a gate rather than a
// record. The run fails on the catalog's own error, which names the real
// problem, instead of on a guess made here.
func Of(provider string, c Capability) Support {
	p := strings.ToLower(strings.TrimSpace(provider))
	switch c {
	case MultipleSnapshotsPerCommit:
		if p == "unity" {
			return Support{
				Available: false,
				Basis:     ByExperiment,
				Checked:   "2026-09-07",
				Why: "Unity answers CommitFailedException \"Adding multiple snapshots in a " +
					"single update is not supported\" and rejects the whole commit. Not in the " +
					"Iceberg REST spec and not reported by /v1/config, which was asked directly " +
					"on this date: its defaults are snapshot-loading-mode and rest-page-size, " +
					"its overrides the catalog prefix, and its endpoints list names routes " +
					"rather than per-route restrictions.",
			}
		}
		return Support{
			Available: true,
			Basis:     ByDefault,
			Why: "Glue, BigLake, Polaris and the reference REST server all apply an overwrite " +
				"and an append together, which is how a partition replacement stays one change.",
		}

	case AcceptsNameMapping:
		if p == "unity" {
			return Support{
				Available: false,
				Basis:     ByExperiment,
				Checked:   "2026-09-07",
				Why: "Unity refuses any request carrying schema.name-mapping.default, on " +
					"creation and on commit alike. Nothing is lost by omitting it there: the " +
					"mapping exists to name the columns of files that carry no Iceberg field " +
					"ids, and Unity requires the files to carry them anyway.",
			}
		}
		return Support{
			Available: true,
			Basis:     ByDefault,
			Why:       "The property is ordinary table metadata and every other catalog stores it.",
		}
	}
	return Support{Available: true, Basis: ByDefault, Why: "no capability by this name"}
}

// Providers lists the providers this package has opinions about, in a stable
// order. A conformance run uses it to say which it could not reach.
func Providers() []string {
	p := []string{"rest", "polaris", "unity", "glue", "biglake", "hive", "sql"}
	sort.Strings(p)

	return p
}

// Restricted names the providers that answer no to a capability. It is what
// documentation and error messages should read from, so a restriction is
// listed in one place and cannot be described in two ways.
func Restricted(c Capability) []string {
	var out []string
	for _, p := range Providers() {
		if !Of(p, c).Available {
			out = append(out, p)
		}
	}

	return out
}
