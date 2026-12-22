package main

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// writeConnector writes a shell-script connector that leaves a marker file
// whenever it is run, so a test can tell whether it was executed at all.
func writeConnector(t *testing.T, dir, kind, marker string) (path, sum string) {
	t.Helper()
	// touch, and never mind if it fails: on Linux the sandbox denies a
	// connector writes outside its own directory, which a run that was
	// allowed must survive. A refused executable never gets that far.
	body := "#!/bin/sh\ntouch '" + marker + "' 2>/dev/null || true\n" +
		`printf '%s\n' '{"protocol":1,"connectors":[{"kind":"` + kind + `","describe":"allow-list test"}]}'` + "\n"
	path = filepath.Join(dir, "artio-connector-"+kind)
	if runtime.GOOS == "windows" {
		// Only a .exe is a candidate there. The digest check never runs it,
		// so a script under that name is still a fair test of the check.
		path += ".exe"
	}
	if err := os.WriteFile(path, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	h := sha256.Sum256([]byte(body))
	return path, hex.EncodeToString(h[:])
}

func writeAllow(t *testing.T, lines ...string) string {
	t.Helper()
	f := filepath.Join(t.TempDir(), "allow.sha256")
	if err := os.WriteFile(f, []byte(strings.Join(lines, "\n")+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return f
}

func TestAllowListAcceptsListedDigests(t *testing.T) {
	dir := t.TempDir()
	marker := filepath.Join(t.TempDir(), "ran")
	path, sum := writeConnector(t, dir, "allowok", marker)
	// A file that is not a candidate is never run, so it need not be listed.
	if err := os.WriteFile(filepath.Join(dir, "README.md"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	allow := writeAllow(t, "# connectors this host may run", "", sum+"  "+path)
	if err := checkConnectorAllowList(dir, allow); err != nil {
		t.Fatalf("listed connector refused: %v", err)
	}
	// sha256sum's binary-mode marker and an upper-case digest are accepted.
	allow = writeAllow(t, strings.ToUpper(sum)+" *"+path)
	if err := checkConnectorAllowList(dir, allow); err != nil {
		t.Fatalf("sha256sum -b line refused: %v", err)
	}
}

func TestAllowListRefusesUnlistedAndAltered(t *testing.T) {
	dir := t.TempDir()
	marker := filepath.Join(t.TempDir(), "ran")
	listed, sum := writeConnector(t, dir, "allowlisted", marker)
	unlisted, _ := writeConnector(t, dir, "allowstray", marker)

	err := checkConnectorAllowList(dir, writeAllow(t, sum+"  "+listed))
	if err == nil || !strings.Contains(err.Error(), unlisted) || !strings.Contains(err.Error(), "not in the allow-list") {
		t.Fatalf("unlisted connector: %v", err)
	}

	// The right path with the wrong digest: a swapped binary.
	wrong := strings.Repeat("0", 64)
	err = checkConnectorAllowList(dir, writeAllow(t, wrong+"  "+listed, sum+"  "+unlisted))
	if err == nil || !strings.Contains(err.Error(), "expects "+wrong) {
		t.Fatalf("altered connector: %v", err)
	}
}

func TestAllowListRefusesAMalformedFile(t *testing.T) {
	dir := t.TempDir()
	for _, line := range []string{
		"not-a-digest  /x/artio-connector-a",
		strings.Repeat("a", 64) + "  relative/artio-connector-a",
		strings.Repeat("a", 64),
	} {
		if err := checkConnectorAllowList(dir, writeAllow(t, line)); err == nil {
			t.Errorf("%q accepted", line)
		}
	}
	if err := checkConnectorAllowList(dir, filepath.Join(dir, "missing")); err == nil {
		t.Error("a missing allow-list file was accepted")
	}
}

// With the allow-list set, an unlisted executable is never run, not even
// for describe, and nothing from the directory is registered.
func TestAnUnlistedConnectorIsNeverRun(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the test connector is a shell script")
	}
	dir := t.TempDir()
	marker := filepath.Join(t.TempDir(), "ran")
	writeConnector(t, dir, "allowneverrun", marker)
	t.Setenv(connectorsAllowEnv, writeAllow(t, "# empty"))
	if _, _, err := registerExternal(dir, true); err == nil {
		t.Fatal("an unlisted connector was registered")
	}
	if _, err := os.Stat(marker); err == nil {
		t.Fatal("the unlisted connector was executed")
	}

	// Listed, the same kind of executable loads.
	okDir := t.TempDir()
	okMarker := filepath.Join(t.TempDir(), "ran")
	path, sum := writeConnector(t, okDir, "allowloads", okMarker)
	t.Setenv(connectorsAllowEnv, writeAllow(t, sum+"  "+path))
	paths, boxes, err := registerExternal(okDir, true)
	if err != nil || paths["allowloads"] != path {
		t.Fatalf("listed connector: %v %v", paths, err)
	}
	// Each loaded connector comes with the sandbox it runs in.
	if box, ok := boxes["allowloads"]; !ok || box.Mode == "" || box.OS != runtime.GOOS {
		t.Fatalf("listed connector's sandbox: %+v (%v)", box, ok)
	}
}
