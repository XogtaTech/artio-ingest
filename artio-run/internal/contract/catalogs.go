package contract

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"

	"gopkg.in/yaml.v3"
)

// A contract names its catalog; where that catalog is, is the environment's.
//
// To a load, Glue, BigLake, Unity Catalog and a REST catalog on a laptop are
// the same thing: an Iceberg catalog endpoint and the storage its files land
// in. Writing that endpoint into the contract made every contract describe
// one deployment, so moving a pipeline from a laptop to a cloud, or from one
// cloud to three, meant editing and re-reviewing a document whose meaning had
// not changed. A contract may instead say
//
//	destination:
//	  catalog: bank-lake
//	  table: raw.customer_profile
//
// and the run looks bank-lake up in a catalogs file: the same file, in the
// same format, artio-etl reads with --catalogs-file, so one file per
// environment describes the lake to both engines. The file is given with
// -catalogs-file or ARTIO_CATALOGS_FILE.
//
// The inline form (provider, uri, props_ref beside landed_prefix, mirrors and
// catalogs_also) still loads unchanged.

// CatalogsFileEnv names the catalogs file when no -catalogs-file is given.
const CatalogsFileEnv = "ARTIO_CATALOGS_FILE"

// CatalogEntry is one catalog in a catalogs file. Kind, Warehouse, Access,
// Properties and PropertiesRef are artio-etl's fields, read the same way;
// Landing and Also are what a load needs beyond a query, and artio-etl
// ignores them.
type CatalogEntry struct {
	Kind          string            `json:"kind"`
	Warehouse     string            `json:"warehouse"`
	Access        string            `json:"access,omitempty"`
	Properties    map[string]string `json:"properties,omitempty"`
	PropertiesRef map[string]string `json:"propertiesRef,omitempty"`

	// Landing is the storage prefix a load writes its files under, one
	// directory per table beneath it; "@table" when the catalog decides where
	// a table's files go (a Unity Catalog managed table). Empty means
	// <warehouse>/landed when the warehouse is a storage location.
	Landing string `json:"landing,omitempty"`

	// Also names further catalogs in the same file that every load into this
	// one is committed into as well, over a copy of the same files: one load,
	// several lakes. How many lakes there are is the environment's to say.
	Also []string `json:"also,omitempty"`

	// Egress is what this lake may receive, protected or permitted, stated
	// by the environment that knows where the lake is. An on-site object
	// store says permitted here; a lake left silent is protected unless its
	// warehouse is a local path. It covers this lake only, not the further
	// catalogs or mirrors a load into it also writes. See egress.go.
	Egress string `json:"egress,omitempty"`
}

var (
	catalogsMu   sync.Mutex
	catalogsPath string
)

// SetCatalogsFile names the catalogs file for every contract loaded after it,
// in place of ARTIO_CATALOGS_FILE. The -catalogs-file flag calls it.
func SetCatalogsFile(path string) {
	catalogsMu.Lock()
	defer catalogsMu.Unlock()
	catalogsPath = path
}

func catalogsFile() string {
	catalogsMu.Lock()
	defer catalogsMu.Unlock()
	if catalogsPath != "" {
		return catalogsPath
	}
	return os.Getenv(CatalogsFileEnv)
}

// LoadCatalogs reads a catalogs file.
func LoadCatalogs(path string) (map[string]CatalogEntry, error) {
	b, err := os.ReadFile(path) // #nosec G304 -- path is -catalogs-file or $ARTIO_CATALOGS_FILE (catalogsFile), the operator's catalogs file shared with artio-etl; parsed only
	if err != nil {
		return nil, fmt.Errorf("catalogs file: %w", err)
	}
	out, err := decodeCatalogs(b)
	if err != nil {
		return nil, fmt.Errorf("catalogs file %s: %w", path, err)
	}
	return out, nil
}

// The catalogs file is read strictly, as artio-etl reads it: a key an entry
// does not have is refused and named, never dropped. The accepted keys and
// values are docs/CONFIG-FILES.md's, kept as data in docs/config-keys.json
// (TestCatalogKeysMatchDocs).

// catalogEntryKeys are a catalogs-file entry's keys.
var catalogEntryKeys = []string{"kind", "warehouse", "access", "properties", "propertiesRef", "landing", "also", "egress"}

// RestTLSSkipVerify is the REST catalog property that turns off checking the
// catalog's certificate. It is the catalog owner's to set; artio-run honours
// it and says so (CatalogTLS).
const RestTLSSkipVerify = "rest.tls.skip-verify"

func decodeCatalogs(b []byte) (map[string]CatalogEntry, error) {
	var entries map[string]json.RawMessage
	if err := json.Unmarshal(b, &entries); err != nil {
		return nil, err
	}
	out := make(map[string]CatalogEntry, len(entries))
	for _, name := range slices.Sorted(maps.Keys(entries)) {
		raw := entries[name]
		where := fmt.Sprintf("catalogs entry %q", name)
		var keys map[string]json.RawMessage
		if err := json.Unmarshal(raw, &keys); err != nil || keys == nil {
			return nil, fmt.Errorf("%s is not an object", where)
		}
		for _, k := range slices.Sorted(maps.Keys(keys)) {
			if !slices.Contains(catalogEntryKeys, k) {
				return nil, fmt.Errorf("%s: unknown key %q (accepted: %s)", where, k, strings.Join(catalogEntryKeys, ", "))
			}
		}
		var e CatalogEntry
		dec := json.NewDecoder(bytes.NewReader(raw))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&e); err != nil {
			return nil, fmt.Errorf("%s: %w", where, err)
		}
		switch e.Access {
		case "", "read", "readwrite":
		default:
			return nil, fmt.Errorf("%s: access %q (read|readwrite)", where, e.Access)
		}
		switch e.Egress {
		case "", string(EgressProtected), string(EgressPermitted):
		default:
			return nil, fmt.Errorf("%s: egress %q (protected|permitted)", where, e.Egress)
		}
		if _, err := skipVerify(e.Properties); err != nil {
			return nil, fmt.Errorf("%s: %w", where, err)
		}
		if _, byRef := e.PropertiesRef[RestTLSSkipVerify]; byRef {
			return nil, fmt.Errorf("%s: %s is a setting, not a secret: give it in properties, where a run can see and record it", where, RestTLSSkipVerify)
		}
		out[name] = e
	}
	return out, nil
}

// skipVerify reads rest.tls.skip-verify: absent is false; true or false in
// any case; anything else is malformed, and a malformed value never decides
// how a certificate is checked.
func skipVerify(props map[string]string) (bool, error) {
	v, ok := props[RestTLSSkipVerify]
	if !ok {
		return false, nil
	}
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "true":
		return true, nil
	case "false":
		return false, nil
	}
	return false, fmt.Errorf("%s is %q; it is true or false", RestTLSSkipVerify, v)
}

// UnmarshalYAML takes a catalog written either as a name (catalog: bank-lake)
// or as a mapping (provider, uri, props_ref).
func (c *Catalog) UnmarshalYAML(n *yaml.Node) error {
	if n.Kind == yaml.ScalarNode {
		c.Name = strings.TrimSpace(n.Value)
		if c.Name == "" {
			return fmt.Errorf("destination.catalog: an empty name")
		}
		return nil
	}
	type plain Catalog // the mapping, decoded without this method
	var p plain
	if err := n.Decode(&p); err != nil {
		return err
	}
	*c = Catalog(p)
	return nil
}

// MarshalYAML writes a named catalog back as its name, so a contract saved
// after loading still names its catalog rather than one environment's.
func (c Catalog) MarshalYAML() (any, error) {
	if c.Name != "" {
		return c.Name, nil
	}
	type plain Catalog
	return plain(c), nil
}

// resolveCatalogs fills a named destination catalog in from the catalogs file:
// its provider, endpoint and properties, where the files land, and the
// further catalogs the environment commits every load into.
func (c *Contract) resolveCatalogs() error {
	d := &c.Destination
	name := d.Catalog.Name
	if name == "" {
		return nil
	}
	// One place for each fact: a contract that names its catalog and also
	// says where it is would describe a deployment again, and a reviewer
	// could not tell which of the two a run used.
	var inline []string
	if d.Catalog.Provider != "" || d.Catalog.URI != "" || d.Catalog.PropsRef != "" {
		inline = append(inline, "catalog.provider/uri/props_ref")
	}
	if d.LandedPrefix != "" {
		inline = append(inline, "landed_prefix")
	}
	if len(d.Mirrors) > 0 {
		inline = append(inline, "mirrors")
	}
	if len(d.CatalogsAlso) > 0 {
		inline = append(inline, "catalogs_also")
	}
	if len(inline) > 0 {
		return fmt.Errorf("destination names catalog %q, so %s come from the catalogs file, not the contract: remove %s",
			name, "its endpoint, storage and further catalogs", strings.Join(inline, ", "))
	}
	path := catalogsFile()
	if path == "" {
		return fmt.Errorf("destination names catalog %q: give the catalogs file that says where it is (-catalogs-file, or %s)",
			name, CatalogsFileEnv)
	}
	cats, err := LoadCatalogs(path)
	if err != nil {
		return err
	}
	entry, err := lookupCatalog(cats, path, name)
	if err != nil {
		return err
	}
	if err := entry.resolveInto(&d.Catalog, name); err != nil {
		return err
	}
	dir := tableDir(d.Table)
	landing, err := entry.landing(name)
	if err != nil {
		return err
	}
	if TableRelativeMirror(landing) {
		return fmt.Errorf("catalog %q lands its files under each table (landing @table), which a load can only do as a further catalog, not the first", name)
	}
	d.LandedPrefix = landing + "/" + dir
	d.Catalog.landed = d.LandedPrefix
	seen := map[string]bool{name: true}
	for _, also := range entry.Also {
		if seen[also] {
			return fmt.Errorf("catalog %q: also names %q twice, or names itself", name, also)
		}
		seen[also] = true
		e, err := lookupCatalog(cats, path, also)
		if err != nil {
			return fmt.Errorf("catalog %q: also: %w", name, err)
		}
		a := AlsoCatalog{Name: also}
		if err := e.resolveInto(&a.Catalog, also); err != nil {
			return err
		}
		l, err := e.landing(also)
		if err != nil {
			return err
		}
		if TableRelativeMirror(l) {
			a.Mirror = TablePrefix
		} else {
			a.Mirror = l + "/" + dir
			d.Mirrors = append(d.Mirrors, a.Mirror)
		}
		d.CatalogsAlso = append(d.CatalogsAlso, a)
	}
	return nil
}

func lookupCatalog(cats map[string]CatalogEntry, path, name string) (CatalogEntry, error) {
	e, ok := cats[name]
	if ok {
		return e, nil
	}
	known := make([]string, 0, len(cats))
	for k := range cats {
		known = append(known, k)
	}
	sort.Strings(known)
	return CatalogEntry{}, fmt.Errorf("catalog %q is not in %s, which has %s", name, path, strings.Join(known, ", "))
}

// tableDir is the directory a table's files land in: the table's own name,
// without its namespace (raw.customer_profile lands in customer_profile).
func tableDir(table string) string {
	t := strings.TrimSpace(table)
	if i := strings.LastIndex(t, "."); i >= 0 {
		t = t[i+1:]
	}
	return t
}

// resolveInto sets a contract catalog from this entry. The endpoint is read
// now; properties that are references stay references until a run needs
// them (CatalogProps), so validating a contract never reaches a vault.
func (e CatalogEntry) resolveInto(c *Catalog, name string) error {
	kind := strings.TrimSpace(e.Kind)
	if kind == "" {
		kind = "rest"
	}
	uri := strings.TrimSpace(e.Properties["uri"])
	switch kind {
	case "glue":
		// A Glue catalog is a region, not a URL.
		region := strings.TrimSpace(e.Properties["glue.region"])
		if uri == "" && region == "" {
			if _, byRef := e.PropertiesRef["glue.region"]; byRef {
				return fmt.Errorf("catalog %q: a Glue catalog's region is its address, so glue.region is a property, not a reference", name)
			}
			return fmt.Errorf("catalog %q: a Glue catalog needs properties.glue.region", name)
		}
		if uri == "" {
			uri = "glue://" + region
		}
	case "biglake":
		if uri == "" {
			uri = "https://biglake.googleapis.com/iceberg/v1/restcatalog"
		}
	}
	if uri == "" && kind != "path" {
		return fmt.Errorf("catalog %q (%s) needs properties.uri: where the catalog answers", name, kind)
	}
	c.Provider, c.URI = kind, uri
	c.entry = &e
	return nil
}

// landing is where this catalog's loads write their files: the prefix a
// table's directory goes under, or @table.
func (e CatalogEntry) landing(name string) (string, error) {
	l := strings.TrimSuffix(strings.TrimSpace(e.Landing), "/")
	if l != "" {
		return l, nil
	}
	w := strings.TrimSuffix(strings.TrimSpace(e.Warehouse), "/")
	for _, scheme := range []string{"s3://", "s3a://", "gs://", "abfss://", "file://"} {
		if strings.HasPrefix(w, scheme) {
			return w + "/landed", nil
		}
	}
	return "", fmt.Errorf("catalog %q: its warehouse %q is not a storage location, so the file needs landing: the prefix its loads write under, or @table", name, e.Warehouse)
}

// CatalogProps is the catalog's properties as the loader takes them. A named
// catalog's come from its entry, references resolved now; an inline one's
// from its props_ref.
func CatalogProps(ctx context.Context, c Catalog) (string, error) {
	if c.entry == nil {
		if c.PropsRef == "" {
			return "", nil
		}
		s, err := ResolveSecret(ctx, c.PropsRef)
		return s.Value, err
	}
	props := map[string]string{}
	for k, v := range c.entry.Properties {
		if k != "uri" { // the endpoint travels as -catalog-uri
			props[k] = v
		}
	}
	for k, ref := range c.entry.PropertiesRef {
		s, err := ResolveSecret(ctx, ref)
		if err != nil {
			return "", fmt.Errorf("catalog %q property %q: %w", c.Name, k, err)
		}
		props[k] = s.Value
	}
	if _, ok := props["warehouse"]; !ok && c.entry.Warehouse != "" {
		props["warehouse"] = c.entry.Warehouse
	}
	// JSON, which the loader reads as well as k=v,k=v: a credential with a
	// comma in it (a service-account key is a JSON document) survives whole.
	b, err := json.Marshal(props)
	return string(b), err
}

// propertyRefs lists the references a named catalog will resolve, so a
// contract is checked for values posing as references the same way an inline
// props_ref is.
func (c Catalog) propertyRefs() []string {
	if c.entry == nil {
		return []string{c.PropsRef}
	}
	out := make([]string, 0, len(c.entry.PropertiesRef))
	for _, r := range c.entry.PropertiesRef {
		out = append(out, r)
	}
	return out
}

// CatalogTLS records a catalog this contract commits into whose certificate
// is not verified, because its catalogs entry says rest.tls.skip-verify. The
// catalog is the customer's and so is the setting: a run honours it, warns,
// and keeps this in run.json (catalog_tls).
type CatalogTLS struct {
	Catalog string `json:"catalog"`
	Verify  bool   `json:"verify"`
	Setting string `json:"setting"`
	Source  string `json:"source"`
}

// Warning is the line a run and validate print for it.
func (t CatalogTLS) Warning() string {
	return fmt.Sprintf("catalog %q: its certificate is not verified (%s, from %s); whoever can intercept the connection can impersonate the catalog",
		t.Catalog, t.Setting, t.Source)
}

// UnverifiedCatalogs lists the named catalogs, the destination's and every
// catalogs-file also, whose entry turns certificate checks off. An inline
// catalog's properties are a secret resolved only at run time; artio-load
// warns and records that case in its own manifest.
func (c *Contract) UnverifiedCatalogs() []CatalogTLS {
	var out []CatalogTLS
	add := func(name string, cat Catalog) {
		if cat.entry == nil {
			return
		}
		if skip, _ := skipVerify(cat.entry.Properties); skip {
			out = append(out, CatalogTLS{
				Catalog: name, Verify: false,
				Setting: RestTLSSkipVerify + "=" + cat.entry.Properties[RestTLSSkipVerify],
				Source:  "catalogs entry " + strconv.Quote(name),
			})
		}
	}
	add(c.Destination.Catalog.Name, c.Destination.Catalog)
	for _, a := range c.Destination.CatalogsAlso {
		add(a.Name, a.Catalog)
	}
	return out
}
