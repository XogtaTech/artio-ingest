package reverse

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-run/internal/localfs"
)

// Egress in reverse.
//
// Forward, the egress policy keeps classified values protected on their way
// to a destination that is not on site. Reversed, the same two words decide
// where clear values may go: a destination that is `permitted` is on
// premises and may receive them; one that is `protected` may receive only
// protected values, which a reverse pipeline by definition does not deliver.
//
// Who may say a destination is on premises matters more here than forward,
// because what crosses is the clear value. So:
//
//   - The environment says it, in the destination's connections-file entry
//     ("egress": "permitted"), the file the platform keeps per environment
//     beside the catalogs file. A contract cannot: it is written by the
//     pipeline's author, who is the one asking for the values.
//   - A local directory (a "file" connection whose base is a path on the run
//     host) is permitted unless stated otherwise: the run is already there.
//     Only a local disk is: a base that is, or is reached through a symlink
//     to, a network or FUSE filesystem (NFS, SMB/CIFS, 9p, an S3 FUSE
//     mount), or a filesystem not recognised as a local disk, is protected.
//     artio-etl checks the directory each file is written in again at
//     delivery, by its open descriptor, up to the rename.
//   - Anything else, a database, an SFTP host, a Kafka cluster, an object
//     store, is protected until its entry says permitted. A cloud scheme
//     (s3://, gs://, abfss://, ...) is never taken for a local directory;
//     an on-site object store is stated permitted by its entry like any
//     other destination.
//   - protected stated anywhere (the entry, the contract, the run's -egress)
//     wins.
//
// The check runs in validate and again first thing in run, before a run
// directory exists and before the vault is asked for anything. It names
// every clear column; no value has been read to appear in it.
//
// artio-etl applies the same rule to every document it runs (artio-etl
// internal/egress), so the delivery step it runs for a reverse contract
// answers identically; it is given this run's egress (runETL). The rule's
// cases are shared: testdata/egress-conformance.json, a copy of artio-etl's
// testdata/egress/conformance.json, run by both repos.

// ConnectionsFileEnv names the connections file when no -connections-file
// is given. artio-etl reads the same file (--connections-file).
const ConnectionsFileEnv = "ARTIO_CONNECTIONS_FILE"

// EgressEnv is the forward variable; in reverse it can only tighten.
const EgressEnv = "ARTIO_EGRESS"

// Connection is the part of a connections-file entry artio-run reads. The
// URL may be a reference (urlRef); artio-run never resolves it: whether a
// destination is on premises is stated, not inferred from a host name.
type Connection struct {
	Driver   string `json:"driver"`
	URL      string `json:"url"`
	URLRef   string `json:"urlRef"`
	BasePath string `json:"basePath"`
	Egress   string `json:"egress"`
	// Properties are the driver's settings. artio-run reads only a Kafka
	// connection's transport settings (tls, sasl_mechanism) from them, to
	// record the transport.
	Properties    map[string]string `json:"properties"`
	PropertiesRef map[string]string `json:"propertiesRef"`
}

// LoadConnections reads a connections file ({"connections": {...}}).
func LoadConnections(path string) (map[string]Connection, error) {
	b, err := os.ReadFile(path) // #nosec G304 -- path is -connections-file or $ARTIO_CONNECTIONS_FILE, the connections file shared with artio-etl; parsed only
	if err != nil {
		return nil, fmt.Errorf("connections file: %w", err)
	}
	conns, err := decodeConnections(b)
	if err != nil {
		return nil, fmt.Errorf("connections file %s: %w", path, err)
	}
	return conns, nil
}

// EgressDecision is the policy the destination is held to and why.
type EgressDecision struct {
	Policy      string `json:"policy"`
	Source      string `json:"source"`
	Destination string `json:"destination"`
	Connection  string `json:"connection"`
	Driver      string `json:"driver"`
	// BaseDir is the local directory of a file connection, when it is one.
	BaseDir string `json:"base_dir,omitempty"`
	// Transport is how a Kafka delivery reaches its brokers: "tls"
	// (verified against the system roots or the entry's tls_ca),
	// "plaintext", or "unknown" when tls is given by reference.
	Transport string `json:"transport,omitempty"`
	// TransportNote says what travels unencrypted, or why the transport is
	// unknown; empty when there is nothing to say.
	TransportNote string `json:"transport_note,omitempty"`
	// CarriesRevealed says the Kafka delivery carries revealed columns
	// (artio-etl's carriesRevealed).
	CarriesRevealed bool `json:"carries_revealed,omitempty"`
}

var cloudSchemes = []string{"s3://", "s3a://", "gs://", "abfs://", "abfss://", "wasb://", "wasbs://", "oss://", "https://", "http://"}

// Egress resolves the destination's policy. runEgress is the run's -egress
// (or ARTIO_EGRESS); in reverse only "protected" changes anything.
func (c *Contract) Egress(conns map[string]Connection, runEgress string) (EgressDecision, error) {
	d := c.Destination
	conn, ok := conns[d.Connection]
	if !ok {
		return EgressDecision{}, fmt.Errorf("destination.connection %q is not in the connections file", d.Connection)
	}
	dec := EgressDecision{Destination: describe(d), Connection: d.Connection, Driver: conn.Driver}
	switch strings.TrimSpace(runEgress) {
	case "", "protected", "permitted":
	default:
		return dec, fmt.Errorf("-egress %q (protected|permitted)", runEgress)
	}
	switch conn.Egress {
	case "", "protected", "permitted":
	default:
		return dec, fmt.Errorf("connections entry %q: egress %q (protected|permitted)", d.Connection, conn.Egress)
	}
	if err := driverFits(d.Kind, conn.Driver); err != nil {
		return dec, fmt.Errorf("destination.connection %q: %w", d.Connection, err)
	}
	if conn.Driver == "file" {
		base := conn.BasePath
		if base == "" {
			base = strings.TrimPrefix(conn.URL, "file://")
		}
		dec.BaseDir = base
	}
	switch {
	case d.Egress == "protected":
		dec.Policy, dec.Source = "protected", "the contract's destination.egress"
	case strings.TrimSpace(runEgress) == "protected":
		dec.Policy, dec.Source = "protected", "the run's -egress"
	case conn.Egress == "protected":
		dec.Policy, dec.Source = "protected", fmt.Sprintf("connections entry %q", d.Connection)
	case conn.Egress == "permitted":
		dec.Policy, dec.Source = "permitted", fmt.Sprintf("connections entry %q", d.Connection)
	case conn.Driver == "file" && localDir(dec.BaseDir):
		dec.Policy, dec.Source = "permitted", "the default, as the destination is a directory on the run host"
		if fs, err := fsOfPath(dec.BaseDir); err == nil && !fs.Local {
			dec.Policy, dec.Source = "protected", fmt.Sprintf("the default, as %q is on %s, not a local disk of the run host", dec.BaseDir, fs.Name)
		}
	case conn.Driver == "file":
		dec.Policy, dec.Source = "protected", fmt.Sprintf("the default, as %q is not a local directory", dec.BaseDir)
	default:
		dec.Policy, dec.Source = "protected", fmt.Sprintf("the default, as connections entry %q does not state it is on premises", d.Connection)
	}
	return dec, nil
}

// CheckEgress refuses a contract whose clear columns the destination may
// not receive, naming each one.
func (c *Contract) CheckEgress(dec EgressDecision) error {
	if dec.Policy == "permitted" {
		return nil
	}
	clear := c.ClearColumns()
	if len(clear) == 0 {
		return nil
	}
	var names []string
	for _, col := range clear {
		names = append(names, fmt.Sprintf("%q (%s, revealed from %s)", col.Name, col.Reveal.Class, col.Reveal.Protection))
	}
	return fmt.Errorf("egress in reverse: %s is protected (from %s); clear values go only to a destination on premises, and this one would receive %s",
		dec.Destination, dec.Source, strings.Join(names, ", "))
}

// Transport in reverse.
//
// Where a destination is (egress above) and whether the run holds a grant
// say nothing about how the values travel to it. How a customer's broker
// is reached is the broker owner's policy, not Artio's: Artio enforces
// within its own boundary and leaves upstream and downstream policy to the
// owner, making the choice visible rather than forbidden. So a Kafka
// delivery is never refused for its transport. What is checked here, before
// a row is read, is what Artio owns:
//
//   - properties.tls is true, false, 1 or 0 (any case), or absent for
//     false. Anything else, an empty value, yes, on or a value with spaces
//     around it included, is refused as a malformed setting, never read as
//     false; so is a tls_ca without tls true. The same rule as artio-etl's
//     kafka delivery (internal/deliver/kafka.go, kafkaTLS).
//   - The transport is recorded in run.json (destination.transport: tls or
//     plaintext, and destination.carries_revealed). TLS is always verified,
//     certificate and host name; there is no setting that skips it.
//   - Revealed columns over plaintext, and SASL PLAIN without tls, are
//     said: a warning at validate and run, and destination.transport_note.
//
// A tls given in propertiesRef is resolved only by artio-etl, so the
// transport is recorded as "unknown" and said so.

// kafkaTLS reads a kafka connection's tls setting as artio-etl does:
// absent is false; true, false, 1 or 0 in any case; anything else is a
// malformed setting. A tls_ca (stated or by reference) without tls true is
// malformed too.
func kafkaTLS(conn Connection, name string) (bool, error) {
	on := false
	if v, ok := conn.Properties["tls"]; ok {
		switch strings.ToLower(v) {
		case "true", "1":
			on = true
		case "false", "0":
		default:
			return false, fmt.Errorf("transport in reverse: connections entry %q: tls is %q; it is true or false (or 1 or 0)", name, v)
		}
	}
	_, caRef := conn.PropertiesRef["tls_ca"]
	if !on && (strings.TrimSpace(conn.Properties["tls_ca"]) != "" || caRef) {
		return false, fmt.Errorf("transport in reverse: connections entry %q names a tls_ca but tls is not true; set tls to true", name)
	}
	return on, nil
}

// CheckTransport records how a Kafka delivery reaches its brokers in the
// decision, with a note when revealed values or PLAIN credentials would
// travel unencrypted. It refuses only a malformed tls setting. Other
// destinations are left to their drivers.
func (c *Contract) CheckTransport(conns map[string]Connection, dec *EgressDecision) error {
	conn, ok := conns[c.Destination.Connection]
	if !ok || conn.Driver != "kafka" {
		return nil
	}
	name := c.Destination.Connection
	for _, col := range c.Columns {
		if col.Reveal != nil {
			dec.CarriesRevealed = true
		}
	}
	if _, ref := conn.PropertiesRef["tls"]; ref {
		dec.Transport = "unknown"
		dec.TransportNote = fmt.Sprintf("connections entry %q gives tls as a reference, which artio-etl resolves; artio-run cannot say whether the delivery is encrypted", name)
		return nil
	}
	tlsOn, err := kafkaTLS(conn, name)
	if err != nil {
		return err
	}
	if tlsOn {
		dec.Transport = "tls"
		return nil
	}
	// Not refused: the broker's transport is its owner's choice (see above).
	// It is made visible instead, at validate, in the run's log and in
	// run.json.
	dec.Transport = "plaintext"
	var notes []string
	var names []string
	for _, col := range c.Columns {
		if col.Reveal != nil {
			names = append(names, fmt.Sprintf("%q", col.Name))
		}
	}
	if len(names) > 0 {
		notes = append(notes, fmt.Sprintf("revealed columns (%s) travel to %s unencrypted", strings.Join(names, ", "), dec.Destination))
	}
	if strings.EqualFold(strings.TrimSpace(conn.Properties["sasl_mechanism"]), "PLAIN") {
		notes = append(notes, fmt.Sprintf("connections entry %q sends its SASL PLAIN password unencrypted", name))
	}
	if len(notes) > 0 {
		dec.TransportNote = strings.Join(notes, "; ") + fmt.Sprintf(" (tls is not set on connections entry %q)", name)
	}
	return nil
}

func describe(d Destination) string {
	switch d.Kind {
	case "database":
		return fmt.Sprintf("database table %s on connection %s", d.Table, d.Connection)
	case "file":
		return fmt.Sprintf("file %s on connection %s", d.Path, d.Connection)
	case "kafka":
		return fmt.Sprintf("kafka topic %s on connection %s", d.Topic, d.Connection)
	}
	return d.Connection
}

func driverFits(kind, driver string) error {
	ok := false
	switch kind {
	case "database":
		switch driver {
		case "postgres", "postgresql", "pgx", "sqlserver", "mssql", "oracle", "db2":
			ok = true
		}
	case "file":
		ok = driver == "file" || driver == "sftp"
	case "kafka":
		ok = driver == "kafka"
	}
	if !ok {
		return fmt.Errorf("driver %q cannot take a %s destination", driver, kind)
	}
	return nil
}

// fsOfPath is the filesystem a directory is on; a test replaces it.
var fsOfPath = localfs.OfPath

// localDir reports whether a file connection's base path is a directory on
// the run host. A UNC path (\\server\share, //server/share, \\?\UNC\...) is
// a share on another machine on every OS, so it is never local, nor is any
// path that starts with two separators: write a drive path (C:\out) or a
// POSIX one (/srv/out) for a local directory.
func localDir(p string) bool {
	if p == "" || uncPath(p) {
		return false
	}
	for _, s := range cloudSchemes {
		if strings.HasPrefix(strings.ToLower(p), s) {
			return false
		}
	}
	if strings.Contains(p, "://") {
		return false
	}
	return filepath.IsAbs(p)
}

// uncPath reports whether p starts with two path separators, either way
// round: \\server\share, //server/share, \\?\UNC\server\share, \\.\pipe.
func uncPath(p string) bool {
	p = strings.TrimSpace(p)
	sep := func(b byte) bool { return b == '/' || b == '\\' }
	return len(p) >= 2 && sep(p[0]) && sep(p[1])
}
