// Package scaffold generates contract skeletons from evidence. v1
// implements the flagship source: an existing artio-extract manifest (fields,
// fingerprint-compatible types, watermark come from real extraction
// evidence). from-source and from-loadcard follow.
package scaffold

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

type artioExtractManifest struct {
	Mode   string `json:"mode"`
	Table  string `json:"table"`
	Source struct {
		Driver string `json:"driver"`
		Query  string `json:"query"`
	} `json:"source"`
	Schema struct {
		Fields []contract.Field `json:"fields"`
	} `json:"schema"`
	Watermark *struct {
		Column string `json:"column"`
	} `json:"watermark"`
}

// FromManifest builds a contract YAML skeleton from a artio-extract manifest.
func FromManifest(manifestPath, name string) (string, error) {
	b, err := os.ReadFile(manifestPath) // #nosec G304 -- manifestPath is -from-manifest, an artio-extract manifest the operator names to scaffold from; parsed as JSON only
	if err != nil {
		return "", err
	}
	var m artioExtractManifest
	if err := json.Unmarshal(b, &m); err != nil {
		return "", fmt.Errorf("parse manifest: %w", err)
	}
	if len(m.Schema.Fields) == 0 {
		return "", fmt.Errorf("manifest has no schema fields")
	}
	if name == "" {
		name = strings.ToLower(m.Table)
	}
	if name == "" {
		return "", fmt.Errorf("-name required (manifest has no table label)")
	}
	if err := contract.CheckName(name); err != nil {
		return "", err
	}

	var sb strings.Builder
	w := func(format string, a ...any) { fmt.Fprintf(&sb, format+"\n", a...) }

	w("contract: 1")
	w("name: %s", name)
	w("")
	w("source:")
	switch m.Mode {
	case "db2-unload":
		w("  kind: unload")
		w("  loadcard: TODO.ctl        # LOAD control card path/pattern")
		w("  data: TODO.dat            # UNLOAD dataset path/pattern")
		w("  code_page: cp037")
	default: // sql
		w("  kind: sql")
		w("  engine: %s", orTODO(m.Source.Driver))
		w("  dsn_ref: env:%s_DSN       # TODO: a reference, never a value: env:NAME, file:/path,", strings.ToUpper(name))
		w("                                 #   vault:secret/data/<path>#dsn, awssm:<name>#dsn, azkv:<vault>/<secret>")
		if m.Table != "" {
			w("  table: %s", m.Table)
		} else {
			w("  query: |")
			w("    %s", strings.ReplaceAll(m.Source.Query, "\n", "\n    "))
		}
	}
	w("")
	if m.Watermark != nil && m.Watermark.Column != "" {
		w("extract:")
		w("  watermark_column: %s", m.Watermark.Column)
		w("")
	}
	w("schema:                       # generated from run evidence —")
	w("  fields:                     # fingerprint-comparable as-is")
	for _, f := range m.Schema.Fields {
		w("    - {name: %s, type: %q, nullable: %t}", f.Name, f.Type, f.Nullable)
	}
	w("")
	w("# transfer:                   # uncomment for extract-transfer-ingest")
	w("#   provider: azure           # azure | aws | gcs | s3compat")
	w("#   bucket: TODO")
	w("#   dest_path: %s", name)
	w("#   backend: native")
	w("#   auth_ref: vault:secret/data/%s-transfer", name)
	w("")
	w("destination:")
	w("  catalog:")
	w("    type: rest")
	w("    uri: https://catalog.example.com   # TODO: your catalog endpoint")
	w("    props_ref: env:CATALOG_PROPS")
	w("  table: raw.%s", name)
	w("  load:")
	w("    mode: append              # append | upsert")
	w("    # keys: [TODO]            # required for upsert")
	// Emitted rather than commented out: append does not run without it, and
	// a scaffold whose default load mode produces a contract that reads the
	// whole source and is then refused by the loader is not a starting point.
	w("  landed_prefix: s3://example-bucket/landed   # TODO: where files land")
	w("")
	w("policy:")
	w("  schema_check: fingerprint")
	w("  on_drift: fail")
	w("")
	w("dq:")
	w("  rules:")
	if k := firstNonNullable(m.Schema.Fields); k != "" {
		w("    - {check: not_null, columns: [%s], on_fail: fail}", k)
	} else {
		w("    - {check: row_count_min, value: 1, on_fail: fail}")
	}
	return sb.String(), nil
}

func orTODO(s string) string {
	if s == "" {
		return "TODO"
	}
	return s
}

func firstNonNullable(fields []contract.Field) string {
	for _, f := range fields {
		if !f.Nullable {
			return f.Name
		}
	}
	return ""
}
