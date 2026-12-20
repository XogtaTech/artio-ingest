// Package fpe implements FF1 format-preserving encryption from NIST SP 800-38G.
//
// # Why this exists, given that the design rejected FPE
//
// tokenization-design.md rejects FPE as the tokenization function for PANs, and
// that rejection stands: a derived token is reversible by anyone who obtains the
// key, so PAN tokenization remains a random vault-assigned surrogate with an
// HMAC lookup index. Nothing here changes that.
//
// FPE exists for a different job. The Artio Ingest ingestion platform tokenizes two
// classes of data: `pci`, which takes the vault path and its irreversible random
// surrogate, and `pii` — phone numbers, SIN, account numbers — where the
// objective is format preservation and statelessness rather than descoping.
// High-cardinality PII would grow the vault without bound, deterministic output
// is what preserves join keys, and downstream format validation has to keep
// passing. That is what FF1 is for, and why it ships inside the ingest tool,
// where it needs no other service, while the vault is a service of its own.
//
// The distinction to hold on to: a vault token is a *pointer* and reveals
// nothing; an FF1 ciphertext is a *ciphertext* and is reversible with the key.
// Anything relying on irreversibility must not use this package.
//
// # Why this is written rather than imported
//
// It ships in every build of the ingest tool, so a dependency whose licence
// could complicate that is a liability. FF1 is also small enough to own: a
// CBC-MAC PRF and a ten-round Feistel network over AES, which is less code than
// the machinery required to vendor and track someone else's.
//
// # FIPS status
//
// FF1 is an approved mode: SP 800-38G specifies it, and the draft Rev 1 carries
// it forward after FF3 was broken by the Durak-Vaudenay attack and revised to
// FF3-1. Choosing FF1 over FF3 is deliberate.
//
// Dedicated CAVP testing for format-preserving encryption has historically not
// been available. The established pathway is to CAVP-validate the underlying AES
// and then vendor-affirm conformance to SP 800-38G — which is open to an
// implementation written from scratch, because the affirmation is about
// conformance to the specification, and the known-answer vectors in ff1_test.go
// are what evidences it. Verify the current ACVP position before repeating any
// of this to a customer; NIST adds algorithms over time.
//
// What this package does not do is decide whether the running build is
// validated. That is a property of the build and its operational environment,
// not of this source, and FIPSValidated exists so nothing has to guess. See
// the platform FIPS posture document (fips-posture.md, kept with the design
// documents outside this repository).
//
// # What this is not
//
// Not safe on small domains. SP 800-38G requires radix^n >= 1,000,000 and this
// package enforces it. The requirement is not bureaucratic: FPE on a small
// domain is a permutation an attacker can enumerate.
//
// Not a substitute for the vault. FF1 output is reversible with the key. Nothing
// that needs irreversibility — anything descoping-critical — may use it.
//
// # Cost
//
// A tokenized extract spends nearly all of its time in this package: measured
// against an untokenized run of the same 400k rows, FF1 is roughly sixteen times
// the cost of the extract around it, and the format-preserving wrapper in
// tokstage accounts for about 4% of that. So the work here is arranged to keep
// allocation off the per-value path — see round() — because at 179 allocations
// per value the encryption contended on the allocator well before it contended
// on cores, and parallelism cannot fix what the allocator is serialising.
//
// The second pass took it from eleven allocations a value to none: the Feistel
// arithmetic runs on machine words whenever the halves fit one (every PAN, SIN
// and phone number does), the CBC-MAC XORs a block at a time, and EncryptTo
// writes into the caller's buffer. What remains is the AES itself, which is
// hardware on every platform this ships to.
package fpe

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"fmt"
	"math"
	"math/big"
	"math/bits"
	"sync"
)

// rounds is the Feistel round count. SP 800-38G fixes it at 10 for FF1; it is
// not a tuning parameter and reducing it breaks the security argument.
const rounds = 10

// MinDomain is the smallest permitted domain size. SP 800-38G requires
// radix^minlen >= 1,000,000 — for decimal digits that means at least six.
//
// This matters more than it looks for PAN-shaped data. Encrypting only the
// middle digits of a 16-digit PAN while preserving a 6-digit BIN and the last
// four leaves exactly six digits, which sits precisely on this floor. Preserving
// any more structure than that puts the domain below it, and the call fails
// rather than producing a weak permutation.
const MinDomain = 1_000_000

var (
	// ErrRadix means the radix is outside the range SP 800-38G permits.
	ErrRadix = errors.New("fpe: radix must be between 2 and 65536")

	// ErrDomain means radix^n is below MinDomain. The input is too short to
	// encrypt safely at this radix.
	ErrDomain = errors.New("fpe: domain too small, radix^len must be at least 1000000")

	// ErrNumeral means an input numeral is not less than the radix.
	ErrNumeral = errors.New("fpe: numeral out of range for radix")

	// ErrKeySize means the key was not a valid AES key length.
	ErrKeySize = errors.New("fpe: key must be 16, 24 or 32 bytes")
)

// FF1 is a configured cipher: one key, one radix. It is safe for concurrent use;
// no cryptographic state is carried between calls, and the tweak is supplied per
// call because tweak scope is a per-column contract decision rather than a
// property of the key. See tweak.go.
//
// The scratch pool and the length cache are state, but neither is secret and
// neither affects the output: they exist so that encrypting the second value
// costs no allocations that encrypting the first one already paid for. Both are
// concurrency-safe, and the big.Int values in the cache are written once and
// only ever read afterwards — big.Int's arithmetic never mutates its operands.
type FF1 struct {
	block cipher.Block
	radix uint32

	rbig *big.Int // radix, for the modular arithmetic

	// A numeral string converts to and from a big.Int a chunk at a time rather
	// than a numeral at a time: chunk is the most numerals whose value still
	// fits a uint64, so the inner loop is integer multiply-add and only the
	// carry between chunks touches big.Int. At radix 10 that is 19 numerals,
	// which covers every value this platform tokenizes in a single chunk.
	chunk int
	cpow  uint64   // radix^chunk
	cbig  *big.Int // radix^chunk

	lengths sync.Map  // int(n) -> *params
	pool    sync.Pool // *work

	// noFast disables the machine-word Feistel path so a test can hold the
	// two arithmetic paths against each other. Never set outside tests.
	noFast bool
}

// params are the round constants for one input length. They depend only on the
// radix and n, so computing them per call meant four big.Int exponentiations
// for every value in the column.
type params struct {
	u, v int
	bLen int
	d    int
	modU *big.Int
	modV *big.Int
	err  error // domain check for this length, computed once

	// fast is set when the longer half fits a single chunk, so radix^v fits
	// a uint64 and every quantity the Feistel round manipulates — NUM of a
	// half, the round output y reduced modulo radix^m, their sum — is a
	// machine word. That is every value this platform tokenizes: a 19-digit
	// PAN splits into halves of 9 and 10, and radix 36 fits twelve
	// characters a half. The big.Int path remains for anything longer, and
	// TestFastPathMatchesBigPath holds the two against each other.
	//
	// Before this, each round's modular add cost a heap allocation inside
	// math/big (ten of the eleven allocations per value) and roughly a
	// quarter of the CPU time, which at a million values a second is the
	// allocator being asked to keep up with the cipher.
	fast           bool
	modU64, modV64 uint64
}

// work is the scratch for one call, rented from the pool and returned at the
// end. Nothing in it survives the call, so the buffers may hold cleartext
// numerals between uses; that is the same window the value itself occupies and
// the pool never leaves the process.
type work struct {
	h1, h2 []uint16 // the two Feistel halves, swapped rather than reallocated
	q      []byte
	s      []byte
	r      []byte // 16 bytes: the PRF output, then the keystream seed
	r0     []byte // 16 bytes: the CBC-MAC chaining value over the fixed prefix
	tmp    []byte // 16 bytes: CBC-MAC scratch
	blk    []byte // 16 bytes
	enc    []byte // 16 bytes
	ctr    []byte // 16 bytes

	y, c, num, quo, rem *big.Int
}

// New returns an FF1 cipher over the given radix.
//
// The key is used to construct an AES block cipher and is not retained: callers
// holding key material from core/keys can pass the locked slice directly and
// destroy it afterwards without affecting this value.
// A failed power-on self-test makes this return ErrSelfTest and hand back
// nothing: a module in an error state offers no services. See selftest.go.
func New(key []byte, radix int) (*FF1, error) {
	if selfTestErr != nil {
		return nil, selfTestErr
	}
	return newUnchecked(key, radix)
}

// newUnchecked is New without the self-test gate, for use by the self-test
// itself. Nothing else should call it.
func newUnchecked(key []byte, radix int) (*FF1, error) {
	switch len(key) {
	case 16, 24, 32:
	default:
		return nil, ErrKeySize
	}
	if radix < 2 || radix > 65536 {
		return nil, ErrRadix
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, fmt.Errorf("fpe: %w", err)
	}
	f := &FF1{block: block, radix: uint32(radix), rbig: big.NewInt(int64(radix))}

	// The largest k with radix^k <= MaxUint64, so a chunk never overflows.
	f.chunk, f.cpow = 1, uint64(radix)
	for {
		next, ok := mulNoOverflow(f.cpow, uint64(radix))
		if !ok {
			break
		}
		f.chunk, f.cpow = f.chunk+1, next
	}
	f.cbig = new(big.Int).SetUint64(f.cpow)

	f.pool.New = func() any {
		return &work{
			r: make([]byte, aes.BlockSize), r0: make([]byte, aes.BlockSize),
			tmp: make([]byte, aes.BlockSize),
			blk: make([]byte, aes.BlockSize), enc: make([]byte, aes.BlockSize),
			ctr: make([]byte, aes.BlockSize),
			y:   new(big.Int), c: new(big.Int), num: new(big.Int),
			quo: new(big.Int), rem: new(big.Int),
		}
	}
	return f, nil
}

func mulNoOverflow(a, b uint64) (uint64, bool) {
	if a > math.MaxUint64/b {
		return 0, false
	}
	return a * b, true
}

// Radix reports the radix this cipher was constructed for.
func (f *FF1) Radix() int { return int(f.radix) }

// Encrypt enciphers x under the given tweak, returning a slice of the same
// length over the same alphabet.
//
// The tweak is not a key and is not secret. It scopes determinism: the same
// value under a different tweak enciphers differently, which is how cross-dataset
// linkage becomes an explicit choice rather than an accident.
func (f *FF1) Encrypt(tweak []byte, x []uint16) ([]uint16, error) {
	return f.round(nil, tweak, x, false)
}

// Decrypt is the inverse of Encrypt under the same key, radix and tweak.
func (f *FF1) Decrypt(tweak []byte, x []uint16) ([]uint16, error) {
	return f.round(nil, tweak, x, true)
}

// EncryptTo is Encrypt writing its result into dst, which is grown if it
// cannot hold len(x) numerals. With a dst of sufficient capacity the call
// allocates nothing, which is what lets a column loop reuse one buffer for
// every value. dst may be x itself: the halves are copied out before anything
// is written back.
func (f *FF1) EncryptTo(dst []uint16, tweak []byte, x []uint16) ([]uint16, error) {
	return f.round(dst, tweak, x, false)
}

// DecryptTo is Decrypt writing into dst; see EncryptTo.
func (f *FF1) DecryptTo(dst []uint16, tweak []byte, x []uint16) ([]uint16, error) {
	return f.round(dst, tweak, x, true)
}

// paramsFor returns the round constants for an input of length n, computing
// them the first time that length is seen.
func (f *FF1) paramsFor(n int) *params {
	if v, ok := f.lengths.Load(n); ok {
		return v.(*params)
	}
	p := &params{u: n / 2}
	p.v = n - p.u

	// bLen is the byte width of NUM_radix of a half. SP 800-38G writes this as
	// ceil(ceil(v * log2(radix)) / 8); computing it through big.Int rather than
	// floating-point log2 avoids a rounding error at exact powers of two, where
	// the float form can land a byte wide.
	maxHalf := new(big.Int).Exp(f.rbig, big.NewInt(int64(p.v)), nil)
	p.bLen = (new(big.Int).Sub(maxHalf, big.NewInt(1)).BitLen() + 7) / 8
	p.d = 4*((p.bLen+3)/4) + 4
	p.modU = new(big.Int).Exp(f.rbig, big.NewInt(int64(p.u)), nil)
	p.modV = new(big.Int).Exp(f.rbig, big.NewInt(int64(p.v)), nil)

	// v >= u, so if radix^v fits a word both moduli do. chunk is by
	// construction the largest k with radix^k <= MaxUint64.
	if !f.noFast && p.v <= f.chunk {
		p.fast = true
		p.modU64 = f.pow64(p.u)
		p.modV64 = f.pow64(p.v)
	}

	// radix^n >= MinDomain, computed without overflowing for long inputs.
	switch {
	case n < 2:
		p.err = ErrDomain
	default:
		domain := new(big.Int).Exp(f.rbig, big.NewInt(int64(n)), nil)
		if domain.Cmp(big.NewInt(MinDomain)) < 0 {
			p.err = fmt.Errorf("%w: %d^%d", ErrDomain, f.radix, n)
		}
	}

	actual, _ := f.lengths.LoadOrStore(n, p)
	return actual.(*params)
}

// round runs the Feistel network in either direction. Encryption and decryption
// differ in three places — the round order, which half feeds Q, and the sign of
// the modular step — and keeping them in one function keeps those three in view
// of each other. Splitting them invites the classic bug where a change lands on
// one side only.
//
// Everything the ten rounds touch is rented once from the pool: the two halves
// swap buffers instead of being reallocated, Q is built once and only its last
// bLen+1 bytes are rewritten per round, and the numeral conversions write into
// big.Ints that keep their backing storage. The result goes into dst, or into
// a fresh slice when dst cannot hold it, because the caller keeps it and the
// halves go back in the pool.
//
// When the halves fit a machine word (params.fast) the round arithmetic runs
// on uint64 and touches no big.Int at all; the two paths compute the same
// function and TestFastPathMatchesBigPath holds them together.
func (f *FF1) round(dst []uint16, tweak []byte, x []uint16, invert bool) ([]uint16, error) {
	n := len(x)
	p := f.paramsFor(n)
	if p.err != nil {
		return nil, p.err
	}
	for _, dg := range x {
		if uint32(dg) >= f.radix {
			return nil, fmt.Errorf("%w: %d >= %d", ErrNumeral, dg, f.radix)
		}
	}

	t := len(tweak)
	// P carries n and t in 32 bits each (SP 800-38G 6.2 step 5). Longer
	// would wrap and two different inputs would share a P.
	if uint64(n) > math.MaxUint32 || uint64(t) > math.MaxUint32 {
		return nil, fmt.Errorf("%w: input or tweak longer than 2^32-1", ErrDomain)
	}
	u, v := p.u, p.v

	w := f.pool.Get().(*work)
	defer f.pool.Put(w)

	// Both halves get room for the longer one, so either can hold either half
	// as they swap.
	w.h1 = growU16(w.h1, v)
	w.h2 = growU16(w.h2, v)
	a, b := w.h1[:u], w.h2[:v]
	copy(a, x[:u])
	copy(b, x[u:])

	// P is one block and fixed for the whole call.
	var pblk [16]byte
	pblk[0], pblk[1], pblk[2] = 1, 2, 1
	// #nosec G115 -- SP 800-38G P block, [radix]^3 high byte: New refuses radix > 65536, so radix>>16 is 0 or 1
	pblk[3] = byte(f.radix >> 16) // [radix]^3, big-endian
	pblk[4] = byte(f.radix >> 8)  // #nosec G115 -- SP 800-38G P block, [radix]^3 middle byte: byte() keeps bits 8-15 of radix, the truncation the encoding asks for
	pblk[5] = byte(f.radix)       // #nosec G115 -- SP 800-38G P block, [radix]^3 low byte: byte() keeps bits 0-7 of radix, the truncation the encoding asks for
	pblk[6] = 10
	pblk[7] = byte(u % 256)                            // #nosec G115 -- SP 800-38G P block, [u mod 256]^1: u is a non-negative split length, so u % 256 is 0..255
	binary.BigEndian.PutUint32(pblk[8:12], uint32(n))  // #nosec G115 -- n <= MaxUint32: the ErrDomain check on n and t above returns before P is built
	binary.BigEndian.PutUint32(pblk[12:16], uint32(t)) // #nosec G115 -- t <= MaxUint32: the ErrDomain check on n and t above returns before P is built

	// (-t - bLen - 1) mod 16, kept non-negative.
	pad := ((-t-p.bLen-1)%16 + 16) % 16

	// Q is tweak || 0^pad || [step] || NUM(src). Only the last bLen+1 bytes
	// change between rounds, so the prefix is written once.
	qLen := t + pad + 1 + p.bLen
	w.q = growBytes(w.q, qLen)
	q := w.q[:qLen]
	copy(q, tweak)
	for i := t; i < t+pad; i++ {
		q[i] = 0
	}
	stepAt := t + pad
	numAt := stepAt + 1

	// PRF(P || Q) is a CBC-MAC, and only the last block of Q — [step] and
	// NUM(src) — changes between rounds whenever bLen + 1 fits a block. The
	// chaining value over P and the rest of Q is therefore the same in all
	// ten rounds and is computed once here; each round then costs one block
	// call for the MAC instead of one per 16 bytes of tweak. This is the same
	// function SP 800-38G defines, evaluated with the common prefix shared.
	tail := q[qLen-aes.BlockSize:]
	prefixed := p.bLen+1 <= aes.BlockSize
	if prefixed {
		clear(w.r0)
		f.cbcmac(w.r0, pblk[:], w.tmp)
		f.cbcmac(w.r0, q[:qLen-aes.BlockSize], w.tmp)
	}
	prf := func() []byte {
		if prefixed {
			copy(w.r, w.r0)
			f.cbcmac(w.r, tail, w.tmp)
		} else {
			clear(w.r)
			f.cbcmac(w.r, pblk[:], w.tmp)
			f.cbcmac(w.r, q, w.tmp)
		}
		return f.expand(w, p.d)
	}

	for i := 0; i < rounds; i++ {
		step := i
		if invert {
			step = rounds - 1 - i
		}

		// Encryption feeds B into the round function and decryption feeds A:
		// the halves have already been swapped by the time decryption runs, so
		// this is the same value in both directions.
		src := b
		if invert {
			src = a
		}

		q[stepAt] = byte(step)

		m := v
		if step%2 == 0 {
			m = u
		}

		if p.fast {
			// NUM(src) as a word, written big-endian into the bLen bytes
			// that end Q; it fits because bLen covers radix^v - 1 and
			// len(src) <= v.
			putBE(q[numAt:], f.fold(src))
			s := prf()

			mod := p.modV64
			if step%2 == 0 {
				mod = p.modU64
			}
			y := modBE(s, mod)
			if invert {
				out := b[:m]
				f.strWord(out, subMod(f.fold(b), y, mod))
				a, b = out, a
			} else {
				out := a[:m]
				f.strWord(out, addMod(f.fold(a), y, mod))
				a, b = b, out
			}
			continue
		}

		f.numInto(w.num, src, w)
		w.num.FillBytes(q[numAt:]) // panics if it does not fit; by construction it does

		w.y.SetBytes(prf())

		mod := p.modV
		if step%2 == 0 {
			mod = p.modU
		}

		if invert {
			w.c.Sub(f.numInto(w.c, b, w), w.y)
		} else {
			w.c.Add(f.numInto(w.c, a, w), w.y)
		}
		w.c.Mod(w.c, mod) // big.Int.Mod is Euclidean, so this is non-negative.

		// The half just consumed is dead, so the output is written into its
		// buffer and the two are swapped. Encryption consumed A into c;
		// decryption consumed B.
		if invert {
			out := b[:m]
			f.strInto(out, w.c, w)
			a, b = out, a
		} else {
			out := a[:m]
			f.strInto(out, w.c, w)
			a, b = b, out
		}
	}

	// Copied out, because the caller keeps it and the halves go back in the
	// pool. dst may alias x: a and b live in the pool's buffers, so the copy
	// reads nothing the append overwrites.
	if cap(dst) < n {
		dst = make([]uint16, 0, n)
	}
	res := append(dst[:0], a...)
	return append(res, b...), nil
}

// pow64 is radix^k for k <= chunk, which cannot overflow by chunk's definition.
func (f *FF1) pow64(k int) uint64 {
	v := uint64(1)
	for i := 0; i < k; i++ {
		v *= uint64(f.radix)
	}
	return v
}

// putBE writes v big-endian into all of dst, zero-padded on the left. The
// caller guarantees v < 256^len(dst).
func putBE(dst []byte, v uint64) {
	for i := len(dst) - 1; i >= 0; i-- {
		dst[i] = byte(v)
		v >>= 8
	}
}

// modBE is NUM(s) mod m for a big-endian byte string of any length — the
// round output y reduced modulo radix^m without ever holding y itself, which
// at d = 16 is a 128-bit quantity.
//
// Below 2^56 the running value times 256 plus a byte still fits a word. Above
// it the product is taken in two words and reduced with a 128-by-64 division;
// hi is reduced first so the division's precondition (hi < m) holds whatever
// m is.
func modBE(s []byte, m uint64) uint64 {
	var acc uint64
	if m <= 1<<56 {
		for _, c := range s {
			acc = (acc<<8 | uint64(c)) % m
		}
		return acc
	}
	for _, c := range s {
		hi, lo := bits.Mul64(acc, 256)
		lo, carry := bits.Add64(lo, uint64(c), 0)
		hi += carry
		acc = bits.Rem64(hi%m, lo, m)
	}
	return acc
}

// addMod is (x + y) mod m for x, y < m, without the sum ever overflowing: a
// carry out means the true sum is 2^64 + lo, and subtracting m from that
// wraps back to exactly the right residue.
func addMod(x, y, m uint64) uint64 {
	lo, carry := bits.Add64(x, y, 0)
	if carry != 0 || lo >= m {
		lo -= m
	}
	return lo
}

// subMod is (x - y) mod m for x, y < m, kept non-negative like big.Int.Mod.
func subMod(x, y, m uint64) uint64 {
	if x >= y {
		return x - y
	}
	return x + (m - y)
}

// strWord is STR^m_radix for a value that fits a word: v written as len(out)
// numerals, zero-padded on the left.
//
// Radix 10 is spelled out so the division is by a constant, which the
// compiler turns into a multiply; a division by a variable radix is the
// slowest instruction in the whole round.
func (f *FF1) strWord(out []uint16, v uint64) {
	if f.radix == 10 {
		for i := len(out) - 1; i >= 0; i-- {
			out[i] = uint16(v % 10)
			v /= 10
		}
		return
	}
	r := uint64(f.radix)
	for i := len(out) - 1; i >= 0; i-- {
		out[i] = uint16(v % r) // #nosec G115 -- a numeral is reduced mod radix and radix <= 65536 (checked in New), so it fits uint16
		v /= r
	}
}

// expand builds S, the d-byte keystream for one round, from the PRF output
// already in w.r: R followed by as many CIPH_K(R xor [j]^16) blocks as d
// requires.
//
// The PRF itself is computed by the caller, which MACs P and Q in sequence
// rather than concatenating them: CBC-MAC is sequential over blocks, so
// chaining the two gives the same result as MACing the join.
func (f *FF1) expand(w *work, d int) []byte {
	w.s = growBytes(w.s, ((d+15)/16)*16)
	s := append(w.s[:0], w.r...)

	for j := 1; len(s) < d; j++ {
		binary.BigEndian.PutUint64(w.ctr[:8], 0)
		binary.BigEndian.PutUint64(w.ctr[8:], uint64(j))
		subtle.XORBytes(w.blk, w.r, w.ctr)
		f.block.Encrypt(w.enc, w.blk)
		s = append(s, w.enc...)
	}
	w.s = s
	return s[:d]
}

// cbcmac continues a CBC-MAC over x, carrying and updating the chaining value
// y. With y zeroed beforehand this is PRF as SP 800-38G defines it. The input is
// always block-aligned by construction: P is 16 bytes and Q is padded to a
// multiple of 16.
//
// The XOR goes through crypto/subtle, which does it a word (or a vector) at a
// time. As a byte loop it was the single hottest line in the cipher: a fifth
// of an encryption's time, more than the AES block calls it feeds.
func (f *FF1) cbcmac(y, x, tmp []byte) {
	for i := 0; i < len(x); i += aes.BlockSize {
		subtle.XORBytes(tmp, y, x[i:i+aes.BlockSize])
		f.block.Encrypt(y, tmp)
	}
}

// numInto is NUM_radix: the numeral string read as a big-endian integer, into a
// caller-supplied big.Int so the storage is reused.
//
// Numerals are folded into a uint64 a chunk at a time and only the carry
// touches big.Int. The short leading chunk is taken first, which leaves every
// later chunk exactly f.chunk wide and its multiplier a constant.
func (f *FF1) numInto(z *big.Int, x []uint16, w *work) *big.Int {
	z.SetInt64(0)
	i := 0
	if r := len(x) % f.chunk; r > 0 {
		z.SetUint64(f.fold(x[:r]))
		i = r
	}
	for ; i < len(x); i += f.chunk {
		z.Mul(z, f.cbig)
		z.Add(z, w.rem.SetUint64(f.fold(x[i:i+f.chunk])))
	}
	return z
}

// fold reads up to chunk numerals as a single uint64.
//
// Radix 10 is spelled out so the multiply is by a constant: decimal is what
// nearly every value through this package is, and the general form costs a
// variable multiply per numeral.
func (f *FF1) fold(x []uint16) uint64 {
	var acc uint64
	if f.radix == 10 {
		for _, d := range x {
			acc = acc*10 + uint64(d)
		}
		return acc
	}
	for _, d := range x {
		acc = acc*uint64(f.radix) + uint64(d)
	}
	return acc
}

// strInto is STR^m_radix: an integer written as len(out) numerals, zero-padded
// on the left, into a caller-supplied slice.
//
// The inverse of numInto and chunked the same way: one big.Int division yields
// chunk numerals, which are then peeled off with integer arithmetic.
func (f *FF1) strInto(out []uint16, v *big.Int, w *work) {
	w.quo.Set(v)
	i := len(out)
	for i >= f.chunk {
		w.quo.QuoRem(w.quo, f.cbig, w.rem)
		acc := w.rem.Uint64()
		for j := 0; j < f.chunk; j++ {
			i--
			out[i] = uint16(acc % uint64(f.radix)) // #nosec G115 -- acc % radix < radix, and New refuses radix > 65536, so each numeral is at most 65535
			acc /= uint64(f.radix)
		}
	}
	// What is left is below radix^i with i < chunk, so it fits a uint64.
	acc := w.quo.Uint64()
	for i > 0 {
		i--
		out[i] = uint16(acc % uint64(f.radix)) // #nosec G115 -- acc % radix < radix, and New refuses radix > 65536, so each numeral is at most 65535
		acc /= uint64(f.radix)
	}
}

func growBytes(b []byte, n int) []byte {
	if cap(b) >= n {
		return b[:cap(b)]
	}
	return make([]byte, n)
}

func growU16(b []uint16, n int) []uint16 {
	if cap(b) >= n {
		return b[:cap(b)]
	}
	return make([]uint16, n)
}
