// Package tokstage is the inline tokenization stage: the point where a
// contract's declared protection is actually applied to values.
//
// It runs inside the streaming pass of the extract, ahead of the Parquet
// writer, because secure-ingestion-design.md §4.1 requires that cleartext
// "exists solely in the in-flight streaming window — never on disk, never in a
// spill file". Applying it after the file is written would protect the copy
// that leaves and leave the copy that stays.
//
// Two modes, and the split is the commercial one (§8.1):
//
//   - fpe — FF1 format-preserving encryption, embedded, stateless, keyed from
//     the environment or OpenBao. Ships in the OSS core with no dependency on
//     any paid component, which is why the cipher lives in this repository
//     rather than in the vault's.
//   - vault-token — a random token minted by snook-custody, the paid add-on.
//     Not implemented here yet; a contract asking for it fails the run rather
//     than quietly passing the value through, because a column the contract
//     says is protected must never reach the destination unprotected.
package tokstage

import (
	"fmt"
	"math"
	"sort"
	"strings"
	"sync"
	"unicode"

	"github.com/XogtaTech/snook-tokstage/fpe"
)

// Modes, matching the contract's tokenization block.
const (
	ModeFPE        = "fpe"
	ModeVaultToken = "vault-token"
	ModeNone       = "none"
)

// Column is one column's declared protection, as the contract states it.
type Column struct {
	Name       string
	Class      string // pci | pii
	Mode       string // fpe | vault-token | none
	TweakScope string // column | dataset | shared
}

// Stats is what the run manifest records about this stage.
type Stats struct {
	FPEColumns   []string `json:"fpe_columns,omitempty"`
	ValuesTokens int64    `json:"values_tokenized"`
	ValuesEmpty  int64    `json:"values_empty"`
}

type column struct {
	spec   Column
	tweak  []byte
	scope  fpe.Scope
	digits *fpe.FF1 // radix 10
	alnum  *fpe.FF1 // radix 36
}

// Stage applies a contract's tokenization block to values as they stream past.
//
// Safe for concurrent use: the parallel extract runs one writer per partition
// against a single stage, so the counters and the per-column tallies are shared
// state. The ciphers themselves are read-only after New.
type Stage struct {
	dataset string
	cols    map[string]*column

	mu    sync.Mutex
	stats Stats
}

// New builds a stage for one dataset. key is the FPE key material; it is
// required only if some column asks for fpe.
//
// Column names are matched case-insensitively, because the contract names
// source columns and engines disagree about case.
func New(dataset string, cols []Column, key []byte) (*Stage, error) {
	s := &Stage{dataset: dataset, cols: map[string]*column{}}
	for _, spec := range cols {
		if spec.Name == "" {
			return nil, fmt.Errorf("tokstage: a tokenization column has no name")
		}
		switch spec.Mode {
		case ModeNone, "":
			// Classified and deliberately not protected. Nothing to do, and
			// recording it would overstate what happened.
			continue
		case ModeVaultToken:
			return nil, fmt.Errorf(
				"tokstage: column %q asks for vault-token, which needs snook-custody "+
					"(the paid vault add-on) and is not wired in yet. Refusing to run "+
					"rather than write it in the clear", spec.Name)
		case ModeFPE:
		default:
			return nil, fmt.Errorf("tokstage: column %q has unknown mode %q",
				spec.Name, spec.Mode)
		}

		if len(key) == 0 {
			return nil, fmt.Errorf(
				"tokstage: column %q asks for fpe but no key was supplied", spec.Name)
		}
		scopeName := spec.TweakScope
		if scopeName == "" {
			// The narrowest scope. Linkage across columns or datasets is an
			// opt-in per §4.2, and defaulting wider would make it accidental.
			scopeName = string(fpe.ScopeColumn)
		}
		scope, err := fpe.ParseScope(scopeName)
		if err != nil {
			return nil, fmt.Errorf("tokstage: column %q: %w", spec.Name, err)
		}
		tweak, err := fpe.TweakSpec{
			Scope: scope, Dataset: dataset, Column: spec.Name,
		}.Tweak()
		if err != nil {
			return nil, fmt.Errorf("tokstage: column %q: %w", spec.Name, err)
		}
		d10, err := fpe.New(key, 10)
		if err != nil {
			return nil, fmt.Errorf("tokstage: column %q: %w", spec.Name, err)
		}
		d36, err := fpe.New(key, 36)
		if err != nil {
			return nil, fmt.Errorf("tokstage: column %q: %w", spec.Name, err)
		}
		s.cols[strings.ToUpper(spec.Name)] = &column{
			spec: spec, tweak: tweak, scope: scope, digits: d10, alnum: d36,
		}
		s.stats.FPEColumns = append(s.stats.FPEColumns, spec.Name)
	}
	sort.Strings(s.stats.FPEColumns)
	return s, nil
}

// Protects reports whether this column's values are transformed.
func (s *Stage) Protects(name string) bool {
	if s == nil {
		return false
	}
	_, ok := s.cols[strings.ToUpper(name)]
	return ok
}

// Any reports whether the stage transforms anything at all.
func (s *Stage) Any() bool { return s != nil && len(s.cols) > 0 }

// Apply returns the protected form of one value. A column the contract does not
// name is returned unchanged.
func (s *Stage) Apply(name, value string) (string, error) {
	if s == nil {
		return value, nil
	}
	c, ok := s.cols[strings.ToUpper(name)]
	if !ok {
		return value, nil
	}
	if value == "" {
		s.mu.Lock()
		s.stats.ValuesEmpty++
		s.mu.Unlock()
		return value, nil
	}
	// Outside the lock: encryption is the expensive part and the ciphers are
	// read-only, so holding the mutex across it would serialise every
	// partition of a parallel extract behind one column.
	out, err := c.encrypt(value)
	if err != nil {
		return "", fmt.Errorf("tokstage: column %s: %w", name, err)
	}
	s.mu.Lock()
	s.stats.ValuesTokens++
	s.mu.Unlock()
	return out, nil
}

// Names are the columns this stage transforms.
func (s *Stage) Names() []string {
	if s == nil {
		return nil
	}
	return append([]string(nil), s.stats.FPEColumns...)
}

// Stats returns what to record in the manifest.
func (s *Stage) Stats() Stats {
	if s == nil {
		return Stats{}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	out := s.stats
	out.FPEColumns = append([]string(nil), s.stats.FPEColumns...)
	return out
}

// encrypt format-preserves: the alphanumeric characters are encrypted as one
// string and everything else — the dashes in a SIN, the @ in an address — is
// left exactly where it was, so downstream format validation keeps passing.
//
// The radix follows the payload: all digits stays in the digits, anything else
// uses base 36. Mixing them would map a digit-only value into letters and break
// the format this mode exists to preserve.
func (c *column) encrypt(value string) (string, error) {
	runes := []rune(value)
	var (
		pos   []int
		vals  []uint16
		upper []bool
		radix = 10
	)
	for i, r := range runes {
		switch {
		case r >= '0' && r <= '9':
			pos = append(pos, i)
			vals = append(vals, uint16(r-'0'))
			upper = append(upper, false)
		case unicode.IsLetter(r) && r < 128:
			lower := unicode.ToLower(r)
			if lower < 'a' || lower > 'z' {
				continue // outside the alphabet; treat as a separator
			}
			pos = append(pos, i)
			vals = append(vals, uint16(lower-'a')+10)
			upper = append(upper, unicode.IsUpper(r))
			radix = 36
		}
	}
	if len(vals) == 0 {
		// Nothing encryptable — punctuation only. Left alone rather than
		// failed: there is nothing here to disclose.
		return value, nil
	}
	if radix == 10 {
		// Recheck: a value that looked like digits stays base 10.
		for _, v := range vals {
			if v > 9 {
				radix = 36
				break
			}
		}
	}
	if err := checkDomain(radix, len(vals)); err != nil {
		return "", err
	}

	cipher := c.digits
	if radix == 36 {
		cipher = c.alnum
	}
	enc, err := cipher.Encrypt(c.tweak, vals)
	if err != nil {
		return "", err
	}
	for k, i := range pos {
		v := enc[k]
		var r rune
		if v < 10 {
			r = rune('0' + v)
		} else {
			r = rune('a' + (v - 10))
			if upper[k] {
				r = unicode.ToUpper(r)
			}
		}
		runes[i] = r
	}
	return string(runes), nil
}

// checkDomain enforces FF1's minimum domain size. A three-letter name has 46656
// possible values, which is a lookup table rather than a cipher — so this fails
// the run rather than producing something that only looks encrypted.
func checkDomain(radix, length int) error {
	domain := math.Pow(float64(radix), float64(length))
	if domain < float64(fpe.MinDomain) {
		return fmt.Errorf(
			"only %d encryptable characters at radix %d gives a domain of %.0f, "+
				"below FF1's minimum of %d — too small to encrypt safely (SP 800-38G). "+
				"Set this column's mode to none, or protect it another way",
			length, radix, domain, fpe.MinDomain)
	}
	return nil
}
