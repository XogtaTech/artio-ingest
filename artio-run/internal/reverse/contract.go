// Package reverse runs reverse pipelines: a contract that reads protected
// lake data, reveals it under a vault grant and delivers clear values
// on-premises (artio-ingest ADR 0004, section 7).
//
// The forward path protects on the way out of a source; this is the same
// shape turned round. The source is a lake table, the destination is an
// on-premises database, file or topic, and the egress policy is applied in
// reverse: clear values may only go to a destination the environment states
// is on-premises, and every revealed column needs a grant in the vault for
// the run's identity and purpose before any row is read.
//
// artio-run adds no data-plane code here either. artio-etl reads the table,
// calls the vaults and writes the destination (its delivery targets stage and
// commit, so a failure leaves nothing at the destination); artio-run decides
// whether the run may happen at all, asks the vaults, drives the steps and
// writes run.json.
package reverse

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"gopkg.in/yaml.v3"
)

// Kind is the value of a reverse contract's `kind`.
const Kind = "reverse"

// Protections that can be revealed. pseudonymize and mask are one-way by
// construction; fpe is reversed by Custody once its FPE reveal service exists
// and is refused until then (ADR 0004, section 4).
const (
	ProtectionVaultToken = "vault-token"
	ProtectionEncrypt    = "encrypt"
)

// Contract is a reverse pipeline.
type Contract struct {
	Version     int               `yaml:"contract"`
	Kind        string            `yaml:"kind"`
	Name        string            `yaml:"name"`
	Description string            `yaml:"description,omitempty"`
	Labels      map[string]string `yaml:"labels,omitempty"`
	Provenance  map[string]string `yaml:"provenance,omitempty"`

	Source Source `yaml:"source"`
	// Purpose is why the values are revealed. One per contract: the vault
	// matches it against the grant, and an orchestrator pins a run's
	// identity token to it.
	Purpose     string        `yaml:"purpose"`
	Columns     []Column      `yaml:"columns"`
	Destination Destination   `yaml:"destination"`
	Sealed      *SealedExport `yaml:"sealed_export,omitempty"`
}

// Source is the lake table read.
type Source struct {
	// Catalog is a name in the catalogs file (the same file the forward
	// contracts and artio-etl read).
	Catalog string `yaml:"catalog"`
	Table   string `yaml:"table"`
	// Filter is one predicate in artio-etl's filter syntax, applied at the
	// source. It may use ${business_date}. It may not name a revealed
	// column: at the source the column still holds protected values.
	Filter string `yaml:"filter,omitempty"`
}

// Column is one column delivered, in the order delivered.
type Column struct {
	Name string `yaml:"name"`
	// Type is artio-etl's column type (string, bigint, decimal(11,2), date,
	// timestamp, ...). A revealed column is a string.
	Type   string  `yaml:"type"`
	Reveal *Reveal `yaml:"reveal,omitempty"`
}

// Reveal says a column is delivered clear.
type Reveal struct {
	Protection string `yaml:"protection"`
	Class      string `yaml:"class"`
	// GrantColumn is the column as the grant names it. Default
	// <source table>.<name>, the default artio-etl uses.
	GrantColumn   string `yaml:"column,omitempty"`
	SubjectColumn string `yaml:"subject_column,omitempty"`
	SubjectType   string `yaml:"subject_type,omitempty"`
}

// Destination is where clear values go: a connection in the connections
// file and what to write there.
type Destination struct {
	Connection string `yaml:"connection"`
	Kind       string `yaml:"kind"` // database | file | kafka
	// database
	Table string `yaml:"table,omitempty"`
	// file
	Path   string         `yaml:"path,omitempty"`
	Format string         `yaml:"format,omitempty"` // csv | fixed-width | parquet
	Widths map[string]int `yaml:"widths,omitempty"`
	// kafka
	Topic string `yaml:"topic,omitempty"`
	Key   string `yaml:"key,omitempty"`
	// Mode: database append|replace, file create|replace.
	Mode string `yaml:"mode,omitempty"`
	// Egress may tighten, never loosen: a contract can say protected (no
	// clear value may go here), but whether a destination is on-premises
	// is the environment's statement, in its connections entry.
	Egress string `yaml:"egress,omitempty"`
}

// SealedExport delivers card numbers in bulk the only way Custody lets them
// leave in bulk: sealed to the recipient's public key (HPKE), approved by two
// people named on the grant, with a TTL. The data file keeps the token; the
// sealed file maps token to card number and only the recipient can open it.
type SealedExport struct {
	Recipient string `yaml:"recipient"`
	// RecipientKey is the path of the recipient's public key (an
	// MLKEM768-X25519 key, raw or hex), relative to the contract's
	// directory. A public key, not a secret.
	RecipientKey string `yaml:"recipient_key"`
	// Path is where the sealed file is written, relative to the
	// destination connection's base directory.
	Path string `yaml:"path"`
	// TTL is the artifact's lifetime as recorded in its manifest; the vault
	// caps it (24h by default).
	TTL string `yaml:"ttl,omitempty"`
}

var (
	nameRE    = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	purposeRE = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,63}$`)
	classRE   = regexp.MustCompile(`^[a-z][a-z0-9-]{0,31}$`)
	colRE     = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)
	paramRE   = regexp.MustCompile(`\$\{([^}]*)\}`)
)

// IsReverse reports whether the YAML document at path declares kind: reverse.
func IsReverse(path string) (bool, error) {
	b, err := os.ReadFile(path) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return false, err
	}
	var head struct {
		Kind string `yaml:"kind"`
	}
	if err := yaml.Unmarshal(b, &head); err != nil {
		// Not ours to report: the forward loader names the parse error.
		return false, nil
	}
	return head.Kind == Kind, nil
}

// Load reads and validates a reverse contract.
func Load(path string) (*Contract, error) {
	b, err := os.ReadFile(path) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return nil, err
	}
	var c Contract
	dec := yaml.NewDecoder(bytes.NewReader(b))
	dec.KnownFields(true)
	if err := dec.Decode(&c); err != nil && !errors.Is(err, io.EOF) {
		return nil, fmt.Errorf("parse contract %s: %w", path, err)
	}
	if err := c.Validate(); err != nil {
		return nil, fmt.Errorf("contract %s: %w", path, err)
	}
	// The recipient's key is named beside the contract, as a reviewer reads it.
	if c.Sealed != nil && !filepath.IsAbs(c.Sealed.RecipientKey) {
		c.Sealed.RecipientKey = filepath.Join(filepath.Dir(path), c.Sealed.RecipientKey)
	}
	return &c, nil
}

// Validate checks the contract on its own, before the environment is read.
func (c *Contract) Validate() error {
	if c.Version != 1 {
		return fmt.Errorf("contract: %d is not a contract version this build reads (1)", c.Version)
	}
	if c.Kind != Kind {
		return fmt.Errorf("kind %q: a reverse contract says kind: reverse", c.Kind)
	}
	if !nameRE.MatchString(c.Name) {
		return fmt.Errorf("name %q: lower case letters, digits, - and _, up to 64", c.Name)
	}
	if c.Source.Catalog == "" || c.Source.Table == "" {
		return errors.New("source: a reverse pipeline reads a lake table; name its catalog and table")
	}
	if !purposeRE.MatchString(c.Purpose) {
		return fmt.Errorf("purpose %q: a purpose name ([a-z0-9._-], up to 64) is required; the vault grants per purpose", c.Purpose)
	}
	if len(c.Columns) == 0 {
		return errors.New("columns: name the columns delivered")
	}
	seen := map[string]bool{}
	revealed := 0
	for _, col := range c.Columns {
		if !colRE.MatchString(col.Name) {
			return fmt.Errorf("column %q: not a column name", col.Name)
		}
		if seen[col.Name] {
			return fmt.Errorf("column %q listed twice", col.Name)
		}
		seen[col.Name] = true
		if col.Type == "" {
			return fmt.Errorf("column %q: type is required", col.Name)
		}
	}
	for _, col := range c.Columns {
		r := col.Reveal
		if r == nil {
			continue
		}
		revealed++
		at := fmt.Sprintf("column %q: reveal", col.Name)
		switch r.Protection {
		case ProtectionVaultToken, ProtectionEncrypt:
		case "pseudonymize", "mask":
			return fmt.Errorf("%s: %s is irreversible by design; there is no clear value to deliver", at, r.Protection)
		case "fpe":
			return fmt.Errorf("%s: fpe is reversed by Artio Custody with the deployment's key, which is not served yet; the engine will not hold that key", at)
		default:
			return fmt.Errorf("%s: protection %q (vault-token or encrypt)", at, r.Protection)
		}
		if !classRE.MatchString(r.Class) {
			return fmt.Errorf("%s: class %q (pci, pii, phi, ...) is required; the grant covers classes", at, r.Class)
		}
		if col.Type != "string" {
			return fmt.Errorf("%s: a revealed column is a string, not %s", at, col.Type)
		}
		if r.Protection == ProtectionEncrypt {
			if r.SubjectColumn == "" || r.SubjectType == "" {
				return fmt.Errorf("%s: encrypt needs subject_column and subject_type, the subject the value was sealed under", at)
			}
			if !seen[r.SubjectColumn] {
				return fmt.Errorf("%s: subject_column %q is not a delivered column", at, r.SubjectColumn)
			}
			for _, o := range c.Columns {
				if o.Name == r.SubjectColumn && o.Reveal != nil {
					return fmt.Errorf("%s: subject_column %q is itself revealed", at, r.SubjectColumn)
				}
			}
		} else if r.SubjectColumn != "" || r.SubjectType != "" {
			return fmt.Errorf("%s: subject_column and subject_type are for encrypt", at)
		}
	}
	if revealed == 0 {
		return errors.New("columns: a reverse pipeline reveals at least one column; a pipeline that delivers protected values is a forward ETL")
	}
	if f := c.Source.Filter; f != "" {
		for _, col := range c.Columns {
			if col.Reveal != nil && mentions(f, col.Name) {
				return fmt.Errorf("source.filter names %q, a revealed column: at the source it holds protected values", col.Name)
			}
		}
		for _, m := range paramRE.FindAllStringSubmatch(f, -1) {
			if m[1] != "business_date" {
				return fmt.Errorf("source.filter: ${%s} is not a run value (${business_date})", m[1])
			}
		}
	}
	if err := c.Destination.validate(c); err != nil {
		return err
	}
	if c.Sealed != nil {
		if err := c.Sealed.validate(c); err != nil {
			return err
		}
	}
	return nil
}

func (d Destination) validate(c *Contract) error {
	if d.Connection == "" {
		return errors.New("destination.connection: name the connection (in the connections file) clear values are delivered to")
	}
	switch d.Egress {
	case "", "protected":
	case "permitted":
		return errors.New("destination.egress: permitted is the environment's to state, in the destination's connections entry; a contract can only say protected")
	default:
		return fmt.Errorf("destination.egress %q (protected)", d.Egress)
	}
	switch d.Kind {
	case "database":
		if d.Table == "" {
			return errors.New("destination.table: a database destination names its table")
		}
		if d.Mode == "" {
			return errors.New("destination.mode: append or replace")
		}
		if d.Mode != "append" && d.Mode != "replace" {
			return fmt.Errorf("destination.mode %q: a database is append or replace", d.Mode)
		}
		if d.Path != "" || d.Format != "" || d.Topic != "" || len(d.Widths) > 0 {
			return errors.New("destination: a database destination takes table and mode")
		}
	case "file":
		if err := relPath("destination.path", d.Path); err != nil {
			return err
		}
		switch d.Format {
		case "csv", "parquet":
			if len(d.Widths) > 0 {
				return errors.New("destination.widths: only for fixed-width")
			}
		case "fixed-width":
			for _, col := range c.Columns {
				if d.Widths[col.Name] <= 0 {
					return fmt.Errorf("destination.widths: %q has no width", col.Name)
				}
			}
			for name := range d.Widths {
				if !slices.ContainsFunc(c.Columns, func(col Column) bool { return col.Name == name }) {
					return fmt.Errorf("destination.widths: %q is not a delivered column", name)
				}
			}
		default:
			return fmt.Errorf("destination.format %q: csv, fixed-width or parquet", d.Format)
		}
		if d.Mode != "create" && d.Mode != "replace" {
			return fmt.Errorf("destination.mode %q: a file is create or replace", d.Mode)
		}
		if d.Table != "" || d.Topic != "" {
			return errors.New("destination: a file destination takes path, format and mode")
		}
		for _, m := range paramRE.FindAllStringSubmatch(d.Path, -1) {
			if m[1] != "business_date" {
				return fmt.Errorf("destination.path: ${%s} is not a run value (${business_date})", m[1])
			}
		}
	case "kafka":
		if d.Topic == "" {
			return errors.New("destination.topic: a kafka destination names its topic")
		}
		if d.Key != "" && !slices.ContainsFunc(c.Columns, func(col Column) bool { return col.Name == d.Key }) {
			return fmt.Errorf("destination.key %q is not a delivered column", d.Key)
		}
		if d.Table != "" || d.Path != "" || d.Format != "" || d.Mode != "" {
			return errors.New("destination: a kafka destination takes topic and key")
		}
	default:
		return fmt.Errorf("destination.kind %q: database, file or kafka", d.Kind)
	}
	return nil
}

func (s *SealedExport) validate(c *Contract) error {
	if s.Recipient == "" || s.RecipientKey == "" {
		return errors.New("sealed_export: recipient and recipient_key (the recipient's public key file) are required")
	}
	if err := relPath("sealed_export.path", s.Path); err != nil {
		return err
	}
	if c.Destination.Kind != "file" {
		return errors.New("sealed_export: the sealed file is delivered beside a file destination")
	}
	pans := c.SealedColumns()
	if len(pans) != 1 {
		return fmt.Errorf("sealed_export: seals exactly one vault-token column, the contract reveals %d", len(pans))
	}
	if s.TTL != "" {
		if _, err := parseTTL(s.TTL); err != nil {
			return fmt.Errorf("sealed_export.ttl: %w", err)
		}
	}
	return nil
}

func relPath(field, p string) error {
	if p == "" {
		return fmt.Errorf("%s is required", field)
	}
	if strings.HasPrefix(p, "/") || strings.HasPrefix(p, "\\") {
		return fmt.Errorf("%s %q: relative to the connection's base directory", field, p)
	}
	for _, part := range strings.FieldsFunc(p, func(r rune) bool { return r == '/' || r == '\\' }) {
		if part == ".." {
			return fmt.Errorf("%s %q: may not leave the connection's base directory", field, p)
		}
	}
	return nil
}

// mentions reports whether a filter names a column as a word.
func mentions(filter, col string) bool {
	re := regexp.MustCompile(`(^|[^A-Za-z0-9_])` + regexp.QuoteMeta(col) + `([^A-Za-z0-9_]|$)`)
	return re.MatchString(filter)
}

// GrantColumn is the column name the vault's grant matches for c.
func (c *Contract) GrantColumn(col Column) string {
	if col.Reveal != nil && col.Reveal.GrantColumn != "" {
		return col.Reveal.GrantColumn
	}
	return c.Source.Table + "." + col.Name
}

// SealedColumns are the vault-token columns delivered through the sealed
// export rather than revealed: every vault-token column, when the contract
// has a sealed_export, else none.
func (c *Contract) SealedColumns() []Column {
	if c.Sealed == nil {
		return nil
	}
	var out []Column
	for _, col := range c.Columns {
		if col.Reveal != nil && col.Reveal.Protection == ProtectionVaultToken {
			out = append(out, col)
		}
	}
	return out
}

// ClearColumns are the columns delivered clear in the data itself.
func (c *Contract) ClearColumns() []Column {
	var out []Column
	for _, col := range c.Columns {
		if col.Reveal == nil {
			continue
		}
		if c.Sealed != nil && col.Reveal.Protection == ProtectionVaultToken {
			continue
		}
		out = append(out, col)
	}
	return out
}

// UsesBusinessDate reports whether the filter or a path needs a business date.
func (c *Contract) UsesBusinessDate() bool {
	s := c.Source.Filter + c.Destination.Path
	if c.Sealed != nil {
		s += c.Sealed.Path
	}
	return strings.Contains(s, "${business_date}")
}
