package reverse

import (
	"strings"
	"testing"
)

// A file connection whose base path is a UNC share is not a directory on the
// run host on any OS: with nothing stated, clear values are refused there,
// exactly as for any other place the run does not own.
func TestAUNCBasePathIsNeverALocalDirectory(t *testing.T) {
	c, err := load(t, baseContract)
	if err != nil {
		t.Fatal(err)
	}
	for _, conn := range []Connection{
		{Driver: "file", BasePath: `\\server\share\settlement`},
		{Driver: "file", BasePath: `//server/share/settlement`},
		{Driver: "file", BasePath: `\\?\UNC\server\share\settlement`},
		{Driver: "file", BasePath: `/\server\share`},
		{Driver: "file", URL: `file:////server/share/settlement`},
	} {
		where := conn.BasePath + conn.URL
		dec, err := c.Egress(map[string]Connection{"settlement": conn}, "")
		if err != nil {
			t.Fatalf("%s: %v", where, err)
		}
		if dec.Policy != "protected" || !strings.Contains(dec.Source, "not a local directory") {
			t.Errorf("%s: policy %s (%s), want protected by default", where, dec.Policy, dec.Source)
		}
		if c.CheckEgress(dec) == nil {
			t.Errorf("%s: clear values allowed to a UNC share", where)
		}
		if localDir(dec.BaseDir) {
			t.Errorf("%s: localDir is true", where)
		}
	}
}
