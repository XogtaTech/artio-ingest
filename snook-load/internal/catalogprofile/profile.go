// Package catalogprofile normalizes named catalog providers into the
// implementation protocol used by a table-format adapter.
package catalogprofile

import (
	"fmt"
	"strings"
)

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
	normalized["snook-load.catalog-provider"] = provider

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
