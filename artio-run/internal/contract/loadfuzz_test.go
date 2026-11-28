package contract

import (
	"os"
	"path/filepath"
	"testing"
)

// FuzzLoadWithCapabilities feeds arbitrary YAML to the contract loader. A
// contract file is untrusted input — it arrives from git, from other tools,
// from hand edits. The loader's contract is an error or a validated
// contract; never a panic, never a stack trace as its public interface.
func FuzzLoadWithCapabilities(f *testing.F) {
	f.Add([]byte("contract: 1\nname: x\nschema:\n  fields: [{name: A, type: long}]\n"))
	f.Add([]byte("contract: 2\nname: \xff\xfe binary junk\n"))
	f.Add([]byte("destination:\n  format: delta\n"))
	f.Add([]byte("tokenization:\n  columns:\n    - name: A\nclass: pci\nmode: fpe\nluhn: true\n"))
	f.Fuzz(func(t *testing.T, body []byte) {
		dir := t.TempDir()
		p := filepath.Join(dir, "c.yaml")
		if err := os.WriteFile(p, body, 0o600); err != nil {
			t.Fatal(err)
		}
		_, _ = LoadWithCapabilities(p, Capabilities{Delta: true, LuhnScan: true})
	})
}
