package layout

import (
	"strings"
	"testing"
)

const simple = `[
  {"name": "first_name", "start": 1,  "end": 10},
  {"name": "last_name",  "start": 11, "end": 30}
]`

func TestPositionsBecomeWidths(t *testing.T) {
	fields, err := Parse(simple)
	if err != nil {
		t.Fatal(err)
	}
	if got := fields[0].Len(); got != 10 {
		t.Errorf("1-10 is %d bytes, want 10", got)
	}
	// Inclusive on both ends: 11 to 30 is twenty bytes, not nineteen. An
	// off-by-one here shifts every field after it.
	if got := fields[1].Len(); got != 20 {
		t.Errorf("11-30 is %d bytes, want 20", got)
	}
}

func TestGapsBecomeFiller(t *testing.T) {
	// Ten unnamed bytes in the middle. The record is still that wide, and
	// dropping them would shift everything after.
	fields, err := Parse(`[
      {"name": "a", "start": 1,  "end": 10},
      {"name": "b", "start": 21, "end": 30}
    ]`)
	if err != nil {
		t.Fatal(err)
	}
	cb := Copybook(fields, "REC")
	if !strings.Contains(cb, "FILLER-1          PIC X(10)") {
		t.Errorf("the gap did not become filler:\n%s", cb)
	}
	if !strings.Contains(cb, "PIC X(10).") {
		t.Errorf("field widths missing:\n%s", cb)
	}
}

func TestOverlapIsRefused(t *testing.T) {
	// One byte in two columns is a mistake in the layout, not a file shape.
	_, err := Parse(`[
      {"name": "a", "start": 1, "end": 10},
      {"name": "b", "start": 8, "end": 20}
    ]`)
	if err == nil {
		t.Fatal("overlapping fields were accepted")
	}
	if !strings.Contains(err.Error(), "inside") {
		t.Errorf("error should say what overlaps: %v", err)
	}
}

func TestOutOfOrderIsSorted(t *testing.T) {
	fields, err := Parse(`[
      {"name": "b", "start": 11, "end": 30},
      {"name": "a", "start": 1,  "end": 10}
    ]`)
	if err != nil {
		t.Fatal(err)
	}
	if fields[0].Name != "a" {
		t.Errorf("fields not in position order: %v", fields)
	}
}

func TestBadPositionsAreNamed(t *testing.T) {
	for _, tc := range []struct{ spec, want string }{
		{`[{"name":"a","start":0,"end":5}]`, "1-based"},
		{`[{"name":"a","start":5,"end":2}]`, "before it starts"},
		{`[{"name":"","start":1,"end":5}]`, "no name"},
		{`[{"name":"a","start":1,"end":5},{"name":"A","start":6,"end":9}]`, "twice"},
		{`[]`, "no fields"},
	} {
		_, err := Parse(tc.spec)
		if err == nil {
			t.Errorf("%s was accepted", tc.spec)
			continue
		}
		if !strings.Contains(err.Error(), tc.want) {
			t.Errorf("error for %s is %q, want it to mention %q", tc.spec, err, tc.want)
		}
	}
}

func TestNamesAreMadeSafeForCopybook(t *testing.T) {
	fields, err := Parse(`[{"name":"first name","start":1,"end":5},
                          {"name":"9lives","start":6,"end":9}]`)
	if err != nil {
		t.Fatal(err)
	}
	cb := Copybook(fields, "rec")
	if !strings.Contains(cb, "FIRST-NAME") {
		t.Errorf("spaces not handled:\n%s", cb)
	}
	if !strings.Contains(cb, "F-9LIVES") {
		t.Errorf("a name starting with a digit is not a valid item name:\n%s", cb)
	}
}
