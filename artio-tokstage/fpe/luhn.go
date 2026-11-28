package fpe

import (
	"errors"
	"fmt"
)

// ErrLuhn means the input did not carry a valid Luhn check digit.
//
// This is a hard error rather than a silent pass-through. The check digit is
// recomputed over the ciphertext, so a value whose original check digit was
// wrong cannot be reconstructed on the way back — encrypting it would produce a
// token that decrypts to something other than the input. Refusing is the only
// answer that preserves the round trip; what to do about the bad row is a data
// quality decision for the contract, not for the cipher.
var ErrLuhn = errors.New("fpe: value does not satisfy the Luhn check")

// EncryptLuhn enciphers a Luhn-checked value while keeping it Luhn-valid.
//
// SIN validates via Luhn, as PANs do, and downstream systems check it. A
// tokenized value that fails validation gets rejected by the next system along,
// which defeats the point of preserving the format at all. So the payload — every
// digit but the last — is enciphered, and the check digit is recomputed over the
// result rather than being enciphered itself.
//
// The consequence worth understanding: the check digit carries no ciphertext. It
// is a function of the other digits, so it adds nothing an attacker did not
// already have, and the effective domain is one digit smaller than the field
// looks. A 9-digit SIN encrypts 8 digits; a 16-digit PAN encrypts 15. Both clear
// MinDomain comfortably, but a short Luhn field may not, and this returns
// ErrDomain rather than weakening the guard.
func (f *FF1) EncryptLuhn(tweak []byte, x []uint16) ([]uint16, error) {
	return f.luhn(nil, tweak, x, false)
}

// DecryptLuhn inverts EncryptLuhn.
func (f *FF1) DecryptLuhn(tweak []byte, x []uint16) ([]uint16, error) {
	return f.luhn(nil, tweak, x, true)
}

// EncryptLuhnTo is EncryptLuhn writing into dst; see EncryptTo.
func (f *FF1) EncryptLuhnTo(dst []uint16, tweak []byte, x []uint16) ([]uint16, error) {
	return f.luhn(dst, tweak, x, false)
}

// DecryptLuhnTo is DecryptLuhn writing into dst; see EncryptTo.
func (f *FF1) DecryptLuhnTo(dst []uint16, tweak []byte, x []uint16) ([]uint16, error) {
	return f.luhn(dst, tweak, x, true)
}

func (f *FF1) luhn(dst []uint16, tweak []byte, x []uint16, invert bool) ([]uint16, error) {
	if f.radix != 10 {
		return nil, fmt.Errorf("fpe: Luhn preservation needs radix 10, got %d", f.radix)
	}
	if len(x) < 2 {
		return nil, ErrDomain
	}
	if !LuhnValid(x) {
		return nil, ErrLuhn
	}

	payload := x[:len(x)-1]

	// Room for the check digit too, so the append below does not grow.
	if cap(dst) < len(x) {
		dst = make([]uint16, 0, len(x))
	}
	out, err := f.round(dst, tweak, payload, invert)
	if err != nil {
		return nil, err
	}

	return append(out, luhnCheckOf(out)), nil
}

// LuhnValid reports whether a decimal numeral string satisfies the Luhn check,
// with the check digit in the final position.
func LuhnValid(x []uint16) bool {
	if len(x) < 2 {
		return false
	}
	return luhnSum(x)%10 == 0
}

// LuhnCheck returns the check digit that makes payload a valid Luhn number when
// appended to it.
func LuhnCheck(payload []uint16) uint16 { return luhnCheckOf(payload) }

// luhnCheckOf is LuhnCheck without copying the payload. The check digit will
// sit at position 0 counting from the right, where it is never doubled, so
// summing payload||0 is summing the payload with every position moved up one.
func luhnCheckOf(payload []uint16) uint16 {
	sum := 0
	n := len(payload)
	for i, d := range payload {
		pos := n - i // the position once the check digit occupies zero
		v := int(d)
		if pos%2 == 1 {
			v *= 2
			if v > 9 {
				v -= 9
			}
		}
		sum += v
	}
	return uint16((10 - sum%10) % 10)
}

// luhnSum totals a full numeral string, doubling every second digit from the
// right — that is, the digits at odd positions counting the rightmost as zero.
func luhnSum(x []uint16) int {
	sum := 0
	n := len(x)
	for i, d := range x {
		pos := n - 1 - i
		v := int(d)
		if pos%2 == 1 {
			v *= 2
			if v > 9 {
				v -= 9
			}
		}
		sum += v
	}
	return sum
}
