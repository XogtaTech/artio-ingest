package catalogprofile

import "github.com/xogtatech/artio-ingest/artio-catalog"

// The capability vocabulary lives in artio-catalog, because the ETL engine
// needs the same answers and had been keeping its own copy of one of them.
// Re-exported here so this package remains the one place the loader asks
// about a catalog, whether the answer is a shared fact or a loader policy.
type (
	Capability = catalog.Capability
	Support    = catalog.Support
	Basis      = catalog.Basis
)

const (
	MultipleSnapshotsPerCommit = catalog.MultipleSnapshotsPerCommit
	AcceptsNameMapping         = catalog.AcceptsNameMapping

	ByDefault    = catalog.ByDefault
	ByExperiment = catalog.ByExperiment
)

func Of(provider string, c Capability) Support { return catalog.Of(provider, c) }
func Capabilities() []Capability               { return catalog.Capabilities() }
func Providers() []string                      { return catalog.Providers() }
func Restricted(c Capability) []string         { return catalog.Restricted(c) }
