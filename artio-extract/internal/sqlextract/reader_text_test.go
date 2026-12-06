package sqlextract

import (
	"math/big"
	"testing"
)

// num stands in for thda/tds's Num: a decimal the driver hands over as its
// own type, which database/sql cannot turn into a string by itself.
type num struct{ r big.Rat }

func (n num) Rat() big.Rat { return n.r }

type label struct{}

func (label) String() string { return "LABEL" }

func TestTextTakesADriversOwnDecimalAtItsColumnsScale(t *testing.T) {
	cases := []struct {
		in    string
		scale int
		want  string
	}{
		{"1234.5", 2, "1234.50"}, // the trailing cent the value alone has lost
		{"0.05", 2, "0.05"},
		{"-7", 2, "-7.00"},
		{"1234.5", -1, "2469/2"}, // no scale known: exact, not rounded
	}
	for _, c := range cases {
		var n num
		n.r.SetString(c.in)
		v := &text{scale: c.scale}
		if err := v.Scan(n); err != nil {
			t.Fatalf("%s: %v", c.in, err)
		}
		if !v.Valid || v.String != c.want {
			t.Errorf("%s at scale %d: got %q (valid %v), want %q", c.in, c.scale, v.String, v.Valid, c.want)
		}
	}
}

func TestTextStillTakesWhatDatabaseSQLConverts(t *testing.T) {
	for _, c := range []struct {
		in   any
		want string
	}{{"abc", "abc"}, {[]byte("xy"), "xy"}, {int64(42), "42"}} {
		v := &text{scale: -1}
		if err := v.Scan(c.in); err != nil || v.String != c.want || !v.Valid {
			t.Errorf("%v: got %q %v %v", c.in, v.String, v.Valid, err)
		}
	}
	v := &text{scale: -1}
	if err := v.Scan(nil); err != nil || v.Valid {
		t.Errorf("NULL: valid %v, err %v", v.Valid, err)
	}
	if err := v.Scan(label{}); err != nil || v.String != "LABEL" {
		t.Errorf("a Stringer: got %q, %v", v.String, err)
	}
	if err := v.Scan(struct{}{}); err == nil {
		t.Error("a value with no text form was taken")
	}
}
