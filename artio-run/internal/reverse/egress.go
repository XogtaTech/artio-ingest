package reverse

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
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
}

// LoadConnections reads a connections file ({"connections": {...}}).
func LoadConnections(path string) (map[string]Connection, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("connections file: %w", err)
	}
	var f struct {
		Connections map[string]Connection `json:"connections"`
	}
	if err := json.Unmarshal(b, &f); err != nil {
		return nil, fmt.Errorf("connections file %s: %w", path, err)
	}
	return f.Connections, nil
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

func localDir(p string) bool {
	if p == "" {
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
