package secretenv

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func secretFile(t *testing.T, value string, mode os.FileMode) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "secret")
	if err := os.WriteFile(p, []byte(value), mode); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(p, mode); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestStrictByDefault(t *testing.T) {
	cases := []struct {
		name           string
		env            MapEnv
		allow, require bool
		want           bool
	}{
		{"nothing set", MapEnv{}, false, false, true},
		{"allow flag", MapEnv{}, true, false, false},
		{"allow env", MapEnv{AllowEnvVar: "1"}, false, false, false},
		{"allow env yes", MapEnv{AllowEnvVar: "yes"}, false, false, false},
		{"allow env off", MapEnv{AllowEnvVar: "0"}, false, false, true},
		{"require flag alone", MapEnv{}, false, true, true},
		{"require env alone", MapEnv{RequireFilesVar: "1"}, false, false, true},
		{"require env 0 does not opt out", MapEnv{RequireFilesVar: "0"}, false, false, true},
		{"require flag beats allow flag", MapEnv{}, true, true, true},
		{"require env beats allow env", MapEnv{AllowEnvVar: "1", RequireFilesVar: "1"}, false, false, true},
		{"require env beats allow flag", MapEnv{RequireFilesVar: "true"}, true, false, true},
	}
	for _, c := range cases {
		got, err := Strict(c.env, c.allow, c.require)
		if err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		if got != c.want {
			t.Errorf("%s: strict = %v, want %v", c.name, got, c.want)
		}
	}
}

func TestUnrecognisableSwitchIsAnError(t *testing.T) {
	for _, name := range []string{AllowEnvVar, RequireFilesVar} {
		strict, err := Strict(MapEnv{name: "maybe"}, false, false)
		if err == nil || !strings.Contains(err.Error(), name) {
			t.Errorf("%s=maybe: err = %v, want one naming %s", name, err, name)
		}
		if !strict {
			t.Errorf("%s=maybe: an error must still leave the mode strict", name)
		}
	}
}

func TestDefaultRefusesTheVariable(t *testing.T) {
	_, _, err := Load(MapEnv{"DB_PASSWORD": "hunter2"}, "DB_PASSWORD", true)
	if !errors.Is(err, ErrEnvRefused) {
		t.Fatalf("err = %v, want ErrEnvRefused", err)
	}
	msg := err.Error()
	for _, want := range []string{"DB_PASSWORD is set", "DB_PASSWORD_FILE", "-" + AllowEnvFlag, AllowEnvVar + "=1"} {
		if !strings.Contains(msg, want) {
			t.Errorf("refusal %q does not mention %q", msg, want)
		}
	}
	if strings.Contains(msg, "hunter2") {
		t.Errorf("refusal carries the value: %q", msg)
	}
}

func TestOptInAllowsWithOneWarning(t *testing.T) {
	t.Setenv("DB_PASSWORD", "hunter2")
	t.Setenv(AllowEnvVar, "1")
	var out bytes.Buffer
	old := WarnOut
	WarnOut = &out
	t.Cleanup(func() { WarnOut = old; modeSet = false })
	if err := Configure(false, false); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 3; i++ {
		v, err := Get("DB_PASSWORD")
		if err != nil || v != "hunter2" {
			t.Fatalf("Get = %q, %v", v, err)
		}
	}
	if n := strings.Count(out.String(), "warning:"); n != 1 {
		t.Errorf("%d warnings, want exactly one: %q", n, out.String())
	}
	if !strings.Contains(out.String(), "DB_PASSWORD_FILE") || strings.Contains(out.String(), "hunter2") {
		t.Errorf("warning %q should name DB_PASSWORD_FILE and never the value", out.String())
	}
}

func TestOptInByFlag(t *testing.T) {
	t.Setenv("API_TOKEN", "abc")
	t.Cleanup(func() { modeSet = false })
	var out bytes.Buffer
	old := WarnOut
	WarnOut = &out
	t.Cleanup(func() { WarnOut = old })
	if err := Configure(true, false); err != nil {
		t.Fatal(err)
	}
	if v, err := Get("API_TOKEN"); err != nil || v != "abc" {
		t.Fatalf("Get = %q, %v", v, err)
	}
	if err := Configure(true, true); err != nil {
		t.Fatal(err)
	}
	if _, err := Get("API_TOKEN"); !errors.Is(err, ErrEnvRefused) {
		t.Fatalf("with -require-secret-files too, err = %v, want ErrEnvRefused", err)
	}
}

func TestFileWins(t *testing.T) {
	p := secretFile(t, "s3cret\n", 0o400)
	for _, strict := range []bool{true, false} {
		b, src, err := Load(MapEnv{"DB_PASSWORD_FILE": p}, "DB_PASSWORD", strict)
		if err != nil || string(b) != "s3cret" || src != File {
			t.Fatalf("strict=%v: Load = %q, %s, %v", strict, b, src, err)
		}
	}
	// Under the default the variable is refused while the file beside it in
	// another deployment is read: the file is what wins.
	t.Setenv("DB_PASSWORD_FILE", p)
	t.Cleanup(func() { modeSet = false })
	if err := Configure(false, false); err != nil {
		t.Fatal(err)
	}
	if v, err := Get("DB_PASSWORD"); err != nil || v != "s3cret" {
		t.Fatalf("Get = %q, %v", v, err)
	}
}

func TestBothIsRefused(t *testing.T) {
	p := secretFile(t, "a", 0o600)
	for _, strict := range []bool{true, false} {
		_, _, err := Load(MapEnv{"K": "b", "K_FILE": p}, "K", strict)
		if !errors.Is(err, ErrBoth) {
			t.Errorf("strict=%v: err = %v, want ErrBoth", strict, err)
		}
	}
}

func TestLooseFileRefused(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("no mode bits; secretenv_windows_test.go checks the ACL")
	}
	p := secretFile(t, "a", 0o644)
	if _, _, err := Load(MapEnv{"K_FILE": p}, "K", true); !errors.Is(err, ErrPermissions) {
		t.Fatalf("err = %v, want ErrPermissions", err)
	}
}

func TestUnsetIsNotAnError(t *testing.T) {
	b, src, err := Load(MapEnv{}, "K", true)
	if err != nil || b != nil || src != Unset {
		t.Fatalf("Load = %q, %s, %v", b, src, err)
	}
}
