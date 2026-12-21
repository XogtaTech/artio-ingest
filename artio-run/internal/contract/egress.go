package contract

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"

	"github.com/xogtatech/artio-ingest/artio-run/internal/localfs"
)

// The egress policy: what a destination may receive.
//
// Classification and protection are separate questions (see ModeNone), and a
// contract that declares a name as pii and carries it in the clear is valid.
// Valid is not the same as allowed to leave. A lake on the same site as the
// source is one thing; an object store in somebody else's cloud is another,
// and the claim the platform makes about the second is that only tokens and
// ciphertext reach it. That claim cannot rest on every author choosing well,
// so it is a policy of the destination, checked before the extract starts:
//
//	protected  every classified column leaves protected. A column declared
//	           mode none, or encrypt with on_unavailable: skip (which writes
//	           the value in the clear when the key vault is down), is refused
//	           by name, and the run never reads a row.
//	permitted  classified columns may be carried in the clear, as the
//	           contract says. For a lake that is on site.
//
// Three places can state it, because three different people know the answer,
// and they do not speak for the same thing:
//
//	the contract (destination.egress) and the run (-egress, or ARTIO_EGRESS)
//	           speak for the whole run: every place it writes.
//	the catalogs file entry for a lake ("egress")
//	           speaks for that lake only: the environment's own description of
//	           where that one catalog's storage is. It says nothing about a
//	           mirror, a further catalog or a transfer bucket the same run
//	           also writes to.
//
// Each place a run writes is resolved on its own. Protected stated for it
// wins (by the contract, the run or its own entry); then permitted stated for
// it; and with nothing stated, a destination that is a local filesystem path
// is permitted and anything else (an object store, a catalog that chooses its
// own storage, a mirror in another cloud, a transfer bucket) is protected. An
// on-site object store is indistinguishable from a cloud bucket by its URL,
// so it is protected until someone says otherwise, explicitly.
//
// Every destination receives the same columns, so the run is held to the
// strictest of them: one protected destination makes the run protected, and
// protected from any of the three places wins. A permitted contract cannot
// loosen a lake pinned protected, a run cannot loosen a contract that asked
// for it, and an on-site lake's permitted entry cannot loosen the cloud
// mirror written beside it. The run manifest records each destination, its
// policy and who stated it.

// EgressPolicy is what a destination may receive.
type EgressPolicy string

const (
	// EgressProtected admits only columns that leave protected.
	EgressProtected EgressPolicy = "protected"
	// EgressPermitted admits classified columns carried in the clear.
	EgressPermitted EgressPolicy = "permitted"
)

// EgressEnv names the run's egress policy when no -egress is given.
const EgressEnv = "ARTIO_EGRESS"

var (
	egressMu  sync.Mutex
	egressRun string
	egressSet bool
)

// SetEgress states the run's egress policy for every contract validated after
// it, in place of ARTIO_EGRESS. The -egress flag calls it; empty states none.
func SetEgress(policy string) {
	egressMu.Lock()
	defer egressMu.Unlock()
	egressRun, egressSet = strings.TrimSpace(policy), true
}

func runEgress() (string, string) {
	egressMu.Lock()
	defer egressMu.Unlock()
	if egressSet {
		return egressRun, "the run's -egress"
	}
	return strings.TrimSpace(os.Getenv(EgressEnv)), EgressEnv
}

// EgressDecision is the policy a run is held to and where it came from, and
// the same for each place the run writes.
type EgressDecision struct {
	Policy       EgressPolicy        `json:"policy"`
	Source       string              `json:"source"`
	Destinations []EgressDestination `json:"destinations,omitempty"`
}

// EgressDestination is one place a run writes and the policy it is held to.
type EgressDestination struct {
	// Destination says what it is: the primary catalog, a further catalog,
	// a mirror, the landed prefix an environment set, the transfer bucket.
	Destination string `json:"destination"`
	// Location is where the files go, or @table for a catalog that keeps
	// its table's storage itself.
	Location string       `json:"location,omitempty"`
	Policy   EgressPolicy `json:"policy"`
	Source   string       `json:"source"`
}

type egressStatement struct {
	value  string
	source string
}

func (s egressStatement) policy() EgressPolicy {
	return EgressPolicy(strings.TrimSpace(s.value))
}

func (s egressStatement) check() error {
	switch s.policy() {
	case "", EgressProtected, EgressPermitted:
		return nil
	}
	return fmt.Errorf("%s %q invalid (protected|permitted)", s.source, s.value)
}

// egressTarget is one place a run writes, before it is resolved.
type egressTarget struct {
	name, location string
	// own is what this destination's catalogs-file entry states, if it has
	// one: the only statement scoped to a single destination.
	own *egressStatement
	// offSite names why the destination is not a local path, or "" when it is.
	offSite string
}

// Egress resolves the policy this contract's destinations are held to.
func (c *Contract) Egress() (EgressDecision, error) {
	v, src := runEgress()
	whole := []egressStatement{
		{string(c.Destination.Egress), "destination.egress"},
		{v, src},
	}
	for _, s := range whole {
		if err := s.check(); err != nil {
			return EgressDecision{}, err
		}
	}
	targets := c.egressTargets()
	for _, t := range targets {
		if t.own != nil {
			if err := t.own.check(); err != nil {
				return EgressDecision{}, err
			}
		}
	}

	// The whole run's statements first, then the destination's own: protected
	// from either, then permitted from either, then the default.
	stated := func(t egressTarget, p EgressPolicy) *egressStatement {
		for i := range whole {
			if whole[i].policy() == p {
				return &whole[i]
			}
		}
		if t.own != nil && t.own.policy() == p {
			return t.own
		}
		return nil
	}
	out := EgressDecision{Destinations: make([]EgressDestination, 0, len(targets))}
	for _, t := range targets {
		d := EgressDestination{Destination: t.name, Location: t.location}
		if s := stated(t, EgressProtected); s != nil {
			d.Policy, d.Source = EgressProtected, s.source
		} else if s := stated(t, EgressPermitted); s != nil {
			d.Policy, d.Source = EgressPermitted, s.source
		} else if t.offSite != "" {
			d.Policy, d.Source = EgressProtected, "the default, as "+t.offSite+" is not a local path"
		} else {
			d.Policy, d.Source = EgressPermitted, "the default, as "+t.location+" is a local path"
		}
		out.Destinations = append(out.Destinations, d)
	}

	// The run is held to its strictest destination. A protected someone
	// stated is named before a protected that is only the default, so the
	// refusal says who decided.
	var protected *EgressDestination
	for i, d := range out.Destinations {
		if d.Policy != EgressProtected {
			continue
		}
		explicit := !strings.HasPrefix(d.Source, "the default")
		if protected == nil || explicit && strings.HasPrefix(protected.Source, "the default") {
			protected = &out.Destinations[i]
		}
	}
	if protected != nil {
		out.Policy, out.Source = EgressProtected, protected.Source
		return out, nil
	}
	out.Policy = EgressPermitted
	for _, w := range whole {
		if w.policy() == EgressPermitted {
			out.Source = w.source // stated for the whole run, so it covers each
			return out, nil
		}
	}
	var sources []string
	defaults := 0
	for _, d := range out.Destinations {
		switch {
		case strings.HasPrefix(d.Source, "the default"):
			defaults++
		case !slices.Contains(sources, d.Source):
			sources = append(sources, d.Source)
		}
	}
	switch {
	case len(sources) == 0:
		out.Source = "the default, as every location written is a local path"
	case defaults > 0:
		out.Source = strings.Join(sources, "; ") + "; the default for the local paths"
	default:
		out.Source = strings.Join(sources, "; ")
	}
	return out, nil
}

// CheckEgress refuses a contract whose destination policy does not admit a
// column it would write in the clear. It names columns and the policy, and
// nothing else: no value has been read when it runs, and none could appear.
func (c *Contract) CheckEgress() error {
	d, err := c.Egress()
	if err != nil {
		return err
	}
	if d.Policy != EgressProtected || c.Tokenization == nil {
		return nil
	}
	var refused []string
	for _, col := range c.Tokenization.Columns {
		if why := clearOnEgress(col); why != "" {
			refused = append(refused, fmt.Sprintf("%q (%s, %s)", col.Name, col.Class, why))
		}
	}
	if len(refused) == 0 {
		return nil
	}
	return fmt.Errorf(
		"egress policy %s (from %s) refuses %s: under it every classified column "+
			"leaves protected, and %s would write the value in the clear. Protect "+
			"the column (vault-token, fpe, pseudonymize, mask or encrypt), or, for a "+
			"lake on this site, state egress permitted on that lake's catalogs-file "+
			"entry (which covers that lake only), or for the whole run on the contract "+
			"(destination.egress) or the run (-egress, %s) — which holds only where "+
			"nothing states protected",
		d.Policy, d.Source, strings.Join(refused, ", "), pluralThis(len(refused)), EgressEnv)
}

func pluralThis(n int) string {
	if n == 1 {
		return "this column"
	}
	return "these columns"
}

// clearOnEgress says why a classified column could reach the destination
// unprotected, or "" when it cannot.
func clearOnEgress(col TokenColumn) string {
	switch {
	case col.Mode == ModeNone:
		if col.AcknowledgedBy != "" {
			return "mode none, acknowledged"
		}
		return "mode none"
	case col.Mode == ModeEncrypt && col.OnUnavailable == "skip":
		return "encrypt with on_unavailable: skip"
	}
	return ""
}

// egressTargets is every place this run writes classified columns to.
//
// The table's own storage counts: the loader writes metadata there, and an
// Iceberg manifest carries column bounds, which are values. A catalog is local
// only when the contract can see that it is: the path provider over a local
// directory, or a catalogs-file entry whose warehouse is one.
//
// A catalogs-file entry's statement belongs to its own catalog and the files
// it lands, and to nothing else: a further catalog has its own entry, and a
// mirror, a landed prefix an environment moved, or a transfer bucket has none.
func (c *Contract) egressTargets() []egressTarget {
	d := c.Destination
	var out []egressTarget
	entryOf := func(cat Catalog, name string) *egressStatement {
		if cat.entry == nil {
			return nil
		}
		return &egressStatement{cat.entry.Egress,
			fmt.Sprintf("catalog %q in the catalogs file", name)}
	}

	primary := egressTarget{name: "catalog " + catalogLabel(d.Catalog), own: entryOf(d.Catalog, d.Catalog.Name)}
	landed := strings.TrimSpace(d.LandedPrefix)
	moved := d.Catalog.entry != nil && landed != "" && landed != d.Catalog.landed
	primary.location = landed
	if moved || landed == "" {
		primary.location = catalogStorage(d.Catalog)
	}
	switch {
	case !localCatalog(d.Catalog):
		primary.offSite = "the storage behind catalog " + catalogLabel(d.Catalog)
	case !moved && landed != "" && !LocalPath(landed):
		primary.offSite = "destination.landed_prefix " + landed
	}
	out = append(out, primary)
	if moved {
		t := egressTarget{name: "destination.landed_prefix, set by environment " + c.Environment, location: landed}
		if !LocalPath(landed) {
			t.offSite = "destination.landed_prefix " + landed
		}
		out = append(out, t)
	}

	claimed := map[string]bool{}
	for _, a := range d.CatalogsAlso {
		t := egressTarget{name: "catalog " + a.Name + " (also)", own: entryOf(a.Catalog, a.Name)}
		mirror := strings.TrimSuffix(strings.TrimSpace(a.Mirror), "/")
		t.location = mirror
		switch {
		case TableRelativeMirror(mirror):
			t.location = TablePrefix
			t.offSite = "the table storage catalog " + a.Name + " keeps for itself"
		case !localCatalog(a.Catalog):
			t.offSite = "the storage behind catalog " + a.Name
		case !LocalPath(mirror):
			t.offSite = "destination.mirrors " + mirror
		}
		if !TableRelativeMirror(mirror) {
			claimed[mirror] = true
		}
		out = append(out, t)
	}
	for _, m := range d.Mirrors {
		m = strings.TrimSuffix(strings.TrimSpace(m), "/")
		if claimed[m] {
			continue
		}
		t := egressTarget{name: "mirror", location: m}
		if !LocalPath(m) {
			t.offSite = "destination.mirrors " + m
		}
		out = append(out, t)
	}

	if tr := c.Transfer; tr != nil {
		if f := c.Flow(); f == FlowExtractTransferIngest || f == FlowTransferIngest {
			loc := fmt.Sprintf("%s://%s/%s", strings.TrimSpace(tr.Provider), strings.TrimSpace(tr.Bucket),
				strings.TrimPrefix(strings.TrimSpace(tr.DestPath), "/"))
			out = append(out, egressTarget{name: "transfer bucket", location: loc,
				offSite: "the transfer bucket " + loc})
		}
	}
	// A local path is local only on a local disk: one that is, or is under,
	// a mount of a network or FUSE filesystem (NFS, SMB/CIFS, 9p, an S3
	// FUSE mount), reached through a symlink or not, writes to another
	// system. Inspected where the path exists.
	for i := range out {
		if out[i].offSite != "" || !LocalPath(out[i].location) {
			continue
		}
		if fs, ok := filesystemOf(out[i].location); ok && !fs.Local {
			out[i].offSite = fmt.Sprintf("%s, on %s, not a local disk", out[i].location, fs.Name)
		}
	}
	return out
}

// fsOfPath is the filesystem a directory is on; a test replaces it.
var fsOfPath = localfs.OfPath

// filesystemOf is the filesystem of a local location that exists, or of its
// nearest existing parent (a landed prefix is created by the run); ok is
// false when nothing on the way exists.
func filesystemOf(loc string) (localfs.FS, bool) {
	p := strings.TrimSpace(loc)
	if strings.HasPrefix(strings.ToLower(p), "file://") {
		p = p[len("file://"):]
		if strings.HasPrefix(strings.ToLower(p), "localhost/") {
			p = p[len("localhost"):]
		}
	}
	p = filepath.Clean(filepath.FromSlash(p))
	for {
		if _, err := os.Stat(p); err == nil {
			fs, err := fsOfPath(p)
			if err != nil {
				return localfs.FS{Name: "a filesystem that could not be read (" + err.Error() + ")"}, true
			}
			return fs, true
		}
		parent := filepath.Dir(p)
		if parent == p {
			return localfs.FS{}, false
		}
		p = parent
	}
}

// catalogStorage is where a catalog keeps its tables, as far as the contract
// can see: its entry's warehouse, or its URI.
func catalogStorage(c Catalog) string {
	if c.entry != nil && strings.TrimSpace(c.entry.Warehouse) != "" {
		return strings.TrimSpace(c.entry.Warehouse)
	}
	return strings.TrimSpace(c.URI)
}

func localCatalog(c Catalog) bool {
	if c.entry != nil {
		return LocalPath(c.entry.Warehouse)
	}
	return catalogProvider(c) == "path" && LocalPath(c.URI)
}

func catalogLabel(c Catalog) string {
	if c.Name != "" {
		return c.Name
	}
	return strings.TrimSpace(c.URI)
}

// LocalPath reports whether a location is a filesystem path on this machine:
// file://, or a path with no scheme. Every other scheme is a store something
// else operates, wherever it happens to run.
//
// A UNC path (\\server\share, //server/share, \\?\UNC\...) names a share on
// another machine on every OS, so it is never local, nor is any path that
// starts with two separators; and file://host/... (a host other than
// localhost) is another machine too. A local path is a POSIX one (/srv/lake),
// a drive path (C:\lake), file:///srv/lake or file://C:/lake.
func LocalPath(loc string) bool {
	l := strings.TrimSpace(loc)
	if l == "" || TableRelativeMirror(l) {
		return false
	}
	if strings.HasPrefix(strings.ToLower(l), "file://") {
		rest := l[len("file://"):]
		if strings.HasPrefix(strings.ToLower(rest), "localhost/") {
			rest = rest[len("localhost"):]
		}
		if !strings.HasPrefix(rest, "/") && !drivePath(rest) {
			return false // file://host/...: a file on another machine
		}
		return !uncPath(rest)
	}
	return !strings.Contains(l, "://") && !uncPath(l)
}

// uncPath reports whether p starts with two path separators, either way
// round: \\server\share, //server/share, \\?\UNC\server\share, \\.\pipe.
func uncPath(p string) bool {
	sep := func(b byte) bool { return b == '/' || b == '\\' }
	return len(p) >= 2 && sep(p[0]) && sep(p[1])
}

// drivePath reports whether p starts with a drive letter and a colon (C:).
func drivePath(p string) bool {
	return len(p) >= 2 && p[1] == ':' && (p[0]|0x20 >= 'a' && p[0]|0x20 <= 'z')
}
