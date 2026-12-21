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
	for _, file := range []string{"endpoint.go", "endpoint_strict_test.go"} {
		want := body("artio-run/internal/reverse/" + file)
		for _, dir := range []string{
			"artio-secrets",
			"artio-ship/internal/vault",
			"artio-extract/cmd/artio-extract",
			"artio-tokstage/tokclient",
		} {
			if body(dir+"/"+file) != want {
				t.Errorf("%s/%s differs from artio-run/internal/reverse/%s", dir, file, file)
			}
		}
	}
}

// The proxy rule is one rule too: proxy.go and its tests are carried by the
// same modules and by artio-load (unity) and artio-obs (egress), and must not
// drift. proxy_conformance_test.go runs each copy against
// docs/proxy-conformance.json, the vectors every other implementation in the
// estate passes too.
func TestProxyRuleCopiesAreIdentical(t *testing.T) {
	root := filepath.Join("..", "..", "..")
	body := func(rel string) string {
		b, err := os.ReadFile(filepath.Join(root, rel))
		if err != nil {
			t.Fatal(err)
		}
		_, rest, _ := strings.Cut(string(b), "\n") // past the package clause
		return rest
	}
	for _, file := range []string{"proxy.go", "proxy_test.go", "proxy_conformance_test.go"} {
		want := body("artio-run/internal/reverse/" + file)
		for _, dir := range []string{
			"artio-secrets",
			"artio-ship/internal/vault",
			"artio-extract/cmd/artio-extract",
			"artio-tokstage/tokclient",
			"artio-load/internal/unity",
			"artio-obs/internal/egress",
		} {
			if body(dir+"/"+file) != want {
				t.Errorf("%s/%s differs from artio-run/internal/reverse/%s", dir, file, file)
			}
		}
	}
}
