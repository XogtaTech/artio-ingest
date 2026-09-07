// Package catalogprofile normalizes named catalog providers into the
// implementation protocol used by a table-format adapter.
package catalogprofile

import (
	"fmt"
	"strings"
)

// ProviderProp is the catalog property carrying the provider the operator
// declared, kept beside the protocol properties so a later step can still ask
// which catalog this is: rest is what iceberg-go is handed for Polaris and
// Unity alike, and the difference between them matters to the adapter.
const ProviderProp = "snook-load.catalog-provider"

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

	switch provider {
	case "polaris", "unity":
		return "rest", normalized, nil
	case "rest", "glue", "biglake", "sql", "hive":
		// biglake stays biglake here: the loader opens it as rest once it
		// has minted Google's token and named the warehouse.
		return provider, normalized, nil
	default:
		return "", nil, fmt.Errorf("catalog provider %q does not support iceberg", provider)
	}
}
