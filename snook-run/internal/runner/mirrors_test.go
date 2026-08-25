package runner

import (
	"testing"
)

// A mirror the contract declares and the extract never hears about is a DR
// copy that exists on paper only.
func TestMirrorsReachTheExtract(t *testing.T) {
	c := unloadContract("fixed")
	c.Destination.Mirrors = []string{"gs://dr/customer", "file:///mnt/vault/customer"}

	argv, _, err := extractArgv(c, "/run/m.json", "/run", Options{})
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	for i, a := range argv {
		if a == "-mirror" && i+1 < len(argv) {
			got = append(got, argv[i+1])
		}
	}
	if len(got) != 2 || got[0] != "gs://dr/customer" ||
		got[1] != "file:///mnt/vault/customer" {
		t.Fatalf("-mirror passed as %v; argv=%v", got, argv)
	}
}

func TestNoMirrorsPassesNoFlag(t *testing.T) {
	argv, _, err := extractArgv(unloadContract("fixed"), "/run/m.json", "/run", Options{})
	if err != nil {
		t.Fatal(err)
	}
	if hasFlag(argv, "-mirror") {
		t.Fatalf("a mirror was passed without one being asked for; argv=%v", argv)
	}
}
