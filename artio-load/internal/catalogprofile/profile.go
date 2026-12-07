// Package catalogprofile normalizes named catalog providers into the
// implementation protocol used by a table-format adapter.
package catalogprofile

import (
	"fmt"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-catalog"
)

// ProviderProp is the catalog property carrying the provider the operator
// declared, kept beside the protocol properties so a later step can still ask
// which catalog this is: rest is what iceberg-go is handed for Polaris and
// Unity alike, and the difference between them matters to the adapter.
const ProviderProp = "artio-load.catalog-provider"

// Iceberg resolves a catalog provider to an iceberg-go catalog type.
// Polaris and Unity Catalog expose Iceberg's REST catalog protocol, so their
// provider identity is retained in manifests while the adapter receives rest.
func Iceberg(provider string, props map[string]string) (string, map[string]string, error) {
	provider = strings.ToLower(strings.TrimSpace(provider))
	if provider == "" {
		provider = "rest"
	}

	normalized := make(map[string]string, len(props)+1)
	for key, value := range props {
		normalized[key] = value
	}
	normalized[ProviderProp] = provider

	// What the provider is comes from the shared table; whether this loader
	// offers it is this loader's own business. hadoop is knowable and not
	// offered: a warehouse that commits by rename is not a safe multi-writer
	// catalog, and admitting it here would let an operator configure one.
	if !supported[provider] {
		return "", nil, fmt.Errorf("catalog provider %q does not support iceberg", provider)
	}
	protocol, ok := catalog.Protocol(provider)
	if !ok {
		return "", nil, fmt.Errorf("catalog provider %q does not support iceberg", provider)
	}

	return protocol, normalized, nil
}

// supported is the set this loader offers, which is a decision about this
// tool rather than a fact about the catalogs — see the shared package's own
// note on why the two are kept apart.
var supported = map[string]bool{
	"rest": true, "polaris": true, "unity": true,
	"glue": true, "biglake": true, "sql": true, "hive": true,
}
