// SPDX-License-Identifier: Apache-2.0

package main

import (
	"fmt"
	"os"
	"testing"
)

// TestMain points the connectors directory at an empty one for every test
// that does not name its own, so the tests read only the connectors they
// install, never those installed in the home directory of whoever runs them
// (~/.artio/connectors): a kind registered from there is refused when a test
// installs the same kind from its own directory.
func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "artio-extract-connectors")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	if err := os.Setenv("ARTIO_CONNECTORS_DIR", dir); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	code := m.Run()
	_ = os.RemoveAll(dir)
	os.Exit(code)
}
