package sqlextract

import "testing"

// Parts go beside those of other extracts, in a mirror and at the
// destination, by their names alone.
func TestAPartsNameSaysItsExtract(t *testing.T) {
	for dir, want := range map[string]string{
		"/runs/1/people-1":  "people-1-part-00003.parquet",
		"/runs/1/people-2/": "people-2-part-00003.parquet",
		"/":                 "part-00003.parquet",
	} {
		if got := partName(dir, 3); got != want {
			t.Errorf("%s: %s, want %s", dir, got, want)
		}
	}
}
