package connect

import (
	"context"
	"fmt"
	"sort"
	"sync"
)

// A Registration is what a connector tells the platform about itself.
type Registration struct {
	// Kind is the name a contract uses to ask for this connector. Lowercase,
	// no spaces; it appears in contracts people read and diff.
	Kind string

	// Contract is the Version this connector was written against. A
	// connector that does not set it is refused rather than assumed
	// current: the whole purpose of the field is to catch the connector
	// nobody revisited.
	Contract int

	// Open builds a Source.
	Open Opener

	// Describe is one line for an operator choosing a source. It is shown
	// in the authoring UI beside the kind.
	Describe string

	// Tables and Keys are optional, and only for authoring: what the source
	// holds, so a person onboarding it picks tables from a list instead of
	// typing SAPABAP1.BSEG into a box and learning whether it was right when
	// the run fails, and which columns identify a row, so the load can merge
	// on them. A connector that cannot answer leaves them nil; reading is
	// unaffected, and the platform asks for a table by name instead.
	Tables func(ctx context.Context, cfg Config) ([]Table, error)
	Keys   func(ctx context.Context, cfg Config, schema string) ([]TableKeys, error)
}

// A Table is one readable object a source holds.
type Table struct {
	Schema string // empty where the source has no schemas
	Name   string
	Kind   string // "table" or "view"
}

// TableKeys is what identifies a row of one table, as the source declares it.
type TableKeys struct {
	Schema     string
	Name       string
	PrimaryKey []string // in key order; empty when there is none
	NotNull    []string
}

var (
	mu         sync.RWMutex
	registered = map[string]Registration{}
)

// Register makes a connector available by kind.
//
// Panics on a duplicate or a malformed registration, and does so at init
// time on purpose: a platform that silently ignored a bad connector would
// start, run, and refuse contracts naming it with a message about an unknown
// kind — which sends whoever wrote it looking at their contract rather than
// at their connector.
func Register(r Registration) {
	if r.Kind == "" {
		panic("connect: a connector registered with no kind")
	}
	if r.Open == nil {
		panic("connect: connector " + r.Kind + " registered with no Open")
	}
	if r.Contract == 0 {
		panic("connect: connector " + r.Kind + " does not declare which " +
			"contract version it was written against; set Contract: connect.Version")
	}
	if r.Contract > Version {
		panic(fmt.Sprintf("connect: connector %s wants contract v%d and this "+
			"platform speaks v%d", r.Kind, r.Contract, Version))
	}
	mu.Lock()
	defer mu.Unlock()
	if _, dup := registered[r.Kind]; dup {
		panic("connect: two connectors registered as " + r.Kind)
	}
	registered[r.Kind] = r
}

// Lookup finds a connector by kind.
func Lookup(kind string) (Registration, error) {
	mu.RLock()
	defer mu.RUnlock()
	r, ok := registered[kind]
	if !ok {
		return Registration{}, fmt.Errorf(
			"connect: no connector for %q; this build has %v", kind, kindsLocked())
	}

	return r, nil
}

// Kinds lists what this build can read, for an error message or a UI.
func Kinds() []string {
	mu.RLock()
	defer mu.RUnlock()

	return kindsLocked()
}

func kindsLocked() []string {
	out := make([]string, 0, len(registered))
	for k := range registered {
		out = append(out, k)
	}
	sort.Strings(out)

	return out
}
