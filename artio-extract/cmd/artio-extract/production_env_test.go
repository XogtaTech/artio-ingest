package main

import (
	"bufio"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"testing"

	"github.com/xogtatech/artio-connect/process"
	"github.com/xogtatech/artio-connect/trust"
)

// productionEnv is the environment file every binary archive ships as
// etc/artio-production.env (release/package.sh).
var productionEnv = filepath.Join("..", "..", "..", "release", "etc", "artio-production.env")

// readEnvFile reads KEY=VALUE lines the way a service manager's environment
// file is read, strictly: no quoting, no expansion, no repeated key, and only
// settings this test knows, so a typo'd name cannot pass as "set".
func readEnvFile(t *testing.T, path string) map[string]string {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	known := map[string]bool{
		"ARTIO_CONNECTORS_DIR": true,
		process.TrustedKeysEnv: true,
		process.SandboxEnv:     true,
		process.SandboxReadEnv: true,
		connectorsAllowEnv:     true,
	}
	name := regexp.MustCompile(`^[A-Z][A-Z0-9_]*$`)
	env := map[string]string{}
	sc := bufio.NewScanner(f)
	for n := 1; sc.Scan(); n++ {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		switch {
		case !ok || !name.MatchString(k):
			t.Fatalf("%s:%d: not KEY=VALUE: %q", path, n, line)
		case !known[k]:
			t.Fatalf("%s:%d: %s is not a setting this file is checked for", path, n, k)
		case strings.ContainsAny(v, `"'$`+"`"):
			t.Fatalf("%s:%d: %s has quoting or expansion, which environment files do not do alike", path, n, k)
		}
		if _, dup := env[k]; dup {
			t.Fatalf("%s:%d: %s set twice", path, n, k)
		}
		env[k] = v
	}
	if err := sc.Err(); err != nil {
		t.Fatal(err)
	}
	return env
}

// The shipped production configuration requires connector signatures and
// the strict sandbox, and artio-connect reads it that way.
func TestTheShippedProductionConfigRequiresSignaturesAndAStrictSandbox(t *testing.T) {
	env := readEnvFile(t, productionEnv)
	keys := env[process.TrustedKeysEnv]
	if keys == "" || !strings.HasPrefix(keys, "/") {
		t.Fatalf("%s = %q; production sets it to an absolute path", process.TrustedKeysEnv, keys)
	}
	if env[process.SandboxEnv] != "strict" {
		t.Fatalf("%s = %q; production sets strict", process.SandboxEnv, env[process.SandboxEnv])
	}
	if d := env["ARTIO_CONNECTORS_DIR"]; !strings.HasPrefix(d, "/") {
		t.Fatalf("ARTIO_CONNECTORS_DIR = %q; production names an absolute directory", d)
	}
	for k, v := range env {
		t.Setenv(k, v)
	}

	// As shipped, on a host where the keys file is not there yet: every
	// connect command fails rather than run connectors unchecked.
	if _, err := os.Stat(keys); err != nil {
		if _, err := process.OptionsFromEnv(); err == nil || !strings.Contains(err.Error(), process.TrustedKeysEnv) {
			t.Fatalf("a missing trusted-keys file: err = %v; want a refusal naming %s", err, process.TrustedKeysEnv)
		}
	}

	// With the keys in place (here a throwaway key standing in for the
	// operator's): signatures are required and the sandbox is strict.
	_, pub, err := trust.GenerateKey("throwaway test key")
	if err != nil {
		t.Fatal(err)
	}
	ring := filepath.Join(t.TempDir(), "connector-keys")
	if err := os.WriteFile(ring, []byte(pub.String()+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv(process.TrustedKeysEnv, ring)
	opts, err := process.OptionsFromEnv()
	if err != nil {
		t.Fatal(err)
	}
	if opts.TrustedKeys.Len() == 0 {
		t.Fatal("no trusted key loaded: signatures would not be checked")
	}
	if opts.Sandbox != process.SandboxStrict {
		t.Fatalf("sandbox mode %v, want strict", opts.Sandbox)
	}

	// And an unsigned connector is refused without being run.
	if runtime.GOOS == "windows" {
		return
	}
	dir := t.TempDir()
	ran := filepath.Join(t.TempDir(), "ran")
	body := "#!/bin/sh\ntouch '" + ran + "'\nprintf '%s\\n' '{\"protocol\":1,\"connectors\":[{\"kind\":\"produnsigned\",\"describe\":\"x\"}]}'\n"
	if err := os.WriteFile(filepath.Join(dir, "artio-connector-produnsigned"), []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ARTIO_CONNECTORS_DIR", dir)
	if _, rc := stdoutOf(t, func() int { return runConnect([]string{"-kinds"}) }); rc != 2 {
		t.Fatalf("-kinds with an unsigned connector under the production config: exit %d, want 2", rc)
	}
	if _, err := os.Stat(ran); err == nil {
		t.Fatal("the unsigned connector was run")
	}
}

// strict-degraded, for a kernel below Linux 6.12, is in the shipped file only
// as a commented example: production's setting stays strict, and the example
// is a value artio-connect reads as strict-degraded.
func TestTheShippedProductionConfigOffersStrictDegradedOnlyAsAComment(t *testing.T) {
	env := readEnvFile(t, productionEnv)
	if env[process.SandboxEnv] != "strict" {
		t.Fatalf("%s = %q; production sets strict", process.SandboxEnv, env[process.SandboxEnv])
	}
	raw, err := os.ReadFile(productionEnv)
	if err != nil {
		t.Fatal(err)
	}
	example := "# " + process.SandboxEnv + "=strict-degraded"
	found := false
	for _, line := range strings.Split(string(raw), "\n") {
		if strings.TrimSpace(line) == example {
			found = true
		}
	}
	if !found {
		t.Fatalf("%s has no commented example %q", productionEnv, example)
	}
	if mode, err := process.ParseSandboxMode("strict-degraded"); err != nil || mode != process.SandboxStrictDegraded {
		t.Fatalf("artio-connect reads strict-degraded as %v (%v)", mode, err)
	}
	if !strings.Contains(string(raw), "Linux 6.12") {
		t.Fatalf("%s does not say strict needs Linux 6.12", productionEnv)
	}
}
