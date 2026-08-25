package tokstage

import "testing"

// A mode named mask must never return its input.
//
// MaskKeepLast was compared only against its authored bound of 32, never
// against the value in hand, and the loop keeps a character while
// `alnum-masked <= keep`. On the first character that reads `alnum <= keep`,
// so any keep at or above the number of alphanumerics kept all of them: a
// 16-digit pan under mask_keep_last: 16 came back whole. Masks() still
// reported the column protected, so the lineage facet named it as masked and
// the catalog tag said the same — evidence for something that did not happen.
func TestMaskNeverReturnsTheValueWhole(t *testing.T) {
	const pan = "4111111111111111" // 16 alphanumerics
	for _, keep := range []int{0, 4, 15, 16, 17, 32} {
		c := &column{spec: Column{Mode: ModeMask, MaskKeepLast: keep}}
		got := c.transformText(pan)
		if got == pan {
			t.Errorf("mask_keep_last=%d returned the value unchanged: %q", keep, got)
		}
		if len([]rune(got)) != len([]rune(pan)) {
			t.Errorf("mask_keep_last=%d changed the length: %q", keep, got)
		}
	}
}

// Short values are the same bug with smaller numbers: "AB-12" has four
// alphanumerics, so keep=4 kept every one of them.
func TestMaskOnAValueShorterThanTheKeep(t *testing.T) {
	for _, tc := range []struct{ value string }{{"AB-12"}, {"7"}, {"ab"}} {
		c := &column{spec: Column{Mode: ModeMask, MaskKeepLast: 32}}
		got := c.transformText(tc.value)
		if got == tc.value {
			t.Errorf("%q came back unchanged under a keep larger than itself", tc.value)
		}
	}
}

// What the clamp must not break: a keep below the value's length still keeps
// exactly that many, and separators still survive so the shape reads.
func TestMaskStillKeepsWhatItIsAskedTo(t *testing.T) {
	c := &column{spec: Column{Mode: ModeMask, MaskKeepLast: 4}}
	if got, want := c.transformText("4111111111111111"), "••••••••••••1111"; got != want {
		t.Errorf("keep=4 over a pan: got %q want %q", got, want)
	}
	c = &column{spec: Column{Mode: ModeMask, MaskKeepLast: 2}}
	if got, want := c.transformText("555-1234"), "•••-••34"; got != want {
		t.Errorf("separators must survive: got %q want %q", got, want)
	}
}

// The bound is enforced where the spec arrives, not only where it is authored.
func TestPCIMaskKeepLastRefusedAboveLastFour(t *testing.T) {
	_, err := New(Options{Dataset: "t", Columns: []Column{{
		Name: "card_number", Class: "pci", Mode: ModeMask, MaskKeepLast: 6,
	}}})
	if err == nil {
		t.Fatal("a pci column keeping the last 6 was accepted")
	}

	if _, err := New(Options{Dataset: "t", Columns: []Column{{
		Name: "card_number", Class: "pci", Mode: ModeMask, MaskKeepLast: 4,
	}}}); err != nil {
		t.Fatalf("last-four is truncation and must be allowed: %v", err)
	}
}
