package contract

import (
	"strings"
	"testing"
)

// A contract's name begins the name of every file that its runs write.
func TestANameTooLongForAFileIsRefused(t *testing.T) {
	c := &Contract{Version: 1, Name: strings.Repeat("n", maxNameBytes+1)}
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "name has 151 bytes") {
		t.Fatalf("got %v", err)
	}
	c.Name = c.Name[1:]
	if err := c.Validate(); err != nil && strings.Contains(err.Error(), "name has") {
		t.Fatalf("got %v", err)
	}
	if longest := c.Name + "-20261228T055400.000000000Z-part-00000-00000-0123456789abcdef.parquet"; len(longest) > 240 {
		t.Fatalf("a file's name of %d bytes", len(longest))
	}
}
