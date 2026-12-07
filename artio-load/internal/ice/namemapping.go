package ice

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"github.com/xogtatech/artio-ingest/third_party/iceberg-go"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/table"
)

// NameMappingFollowsSchema brings the table's name mapping up to its schema,
// and reports the columns it had to add.
//
// The files this loader commits carry no Iceberg field ids (add_files), so
// every reader resolves their columns through the table's name mapping — the
// property schema.name-mapping.default — which iceberg-go writes once, at the
// first add_files, from the schema of that moment. A column added later by
// schema evolution is in the schema and not in the mapping, and every value
// written under it reads back as null from every engine, with no error from
// anyone: the day-4 profile snapshot landed its new LOYALTY_TIER column
// complete and unreadable. So before a commit, the mapping follows the
// schema. Cheap when there is nothing to do, which is every day but the one
// the source changed on.
func (h *Handle) NameMappingFollowsSchema(ctx context.Context) ([]string, error) {
	current := h.Tbl.NameMapping()
	if current == nil {
		// Never written: iceberg-go writes it from the schema at the first
		// add_files, and that schema is the current one.
		return nil, nil
	}
	mapped := map[string]bool{}
	for _, f := range current {
		for _, n := range f.Names {
			mapped[n] = true
		}
	}
	var missing []string
	for _, f := range h.Tbl.Schema().Fields() {
		if !mapped[f.Name] {
			missing = append(missing, f.Name)
		}
	}
	if len(missing) == 0 {
		return nil, nil
	}
	js, err := json.Marshal(h.Tbl.Schema().NameMapping())
	if err != nil {
		return nil, fmt.Errorf("name mapping for %s: %w", h.ident, err)
	}
	// Its own transaction, not SetProperties: that goes through commit,
	// which is where this is called from.
	txn := h.Tbl.NewTransaction()
	if err := txn.SetProperties(iceberg.Properties{table.DefaultNameMappingKey: string(js)}); err != nil {
		return nil, fmt.Errorf("name mapping of %s: %w", h.ident, err)
	}
	tbl, err := txn.Commit(ctx)
	if err != nil {
		return nil, fmt.Errorf("name mapping of %s: %w", h.ident, err)
	}
	h.Tbl = tbl
	fmt.Fprintf(os.Stderr, "artio-load: name mapping of %s now covers %s\n",
		strings.Join(h.ident, "."), strings.Join(missing, ", "))
	return missing, nil
}
