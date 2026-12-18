package contract

import (
	"fmt"
	"os"
	"strings"
	"sync"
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
// Three places can state it, because three different people know the answer:
// the contract (destination.egress), the catalogs file entry for the lake
// ("egress", the environment's own description of where that lake is), and
// the run (-egress, or ARTIO_EGRESS). Protected from any of them wins: a
// permitted contract cannot loosen a lake pinned protected, and a run cannot
// loosen a contract that asked for it.
//
// With nothing stated, the destination decides. A run whose every write
// location is a local filesystem path is permitted; anything else (an object
// store, a catalog that chooses its own storage, a mirror in another cloud) is
// protected. An on-site object store is indistinguishable from a cloud bucket
// by its URL, so it is protected until someone says otherwise, explicitly.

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

// EgressDecision is the policy a run is held to and where it came from.
type EgressDecision struct {
	Policy EgressPolicy `json:"policy"`
	Source string       `json:"source"`
}

type egressStatement struct {
	value  string
	source string
}

// Egress resolves the policy this contract's destination is held to.
func (c *Contract) Egress() (EgressDecision, error) {
	stated := []egressStatement{{string(c.Destination.Egress), "destination.egress"}}
	if e := c.Destination.Catalog.entry; e != nil {
		stated = append(stated, egressStatement{e.Egress,
			fmt.Sprintf("catalog %q in the catalogs file", c.Destination.Catalog.Name)})
	}
	for _, a := range c.Destination.CatalogsAlso {
		if a.Catalog.entry != nil {
			stated = append(stated, egressStatement{a.Catalog.entry.Egress,
				fmt.Sprintf("catalog %q in the catalogs file", a.Name)})
		}
	}
	v, src := runEgress()
	stated = append(stated, egressStatement{v, src})

	var permitted *egressStatement
	for i, s := range stated {
		switch EgressPolicy(strings.TrimSpace(s.value)) {
		case "":
		case EgressProtected:
			return EgressDecision{EgressProtected, s.source}, nil
		case EgressPermitted:
			if permitted == nil {
				permitted = &stated[i]
			}
		default:
			return EgressDecision{}, fmt.Errorf("%s %q invalid (protected|permitted)", s.source, s.value)
		}
	}
	if permitted != nil {
		return EgressDecision{EgressPermitted, permitted.source}, nil
	}
	if where := c.firstOffSiteLocation(); where != "" {
		return EgressDecision{EgressProtected, "the default, as " + where + " is not a local path"}, nil
	}
	return EgressDecision{EgressPermitted, "the default, as every location written is a local path"}, nil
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
			"lake on this site, state egress permitted on the contract "+
			"(destination.egress), the lake's catalogs-file entry or the run "+
			"(-egress, %s) — which holds only where nothing states protected",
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

// firstOffSiteLocation names the first place this run writes that is not a
// local filesystem path, or "" when every one is.
//
// The table's own storage counts: the loader writes metadata there, and an
// Iceberg manifest carries column bounds, which are values. A catalog is local
// only when the contract can see that it is: the path provider over a local
// directory, or a catalogs-file entry whose warehouse is one.
func (c *Contract) firstOffSiteLocation() string {
	d := c.Destination
	if !localCatalog(d.Catalog) {
		return "the storage behind catalog " + catalogLabel(d.Catalog)
	}
	if l := strings.TrimSpace(d.LandedPrefix); l != "" && !LocalPath(l) {
		return "destination.landed_prefix " + l
	}
	for _, m := range d.Mirrors {
		if !LocalPath(m) {
			return "destination.mirrors " + strings.TrimSpace(m)
		}
	}
	for _, a := range d.CatalogsAlso {
		if TableRelativeMirror(a.Mirror) {
			return "the table storage catalog " + a.Name + " keeps for itself"
		}
		if !localCatalog(a.Catalog) {
			return "the storage behind catalog " + a.Name
		}
	}
	return ""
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
func LocalPath(loc string) bool {
	l := strings.TrimSpace(loc)
	if l == "" || TableRelativeMirror(l) {
		return false
	}
	if strings.HasPrefix(strings.ToLower(l), "file://") {
		return true
	}
	return !strings.Contains(l, "://")
}
