// Package fpe implements FF1 format-preserving encryption from NIST SP 800-38G.
//
// # Why this exists, given that the design rejected FPE
//
// tokenization-design.md rejects FPE as the tokenization function for PANs, and
// that rejection stands: a derived token is reversible by anyone who obtains the
// key, so PAN tokenization remains a random vault-assigned surrogate with an
// HMAC lookup index. Nothing here changes that.
//
// FPE exists for a different job. The Snook ingestion platform tokenizes two
// classes of data: `pci`, which takes the vault path and its irreversible random
// surrogate, and `pii` — phone numbers, SIN, account numbers — where the
// objective is format preservation and statelessness rather than descoping.
// High-cardinality PII would grow the vault without bound, deterministic output
// is what preserves join keys, and downstream format validation has to keep
// passing. That is what FF1 is for, and why it ships in the OSS core while the
// vault does not.
//
// The distinction to hold on to: a vault token is a *pointer* and reveals
// nothing; an FF1 ciphertext is a *ciphertext* and is reversible with the key.
// Anything relying on irreversibility must not use this package.
//
// # Why this is written rather than imported
//
// It ships in the OSS core and is given away, so a dependency whose licence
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
// ~/Desktop/Snook/fips-posture.md.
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
package fpe

import (
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"errors"
	"fmt"
	"math"
	"math/big"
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
			r: make([]byte, aes.BlockSize), tmp: make([]byte, aes.BlockSize),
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
	return f.round(tweak, x, false)
}

// Decrypt is the inverse of Encrypt under the same key, radix and tweak.
func (f *FF1) Decrypt(tweak []byte, x []uint16) ([]uint16, error) {
	return f.round(tweak, x, true)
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
// big.Ints that keep their backing storage. Only the returned slice is fresh,
// because the caller keeps it.
func (f *FF1) round(tweak []byte, x []uint16, invert bool) ([]uint16, error) {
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
	pblk[3] = byte(f.radix >> 16) // [radix]^3, big-endian
	pblk[4] = byte(f.radix >> 8)
	pblk[5] = byte(f.radix)
	pblk[6] = 10
	pblk[7] = byte(u % 256)
	binary.BigEndian.PutUint32(pblk[8:12], uint32(n))
	binary.BigEndian.PutUint32(pblk[12:16], uint32(t))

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
		f.numInto(w.num, src, w)
		w.num.FillBytes(q[numAt:]) // panics if it does not fit; by construction it does

		w.y.SetBytes(f.expand(w, pblk[:], q, p.d))

		m := v
		mod := p.modV
		if step%2 == 0 {
			m = u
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

	// Fresh, because the caller keeps it and the halves go back in the pool.
	res := make([]uint16, 0, n)
	res = append(res, a...)
	return append(res, b...), nil
}

// expand builds S, the d-byte keystream for one round: PRF(P||Q) followed by as
// many CIPH_K(R xor [j]^16) blocks as d requires.
//
// P and Q are MACed in sequence rather than concatenated first. CBC-MAC is
// sequential over blocks, so chaining the two gives the same result as MACing
// the join, without building the joined buffer.
func (f *FF1) expand(w *work, p, q []byte, d int) []byte {
	for i := range w.r {
		w.r[i] = 0
	}
	f.cbcmac(w.r, p, w.tmp)
	f.cbcmac(w.r, q, w.tmp)

	w.s = growBytes(w.s, ((d+15)/16)*16)
	s := append(w.s[:0], w.r...)

	for j := 1; len(s) < d; j++ {
		binary.BigEndian.PutUint64(w.ctr[:8], 0)
		binary.BigEndian.PutUint64(w.ctr[8:], uint64(j))
		for k := range w.blk {
			w.blk[k] = w.r[k] ^ w.ctr[k]
		}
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
func (f *FF1) cbcmac(y, x, tmp []byte) {
	for i := 0; i < len(x); i += aes.BlockSize {
		for j := 0; j < aes.BlockSize; j++ {
			tmp[j] = y[j] ^ x[i+j]
		}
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
func (f *FF1) fold(x []uint16) uint64 {
	var acc uint64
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
			out[i] = uint16(acc % uint64(f.radix))
			acc /= uint64(f.radix)
		}
	}
	// What is left is below radix^i with i < chunk, so it fits a uint64.
	acc := w.quo.Uint64()
	for i > 0 {
		i--
		out[i] = uint16(acc % uint64(f.radix))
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
