package reverse

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The https rule is one rule: artio-secrets, artio-ship, artio-run,
// artio-extract and artio-tokstage each carry endpoint.go (they are separate modules, released
// separately), and the copies must not drift.
func TestEndpointRuleCopiesAreIdentical(t *testing.T) {
	root := filepath.Join("..", "..", "..")
	body := func(rel string) string {
		b, err := os.ReadFile(filepath.Join(root, rel))
		if err != nil {
			t.Fatal(err)
		}
		_, rest, _ := strings.Cut(string(b), "\n") // past the package clause
		return rest
	}
	want := body("artio-run/internal/reverse/endpoint.go")
	for _, rel := range []string{
		"artio-secrets/endpoint.go",
		"artio-ship/internal/vault/endpoint.go",
		"artio-extract/cmd/artio-extract/endpoint.go",
		"artio-tokstage/tokclient/endpoint.go",
	} {
		if body(rel) != want {
			t.Errorf("%s differs from artio-run/internal/reverse/endpoint.go", rel)
		}
	}
}
