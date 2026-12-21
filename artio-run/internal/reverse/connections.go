package reverse

import (
	"bytes"
	"encoding/json"
	"fmt"
	"maps"
	"slices"
	"strings"
)

// The connections file is read strictly: it is Artio's own configuration,
// and a key it does not know is a mistake to name, not one to drop. A
// misspelled egress or tls used to vanish, leaving the connection protected
// by default or, for tls, unencrypted with a warning. The accepted keys are
// docs/CONFIG-FILES.md's, kept as data in docs/config-keys.json, which
// artio-etl reads the same file against (TestConnectionKeysMatchDocs).

// connectionFileKeys are the file's top-level keys.
var connectionFileKeys = []string{"connections"}

// connectionEntryKeys are an entry's keys.
var connectionEntryKeys = []string{"url", "urlRef", "driver", "properties", "propertiesRef", "basePath", "egress"}

// driverProperties are the properties of the drivers Artio implements
// itself, the only properties each takes, in properties or propertiesRef.
// Any other driver is a database's or a change source's, whose properties
// are that system's own client settings and pass through to it.
var driverProperties = map[string][]string{
	"kafka": {"brokers", "tls", "tls_ca", "sasl_mechanism", "username", "password", "transaction_timeout", "delivery_timeout"},
	"file":  {"file_mode"},
	"sftp":  {"user", "password", "private_key", "private_key_passphrase", "known_hosts", "file_mode"},
}

// decodeConnections reads a connections file's content, refusing a key the
// schema does not have and naming it.
func decodeConnections(b []byte) (map[string]Connection, error) {
	var top map[string]json.RawMessage
	if err := json.Unmarshal(b, &top); err != nil {
		return nil, err
	}
	if top == nil {
		return nil, fmt.Errorf("the file is not a JSON object with a %q object", "connections")
	}
	if err := knownKeys(top, connectionFileKeys, "the file"); err != nil {
		return nil, err
	}
	raw, ok := top["connections"]
	if !ok {
		return nil, fmt.Errorf("the file has no %q object", "connections")
	}
	var entries map[string]json.RawMessage
	if err := json.Unmarshal(raw, &entries); err != nil {
		return nil, fmt.Errorf("connections: %w", err)
	}
	out := make(map[string]Connection, len(entries))
	for _, name := range slices.Sorted(maps.Keys(entries)) {
		c, err := decodeConnection(name, entries[name])
		if err != nil {
			return nil, err
		}
		out[name] = c
	}
	return out, nil
}

func decodeConnection(name string, raw json.RawMessage) (Connection, error) {
	where := fmt.Sprintf("connections entry %q", name)
	var keys map[string]json.RawMessage
	if err := json.Unmarshal(raw, &keys); err != nil || keys == nil {
		return Connection{}, fmt.Errorf("%s is not an object", where)
	}
	if err := knownKeys(keys, connectionEntryKeys, where); err != nil {
		return Connection{}, err
	}
	var c Connection
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&c); err != nil {
		return Connection{}, fmt.Errorf("%s: %w", where, err)
	}
	switch c.Egress {
	case "", "protected", "permitted":
	default:
		return Connection{}, fmt.Errorf("%s: egress %q (protected|permitted)", where, c.Egress)
	}
	driver := strings.ToLower(strings.TrimSpace(c.Driver))
	allowed, closed := driverProperties[driver]
	if !closed {
		return c, nil
	}
	for _, set := range []struct {
		field string
		m     map[string]string
	}{{"properties", c.Properties}, {"propertiesRef", c.PropertiesRef}} {
		for _, k := range slices.Sorted(maps.Keys(set.m)) {
			if !slices.Contains(allowed, k) {
				return Connection{}, fmt.Errorf("%s: a %s connection has no property %q in %s (accepted: %s)",
					where, driver, k, set.field, strings.Join(allowed, ", "))
			}
		}
	}
	return c, nil
}

// knownKeys refuses the first key, in order, that is not in allowed.
func knownKeys[V any](m map[string]V, allowed []string, where string) error {
	for _, k := range slices.Sorted(maps.Keys(m)) {
		if !slices.Contains(allowed, k) {
			return fmt.Errorf("%s: unknown key %q (accepted: %s)", where, k, strings.Join(allowed, ", "))
		}
	}
	return nil
}
