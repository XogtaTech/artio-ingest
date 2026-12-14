package runner

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// A child's secrets leave as NAME_FILE naming a file only this user can read
// (checked by the same secretenv.ReadFile the children use, which on Windows
// reads the access control list), and the files go when the step is over.
func TestChildSecretsAreHandedOverAsOwnerOnlyFiles(t *testing.T) {
	base := []string{"PATH=/bin", "PARQ_DSN=inherited", "PUSHPARQ_CATALOG_PROPS_FILE=/inherited", "HOME=/h"}
	extra := []string{"PARQ_DSN=postgres://u:pw@db/x", "PUSHPARQ_CATALOG_PROPS=s3.secret-access-key=k", "TRACEPARENT=00-x"}
	env, cleanup, err := stepEnv(base, extra)
	if err != nil {
		t.Fatal(err)
	}
	got := map[string]string{}
	for _, kv := range env {
		name, value, _ := strings.Cut(kv, "=")
		if _, dup := got[name]; dup {
			t.Fatalf("%s is set twice in %v", name, env)
		}
		got[name] = value
	}
	for _, name := range []string{"PARQ_DSN", "PUSHPARQ_CATALOG_PROPS"} {
		if _, ok := got[name]; ok {
			t.Errorf("%s reached the child as a variable", name)
		}
	}
	if got["PATH"] != "/bin" || got["HOME"] != "/h" || got["TRACEPARENT"] != "00-x" {
		t.Errorf("non-secrets did not pass through: %v", env)
	}
	for name, want := range map[string]string{
		"PARQ_DSN":               "postgres://u:pw@db/x",
		"PUSHPARQ_CATALOG_PROPS": "s3.secret-access-key=k",
	} {
		path := got[name+"_FILE"]
		if path == "" || path == "/inherited" {
			t.Fatalf("%s_FILE = %q", name, path)
		}
		b, err := secretenv.ReadFile(path)
		if err != nil {
			t.Fatalf("%s: the child would refuse its file: %v", name, err)
		}
		if string(b) != want {
			t.Fatalf("%s: file holds %q, want %q", name, b, want)
		}
	}
	dir := filepath.Dir(got["PARQ_DSN_FILE"])
	cleanup()
	if _, err := os.Stat(dir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("%s outlived cleanup: %v", dir, err)
	}
}

// No secret, no directory.
func TestAStepWithoutSecretsWritesNothing(t *testing.T) {
	env, cleanup, err := secretFileEnv([]string{"A=1"})
	defer cleanup()
	if err != nil || len(env) != 1 || env[0] != "A=1" {
		t.Fatalf("%v %v", env, err)
	}
}
