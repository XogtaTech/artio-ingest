package fpe

import (
	"math/big"
	// nosemgrep: go.lang.security.audit.crypto.math_random.math-random-used -- test-only: fixed-seed math/rand (NewSource(0x5EED), NewSource(7)) makes reproducible numerals for the fast-path equivalence tests
	"math/rand"
	"testing"
)

type bigInt = big.Int

var key16 = []byte("0123456789abcdef")

// The machine-word Feistel path and the big.Int path must be the same
// function. The published vectors exercise only ten decimal digits and the
// frozen vectors only what the implementation produced before the word path
// existed, so this holds the two paths against each other directly: every
// radix, lengths on both sides of the chunk boundary, random numerals, random
// tweaks, both directions.
func TestFastPathMatchesBigPath(t *testing.T) {
	rng := rand.New(rand.NewSource(0x5EED))
	for _, radix := range []int{2, 7, 10, 16, 36, 62, 100, 256, 1000, 4096, 65536} {
		fast, err := New(key16, radix)
		if err != nil {
			t.Fatal(err)
		}
		slow, err := New(key16, radix)
		if err != nil {
			t.Fatal(err)
		}
		slow.noFast = true

		// Smallest n the domain permits, up to twice the chunk plus a few, so
		// both halves cross from one chunk into two.
		minN := 1
		for d := radix; d < MinDomain; d *= radix {
			minN++
		}
		if minN < 2 {
			minN = 2
		}
		maxN := 2*fast.chunk + 3
		for n := minN; n <= maxN; n++ {
			p := fast.paramsFor(n)
			wantFast := p.v <= fast.chunk
			if p.fast != wantFast {
				t.Fatalf("radix %d n %d: fast=%v, want %v", radix, n, p.fast, wantFast)
			}
			for trial := 0; trial < 12; trial++ {
				x := make([]uint16, n)
				for i := range x {
					x[i] = uint16(rng.Intn(radix))
				}
				tweak := make([]byte, rng.Intn(40))
				rng.Read(tweak)

				ct1, err := fast.Encrypt(tweak, x)
				if err != nil {
					t.Fatalf("radix %d n %d: fast Encrypt: %v", radix, n, err)
				}
				ct2, err := slow.Encrypt(tweak, x)
				if err != nil {
					t.Fatalf("radix %d n %d: slow Encrypt: %v", radix, n, err)
				}
				if !equal(ct1, ct2) {
					t.Fatalf("radix %d n %d tweak %x: encrypt differs\n fast %v\n slow %v",
						radix, n, tweak, ct1, ct2)
				}
				pt1, err := fast.Decrypt(tweak, ct1)
				if err != nil {
					t.Fatalf("radix %d n %d: fast Decrypt: %v", radix, n, err)
				}
				pt2, err := slow.Decrypt(tweak, ct1)
				if err != nil {
					t.Fatalf("radix %d n %d: slow Decrypt: %v", radix, n, err)
				}
				if !equal(pt1, x) || !equal(pt2, x) {
					t.Fatalf("radix %d n %d: decrypt did not round-trip", radix, n)
				}
			}
		}
	}
}

// Both reductions in modBE, against big-integer arithmetic, including moduli
// on either side of the 2^56 switch and values whose high word is non-zero.
func TestModBE(t *testing.T) {
	rng := rand.New(rand.NewSource(7))
	for trial := 0; trial < 2000; trial++ {
		s := make([]byte, 1+rng.Intn(16))
		rng.Read(s)
		var m uint64
		switch trial % 4 {
		case 0:
			m = uint64(1 + rng.Intn(1000)) // tiny: hi can exceed m
		case 1:
			m = 1<<56 - uint64(rng.Intn(1000))
		case 2:
			m = 1<<56 + 1 + uint64(rng.Intn(1000))
		default:
			m = rng.Uint64() | 1<<63
		}
		got := modBE(s, m)
		want := new(bigInt).SetBytes(s)
		want.Mod(want, new(bigInt).SetUint64(m))
		if got != want.Uint64() {
			t.Fatalf("modBE(%x, %d) = %d, want %d", s, m, got, want.Uint64())
		}
	}
}

func TestAddSubMod(t *testing.T) {
	const top = ^uint64(0)
	cases := []struct{ x, y, m uint64 }{
		{top - 1, top - 2, top}, // sum carries out of the word
		{5, 7, 10},              // sum needs one subtraction
		{3, 9, 10},              // subtraction wraps
		{0, 0, 1},               // degenerate
		{1 << 63, 1 << 63, top}, // exactly 2^64
		{top - 1, 1, top},       // sum == m
	}
	for _, c := range cases {
		x, y, m := new(bigInt).SetUint64(c.x), new(bigInt).SetUint64(c.y), new(bigInt).SetUint64(c.m)
		wantAdd := new(bigInt).Add(x, y)
		wantAdd.Mod(wantAdd, m)
		if got := addMod(c.x, c.y, c.m); got != wantAdd.Uint64() {
			t.Errorf("addMod(%d,%d,%d) = %d, want %d", c.x, c.y, c.m, got, wantAdd.Uint64())
		}
		wantSub := new(bigInt).Sub(x, y)
		wantSub.Mod(wantSub, m)
		if got := subMod(c.x, c.y, c.m); got != wantSub.Uint64() {
			t.Errorf("subMod(%d,%d,%d) = %d, want %d", c.x, c.y, c.m, got, wantSub.Uint64())
		}
	}
}

// The reason the word path exists. A PAN-shaped value through EncryptTo with
// a buffer to write into must not touch the heap at all; Encrypt pays exactly
// for the slice it hands back.
func TestEncryptToAllocatesNothing(t *testing.T) {
	if raceDetector {
		t.Skip("sync.Pool drops puts under the race detector; counts are not meaningful")
	}
	f, err := New(key16, 10)
	if err != nil {
		t.Fatal(err)
	}
	tweak := make([]byte, 32)
	for _, n := range []int{9, 16, 19} {
		x := make([]uint16, n)
		for i := range x {
			x[i] = uint16(i % 10)
		}
		dst := make([]uint16, 0, n)
		// Warm the pool and the length cache.
		if _, err := f.EncryptTo(dst, tweak, x); err != nil {
			t.Fatal(err)
		}
		if got := testing.AllocsPerRun(2000, func() {
			if _, err := f.EncryptTo(dst, tweak, x); err != nil {
				t.Fatal(err)
			}
		}); got != 0 {
			t.Errorf("n=%d: EncryptTo allocates %.0f/op, want 0", n, got)
		}
		if got := testing.AllocsPerRun(2000, func() {
			if _, err := f.Encrypt(tweak, x); err != nil {
				t.Fatal(err)
			}
		}); got != 1 {
			t.Errorf("n=%d: Encrypt allocates %.0f/op, want 1 (the result)", n, got)
		}
	}
}

// In place: dst aliasing x must give the same answer as a fresh buffer.
func TestEncryptToInPlace(t *testing.T) {
	f, err := New(key16, 10)
	if err != nil {
		t.Fatal(err)
	}
	tweak := []byte("scope")
	x := []uint16{4, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1}
	want, err := f.Encrypt(tweak, x)
	if err != nil {
		t.Fatal(err)
	}
	got, err := f.EncryptTo(x, tweak, x)
	if err != nil {
		t.Fatal(err)
	}
	if !equal(got, want) || !equal(x, want) {
		t.Fatalf("in-place EncryptTo = %v, want %v (x now %v)", got, want, x)
	}
}

func TestLuhnToKeepsCheckDigit(t *testing.T) {
	f, err := New(key16, 10)
	if err != nil {
		t.Fatal(err)
	}
	tweak := []byte("t")
	// A valid Luhn number: 4111 1111 1111 1111.
	x := []uint16{4, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1}
	a, err := f.EncryptLuhn(tweak, x)
	if err != nil {
		t.Fatal(err)
	}
	dst := make([]uint16, 0, len(x))
	b, err := f.EncryptLuhnTo(dst, tweak, x)
	if err != nil {
		t.Fatal(err)
	}
	if !equal(a, b) || !LuhnValid(b) {
		t.Fatalf("EncryptLuhnTo = %v, EncryptLuhn = %v, valid %v", b, a, LuhnValid(b))
	}
	back, err := f.DecryptLuhnTo(dst, tweak, b)
	if err != nil {
		t.Fatal(err)
	}
	if !equal(back, x) {
		t.Fatalf("DecryptLuhnTo = %v, want %v", back, x)
	}
	if raceDetector {
		return
	}
	if got := testing.AllocsPerRun(1000, func() {
		if _, err := f.EncryptLuhnTo(dst, tweak, x); err != nil {
			t.Fatal(err)
		}
	}); got != 0 {
		t.Errorf("EncryptLuhnTo allocates %.0f/op, want 0", got)
	}
}
