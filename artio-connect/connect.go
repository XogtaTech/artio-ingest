// Package connect is the contract a source connector implements, and the
// suite that decides whether it has.
//
// This is an extraction, not an invention. artio-extract has had this shape
// internally since the first file reader — three methods, values as text, a
// parallel present slice — and every decision in it was made for a reason
// that is written down below. What was missing is a *published* version: a
// connector could only be added by editing a switch statement inside the
// extractor, which means every new source is a change to the binary that
// reads every customer's data.
//
// Publishing it is worth doing whether or not anyone outside ever writes one.
// An interface that must be satisfied from outside the package is an
// interface whose assumptions have to be stated, and stating them is what
// found the two conventions below that had never been written anywhere.
package connect

import (
	"context"
	"errors"
	"io"
)

// Version is the contract's version, not the module's.
//
// A connector declares which one it was written against, so a platform that
// has moved on can say so rather than failing somewhere further in. It is
// separate from the module version deliberately: a bug fix here must not
// invalidate connectors that were correct.
const Version = 1

// Source is one readable thing: a file, a table, a topic, a stream.
//
// Three methods, and the smallness is the point — a connector author should
// be able to hold the whole contract in their head, and a platform reading
// somebody else's connector should have a small surface to be suspicious of.
type Source interface {
	// Columns names the fields every row will carry, in order.
	//
	// Called once, before the first Next, and must not change afterwards.
	// A source whose shape varies row to row — a JSONL file with different
	// keys per object — reports the union it will produce and uses the
	// present slice to say which are absent from a given row.
	Columns() []string

	// Next returns one row, or io.EOF when there are no more.
	//
	// values and present are parallel to Columns and must be the same
	// length as it. The caller may retain neither beyond the next call, so
	// a connector may reuse its buffers.
	//
	// Every value is TEXT. Not because text is convenient but because the
	// alternative is worse: a CSV declares no types, and inferring them
	// from a sample makes a column of digits an integer until the day a row
	// arrives with a leading zero and an account number loses it. Typing is
	// the contract's job, from a schema a person agreed to, and it happens
	// downstream of here.
	//
	// present[i] false means the field was ABSENT from this row. That is
	// not the same as values[i] being "": a JSONL object that omits a field
	// and one that sets it empty say different things, and collapsing them
	// destroys the only evidence that a field was never provided. A source
	// with no concept of absence — a CSV, where every row has every column
	// — reports present[i] true throughout.
	Next() (values []string, present []bool, err error)

	// Close releases what the source holds. It must be safe to call after
	// Next has returned io.EOF, and safe to call twice: the platform closes
	// on the error path as well as the happy one, and those overlap.
	Close() error
}

// Opener builds a Source from the configuration a contract gave it.
//
// The context bounds opening, which for a network source is where most of
// the waiting is. A connector that ignores it makes a run uncancellable, and
// the suite checks that it does not.
type Opener func(ctx context.Context, cfg Config) (Source, error)

// Config is what a contract says about one source.
//
// Deliberately not a struct of named fields: the platform cannot know what a
// third-party connector needs, and a connector should not need a change here
// to accept a new option. What the platform does guarantee is that no value
// in Options is a credential — those arrive as references the platform
// resolves, so a connector never holds one and never logs one.
type Config struct {
	// Kind selects the connector, and matches its registered name.
	Kind string

	// Location is the source's address in whatever terms the connector
	// uses: a path, a URI, a table name.
	Location string

	// Options are the connector's own settings, from the contract.
	// Values are never credentials; see Credential.
	Options map[string]string

	// Credential is resolved by the platform from a reference the contract
	// named — vault:, env:, file: and so on — and handed over already
	// unwrapped. A connector must not log it, must not put it in an error,
	// and must not retain it past Close.
	//
	// It is a func rather than a string so that a connector which does not
	// need one never causes it to be resolved, and so that the platform can
	// decline to supply it to a connector that should not have it.
	Credential func() (string, error)
}

// ErrNoCredential is what Credential returns when the platform has none to
// give. A connector that needs one should say which reference the contract
// should carry, rather than failing later with a driver error.
var ErrNoCredential = errors.New("connect: no credential was supplied")

// EOF is io.EOF, re-exported so a connector need not import io for the one
// value the contract requires it to return.
var EOF = io.EOF
