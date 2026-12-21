package ice

import (
	"fmt"
	"strings"
)

// RestTLSSkipVerify is the Iceberg REST catalog property that turns off
// checking the catalog's certificate. The catalog is the customer's, and so
// is this setting: the loader honours it, says so on stderr and records it
// in the ingest manifest (catalog_tls). What it never does is guess: the
// REST client takes any value other than "true" as false, so a typo would
// silently decide how the certificate is checked; here it is refused.
const RestTLSSkipVerify = "rest.tls.skip-verify"

// SkipVerify reads rest.tls.skip-verify from catalog properties: absent is
// false; true or false in any case; anything else is an error.
func SkipVerify(props map[string]string) (bool, error) {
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
	return false, fmt.Errorf("catalog property %s is %q; it is true or false", RestTLSSkipVerify, v)
}

// SkipVerifyWarning is the line printed when a catalog's certificate is not
// checked.
func SkipVerifyWarning(uri string) string {
	return fmt.Sprintf("artio-load: warning: the catalog at %s is reached without verifying its certificate (%s=true, the catalog's own setting); whoever can intercept the connection can impersonate the catalog",
		uri, RestTLSSkipVerify)
}
