package hana

import (
	"math/big"
	"testing"

	hdb "github.com/SAP/go-hdb/driver"
)

// go-hdb's own types, put through the renderer.
//
// This is the test the scripted driver could not be: the stub returns
// *big.Rat, because that is what the documentation calls a Decimal. go-hdb
// returns `type Decimal big.Rat` — a named type, which inherits none of
// big.Rat's methods — and before driver.Valuer was consulted this rendered as
// "{{false [2469]} {false [2]}}". Every amount in an SAP system would have
// arrived in the warehouse as struct internals, looking like data.
func TestGoHdbsOwnTypesRenderAsNumbers(t *testing.T) {
	d := hdb.Decimal(*big.NewRat(123450, 100))

	for _, tc := range []struct {
		name string
		in   any
		want string
	}{
		{"Decimal by value", d, "1234.50"},
		{"Decimal by pointer", &d, "1234.50"},
		{"NullDecimal that is set", hdb.NullDecimal{Decimal: &d, Valid: true}, "1234.50"},
		{"NullDecimal that is not", hdb.NullDecimal{Valid: false}, ""},
		{"NullBytes that is set", hdb.NullBytes{Bytes: []byte("abc"), Valid: true}, "abc"},
		{"NullBytes that is not", hdb.NullBytes{Valid: false}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, err := text(tc.in, "DECIMAL", 2)
			if err != nil {
				t.Fatalf("%T: %v", tc.in, err)
			}
			if got != tc.want {
				t.Errorf("%T: got %q, want %q", tc.in, got, tc.want)
			}
		})
	}
}

// A type nobody anticipated must be refused, not rendered. Silently writing a
// Go struct's fields into a warehouse is the failure this whole exercise
// found, and the fallback that allowed it is gone.
func TestAnUnknownTypeIsRefusedRatherThanPrinted(t *testing.T) {
	type somethingNew struct{ A, B int }
	got, err := text(somethingNew{1, 2}, "NVARCHAR", -1)
	if err == nil {
		t.Fatalf("an unrecognised type was rendered as %q", got)
	}
	if got != "" {
		t.Errorf("a refused value still produced %q", got)
	}
}
