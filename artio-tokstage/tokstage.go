// Package tokstage is the inline tokenization stage: the point where a
// contract's declared protection is actually applied to values.
//
// It runs inside the streaming pass of the extract, ahead of the Parquet
// writer, because secure-ingestion-design.md §4.1 requires that cleartext
// "exists solely in the in-flight streaming window — never on disk, never in a
// spill file". Applying it after the file is written would protect the copy
// that leaves and leave the copy that stays.
//
// A column's mode (Column.Mode) is one of five protections, or none:
//
//   - fpe — FF1 format-preserving encryption, embedded and stateless, under a
//     key the caller supplies. It has no dependency on any other component,
//     which is why the cipher lives in this repository rather than the vault's.
//     Luhn optionally keeps a card number's check digit valid.
//   - vault-token — a random token minted by artio-custody, through the Vault
//     interface (tokclient implements it). Without a vault a column asking for
//     it fails the run rather than passing the value through in the clear.
//   - encrypt — sealed under the record's subject's key by Artio Keyring,
//     through the KeyVault interface, so erasing a subject's key erases the
//     value. It names its subject column and type and states its determinism;
//     with no keyring it fails the run unless on_unavailable is skip.
//   - pseudonymize — a keyed HMAC surrogate, its key derived from the master
//     key under the column's tweak scope.
//   - mask — the value with all but MaskKeepLast trailing characters masked;
//     a pci column keeps at most the last four.
//   - none — classified and deliberately left as it is.
//
// A column that asks for a mode this stage cannot apply fails the run; no
// mode is ever replaced by another, because a column the contract says is
// protected must never reach the destination unprotected.
package tokstage

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"hash"
	"math"
	"runtime"
	"sort"
	"strings"
	"sync"
	"unicode"

	"github.com/xogtatech/artio-ingest/artio-tokstage/fpe"
)

// Vault mints tokens for card numbers. tokclient implements it; the interface
// keeps this package free of the transport and lets a test stand in.
type Vault interface {
	Tokenize(ctx context.Context, values []string) ([]string, error)
}

// KeyVault seals values under their subjects' keys.
//
// An interface rather than an import so that this package does not depend on
// Artio Keyring, and so that an estate running something else in that role can supply
// it. Positional: values[i] is sealed under subjects[i], and the answer keeps
// that order.
//
// It takes the data rather than returning a key, which is the point. A key
// fetched into this process would sit in its heap for the length of a run and
// land in any core dump taken meanwhile; a value sent to the vault leaves
// nothing behind. The vault unwraps, seals, and zeroes inside one request.
type KeyVault interface {
	Encrypt(ctx context.Context, subjects, values []string, determinism string) ([]string, error)
}

// Modes, matching the contract's tokenization block.
// FPEKeyLen is the only FF1 key length tokstage accepts: AES-256.
const FPEKeyLen = 32

const (
	ModeFPE          = "fpe"
	ModeVaultToken   = "vault-token"
	ModeEncrypt      = "encrypt"
	ModePseudonymize = "pseudonymize"
	ModeMask         = "mask"

	// PCIMaskKeepMax mirrors the contract's bound: truncation of a pan is
	// last-four, and more than that is publishing most of a card number.
	PCIMaskKeepMax = 4
	ModeNone       = "none"
)

// Column is one column's declared protection, as the contract states it.
// Field tags matter: this struct is also the wire format the runner hands
// artio-extract as -tokenize JSON.
type Column struct {
	Name       string `json:"name"`
	Class      string `json:"class"` // pci | pii
	Mode       string `json:"mode"`  // fpe | vault-token | encrypt | pseudonymize | mask | none
	TweakScope string `json:"tweak_scope,omitempty"`

	// Luhn keeps the value's check digit valid across encryption: the digits
	// but the last are enciphered, and the check digit is recomputed over the
	// result. For columns downstream systems Luhn-validate — SIN, card
	// numbers carried as fpe rather than vault tokens. Digit-only values;
	// anything else is refused rather than silently passing through.
	Luhn bool `json:"luhn,omitempty"`

	// MaskKeepLast applies to mask mode: how many trailing alphanumeric
	// characters survive unmasked (separators never count). Zero masks the
	// whole value — the honest default, since a field chosen for masking is
	// by declaration one nobody downstream needs to read.
	MaskKeepLast int `json:"mask_keep_last,omitempty"`

	// SubjectColumn names the column carrying the subject this record belongs
	// to, for encrypt mode. The key is the subject's rather than the column's,
	// which is what makes per-subject erasure possible and what makes this a
	// required field rather than an inferred one.
	//
	// It must carry an identifier the estate can resolve to a person. Where
	// each system mints its own, the same person holds two keys — which
	// Artio Keyring handles by merging them later, not by pretending it did not
	// happen.
	SubjectColumn string `json:"subject_column,omitempty"`

	// SubjectType namespaces the identifier. Without it, patient 7 and
	// customer 7 share one key, and erasing either reports having erased both.
	SubjectType string `json:"subject_type,omitempty"`

	// Determinism is "none" or "subject". It decides whether equality survives
	// on the column, so the contract states it rather than inheriting a
	// default that quietly forecloses a join — or quietly permits one that
	// splits a person in two once their identities merge.
	Determinism string `json:"determinism,omitempty"`

	// OnUnavailable is "fail" or "skip", for encrypt only.
	//
	// vault-token has no equivalent because the two are not the same kind of
	// obligation: a PAN must be protected, so a contract wanting something
	// weaker has to declare a downgrade and name who accepted it. Erasability
	// is a capability an estate opts into, under no equivalent mandate, so a
	// key-vault outage need not fail a nightly load.
	//
	// What it never does is substitute another mode. Falling back to fpe would
	// swap in a different security property that nobody chose.
	OnUnavailable string `json:"on_unavailable,omitempty"`
}

// Stats is what the run manifest records about this stage.
type Stats struct {
	FPEColumns   []string `json:"fpe_columns,omitempty"`
	VaultColumns []string `json:"vault_columns,omitempty"`

	// PseudonymizeColumns and MaskColumns record the text-protection modes.
	// A manifest is evidence: which columns got WHICH operator is the answer
	// to "how was this field protected", and "tokenized" no longer covers it.
	PseudonymizeColumns []string `json:"pseudonymize_columns,omitempty"`
	MaskColumns         []string `json:"mask_columns,omitempty"`
	EncryptColumns      []string `json:"encrypt_columns,omitempty"`

	// ValuesEncrypted counts values enciphered under a subject's key — the
	// ones an erasure claim covers.
	ValuesEncrypted int64 `json:"values_encrypted,omitempty"`

	ValuesTokens int64 `json:"values_tokenized"`
	ValuesEmpty  int64 `json:"values_empty"`

	// ValuesSent counts values put on the wire to the vault. Distinct from
	// ValuesTokens because a vault round trip is the expensive part.
	//
	// This field used to be called values_minted, which was wrong in a way
	// that mattered: on a 10M-row card file with a million distinct cards it
	// reported ten million minted, when the vault assigned one million tokens
	// and read nine million it already held. A manifest is evidence, and
	// "minted" is a claim about what the vault did rather than about what we
	// sent it.
	ValuesSent int64 `json:"values_sent,omitempty"`

	// VaultMinted and VaultLookedUp are the vault's own accounting: how many
	// values got a newly assigned surrogate, and how many resolved to one that
	// already existed. They differ by more than an order of magnitude in cost,
	// so a first load and a reload of the same file are not the same event and
	// the manifest should not describe them identically.
	//
	// Only meaningful when VaultReported is true. The gateway's interactive
	// route deliberately reports nothing, and a reload of an already-loaded
	// file legitimately mints zero — so the flag is what separates those two,
	// which a zero on its own cannot.
	VaultMinted   int64 `json:"values_minted,omitempty"`
	VaultLookedUp int64 `json:"values_looked_up,omitempty"`
	VaultReported bool  `json:"vault_reported,omitempty"`
}

// VaultReporter is a vault client that can say how much of its work was
// assignment and how much was lookup. Optional: a client that cannot tell —
// or an endpoint that will not say — leaves the manifest silent on the split
// rather than guessing at it.
type VaultReporter interface {
	VaultCounts() (minted, lookedUp int64, reported bool)
}

type column struct {
	spec   Column
	tweak  []byte
	pkey   []byte // derived MAC key for pseudonymize columns
	scope  fpe.Scope
	digits *fpe.FF1 // radix 10
	alnum  *fpe.FF1 // radix 36
	vault  Vault    // set for vault-token columns instead of the ciphers
	keys   KeyVault // set for encrypt columns
}

// Stage applies a contract's tokenization block to values as they stream past.
//
// Safe for concurrent use: the parallel extract runs one writer per partition
// against a single stage, so the counters and the per-column tallies are shared
// state. The ciphers themselves are read-only after New.
type Stage struct {
	dataset string
	cols    map[string]*column
	workers int

	mu    sync.Mutex
	stats Stats
}

// Options configure a stage. Key is required only if some column asks for fpe,
// and Vault only if some column asks for vault-token.
type Options struct {
	// Dataset names the contract, which is what a dataset-scoped tweak is
	// scoped to.
	Dataset string
	Columns []Column
	Key     []byte
	Vault   Vault

	// KeyVault issues per-subject data encryption keys, for encrypt columns.
	// A different service from Vault, in a different network zone, with its
	// own capacity — which is why its concurrency is budgeted separately by
	// the caller rather than shared with the tokenizing vault's.
	KeyVault KeyVault

	// Workers bounds the FPE fan-out within one batch. Zero takes the default.
	//
	// This is a budget the operator sets, not a number to maximise. The whole
	// premise is that the job runs on the source system — a database host, a
	// mainframe LPAR — rather than on a cluster we asked them to build, so
	// taking every core on that box is the one behaviour that would make the
	// product unwelcome where it is meant to run.
	Workers int
}

// DefaultWorkers is the FPE fan-out when a contract does not name one.
//
// Four rather than every core. Measured against a single worker, four returns
// most of the available speedup and the curve is flat well before the core
// count — so the cores past this point buy little, and on a production source
// system they are not ours to spend.
const DefaultWorkers = 2

// minPerWorker is the smallest slice of a column worth handing to its own
// goroutine. A value costs on the order of a microsecond to encipher, so a
// worker holding fewer than this spends a visible fraction of its life being
// scheduled rather than working.
const minPerWorker = 1024

// New builds a stage for one dataset.
//
// Column names are matched case-insensitively, because the contract names
// source columns and engines disagree about case.
func New(o Options) (*Stage, error) {
	dataset, cols, key, vault, keys := o.Dataset, o.Columns, o.Key, o.Vault, o.KeyVault
	workers := o.Workers
	if workers <= 0 {
		workers = DefaultWorkers
	}
	if n := runtime.GOMAXPROCS(0); workers > n {
		workers = n
	}
	s := &Stage{dataset: dataset, cols: map[string]*column{}, workers: workers}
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
			if vault == nil {
				// The contract says this column is protected. Without a vault
				// it cannot be, and writing it as it stands would put card
				// numbers in a lakehouse under a document claiming otherwise.
				return nil, fmt.Errorf(
					"tokstage: column %q asks for vault-token, which needs a "+
						"licensed artio-custody endpoint. Refusing to run rather "+
						"than write it in the clear", spec.Name)
			}
			if spec.Luhn {
				// A token replaces the value wholesale; there is no payload to
				// keep a check digit valid over. Asking for both is a contract
				// mistake, caught now rather than ignored until run time.
				return nil, fmt.Errorf(
					"tokstage: column %q: luhn applies to fpe only — a vault "+
						"token replaces the value and cannot preserve its check digit",
					spec.Name)
			}
			s.cols[strings.ToUpper(spec.Name)] = &column{spec: spec, vault: vault}
			s.stats.VaultColumns = append(s.stats.VaultColumns, spec.Name)
			continue
		case ModeEncrypt:
			if spec.SubjectColumn == "" {
				return nil, fmt.Errorf(
					"tokstage: column %q asks for encrypt but names no subject_column; "+
						"the key is a person's, so the contract has to say whose",
					spec.Name)
			}
			if spec.SubjectType == "" {
				return nil, fmt.Errorf(
					"tokstage: column %q asks for encrypt but names no subject_type; "+
						"without it two systems numbering people from one collide, and "+
						"erasing either reports having erased both", spec.Name)
			}
			switch spec.Determinism {
			case "none", "subject":
			case "":
				return nil, fmt.Errorf(
					"tokstage: column %q asks for encrypt but does not state "+
						"determinism; %q forecloses joins on this column and %q "+
						"permits them at the cost of splitting a person once their "+
						"identities merge. The contract has to choose",
					spec.Name, "none", "subject")
			default:
				return nil, fmt.Errorf(
					"tokstage: column %q: determinism %q is not none or subject",
					spec.Name, spec.Determinism)
			}
			switch spec.OnUnavailable {
			case "", "fail", "skip":
			default:
				return nil, fmt.Errorf(
					"tokstage: column %q: on_unavailable %q is not fail or skip",
					spec.Name, spec.OnUnavailable)
			}
			if keys == nil && spec.OnUnavailable != "skip" {
				// Unlike vault-token this is not an absolute refusal: a
				// contract may declare that a key-vault outage should not stop
				// the load. It has to declare it, though — the default is to
				// stop rather than to write a column the contract called
				// protected in the clear.
				return nil, fmt.Errorf(
					"tokstage: column %q asks for encrypt, which needs a keyring "+
						"endpoint. Refusing to run rather than write it in the "+
						"clear; declare on_unavailable: skip if a key-vault outage "+
						"should not stop this load", spec.Name)
			}
			if keys == nil {
				// Declared skippable, and skipped. Not recorded as protected,
				// because it was not.
				continue
			}
			s.cols[strings.ToUpper(spec.Name)] = &column{spec: spec, keys: keys}
			s.stats.EncryptColumns = append(s.stats.EncryptColumns, spec.Name)
			continue
		case ModePseudonymize, ModeMask:
			if spec.Mode == ModePseudonymize && len(key) == 0 {
				return nil, fmt.Errorf(
					"tokstage: column %q asks for pseudonymize but no key was supplied",
					spec.Name)
			}
			if spec.MaskKeepLast < 0 || spec.MaskKeepLast > 32 {
				return nil, fmt.Errorf(
					"tokstage: column %q: mask_keep_last %d out of range (0-32)",
					spec.Name, spec.MaskKeepLast)
			}
			// Checked here as well as in the contract, because this stage is
			// handed a spec rather than trusting one: a pci column keeping
			// more than the last four is not truncation.
			if spec.Mode == ModeMask && spec.Class == "pci" &&
				spec.MaskKeepLast > PCIMaskKeepMax {
				return nil, fmt.Errorf(
					"tokstage: column %q: mask_keep_last %d on a pci column keeps "+
						"more than the last %d, which is not truncation",
					spec.Name, spec.MaskKeepLast, PCIMaskKeepMax)
			}
			// Pseudonymize derives its per-scope key from the same tweak
			// machinery fpe uses, so a shared scope means the same surrogate
			// everywhere — the linkage decision the contract already makes.
			// Mask needs neither key nor tweak.
			if spec.Mode == ModeMask {
				s.cols[strings.ToUpper(spec.Name)] = &column{spec: spec}
				s.stats.MaskColumns = append(s.stats.MaskColumns, spec.Name)
				continue
			}
			scopeName := spec.TweakScope
			if scopeName == "" {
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
			// Derive the column's MAC key from the master key under its
			// tweak, so the master key itself is never the HMAC key and a
			// shared scope shares surrogates exactly as widely as fpe would
			// share ciphertexts.
			mac := hmac.New(sha256.New, key)
			mac.Write(tweak)
			s.cols[strings.ToUpper(spec.Name)] = &column{spec: spec, pkey: mac.Sum(nil)}
			s.stats.PseudonymizeColumns = append(s.stats.PseudonymizeColumns, spec.Name)
			continue
		case ModeFPE:
		default:
			return nil, fmt.Errorf("tokstage: column %q has unknown mode %q",
				spec.Name, spec.Mode)
		}

		if len(key) == 0 {
			return nil, fmt.Errorf(
				"tokstage: column %q asks for fpe but no key was supplied", spec.Name)
		}
		// AES-256 only. A token is meant to outlive the pipeline that made it,
		// and against a quantum search a 128-bit key keeps about 64 bits of
		// strength where a 256-bit key keeps 128. The FF1 primitive still takes
		// 16 and 24 bytes, for the NIST vectors.
		if len(key) != FPEKeyLen {
			return nil, fmt.Errorf(
				"tokstage: column %q: the fpe key is %d bytes; it must be %d (AES-256)",
				spec.Name, len(key), FPEKeyLen)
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
	sort.Strings(s.stats.VaultColumns)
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

// Apply returns the protected form of one value.
//
// A thin wrapper over ApplyColumn so there is one implementation rather than
// two that can disagree — and so a vault-token column, which has no local
// cipher, cannot reach a code path that assumes one.
func (s *Stage) Apply(name, value string) (string, error) {
	out, err := s.ApplyColumn(name, []string{value}, []bool{true})
	if err != nil {
		return "", err
	}
	return out[0], nil
}

// Names are the columns this stage transforms.
func (s *Stage) Names() []string {
	if s == nil {
		return nil
	}
	out := append([]string(nil), s.stats.FPEColumns...)
	out = append(out, s.stats.VaultColumns...)
	out = append(out, s.stats.EncryptColumns...)
	out = append(out, s.stats.PseudonymizeColumns...)
	return append(out, s.stats.MaskColumns...)
}

// ApplyColumn protects a whole column at once.
//
// Column-at-a-time rather than value-at-a-time because the vault's interface is
// a batch: §4.1 windows values client-side and resolves them in one request, so
// a per-value call would be one HTTP round trip per card. FPE does not care —
// it maps locally — but one entry point for both keeps the caller from having
// to know which mode it is holding.
//
// present marks the non-null values. A null stays null: there is nothing to
// protect and nothing to disclose.
func (s *Stage) ApplyColumn(name string, values []string, present []bool) ([]string, error) {
	return s.ApplyColumnCtx(context.Background(), name, values, present)
}

// ApplyColumnCtx is ApplyColumn with a deadline. The vault round trip honours
// ctx cancellation; FPE columns never touch the network and ignore it. A
// caller that has no deadline of its own can use ApplyColumn, which is this
// with background context.
func (s *Stage) ApplyColumnCtx(ctx context.Context, name string, values []string, present []bool) ([]string, error) {
	if s == nil {
		return values, nil
	}
	c, ok := s.cols[strings.ToUpper(name)]
	if !ok {
		return values, nil
	}
	out := make([]string, len(values))
	copy(out, values)

	// The rows this call actually has to protect.
	idx := make([]int, 0, len(values))
	raw := make([]string, 0, len(values))
	var empty int64
	for i := range values {
		if present != nil && !present[i] {
			continue
		}
		if values[i] == "" {
			empty++
			continue
		}
		idx = append(idx, i)
		raw = append(raw, values[i])
	}
	if empty > 0 {
		s.mu.Lock()
		s.stats.ValuesEmpty += empty
		s.mu.Unlock()
	}
	if len(idx) == 0 {
		return out, nil
	}

	if c.keys != nil {
		// Encrypt needs the subject each value belongs to, which this entry
		// point does not have. Refused rather than silently written in the
		// clear, and named so the caller knows which method to use.
		return nil, fmt.Errorf(
			"tokstage: column %s is encrypt and needs subjects; "+
				"call ApplyColumnWithSubjects", name)
	}

	if c.vault != nil {
		// The caller's deadline governs the vault call. It used to be
		// context.Background(), which let a hung vault outlive every timeout
		// the process above had set.
		tokens, err := c.vault.Tokenize(ctx, raw)
		if err != nil {
			return nil, fmt.Errorf("tokstage: column %s: %w", name, err)
		}
		if len(tokens) != len(raw) {
			return nil, fmt.Errorf(
				"tokstage: column %s: vault returned %d tokens for %d values",
				name, len(tokens), len(raw))
		}
		for k, i := range idx {
			out[i] = tokens[k]
		}
		s.mu.Lock()
		s.stats.ValuesTokens += int64(len(idx))
		s.stats.ValuesSent += int64(len(raw))
		s.mu.Unlock()
		return out, nil
	}

	if err := s.protectAll(c, out, idx, raw); err != nil {
		return nil, fmt.Errorf("tokstage: column %s: %w", name, err)
	}
	s.mu.Lock()
	s.stats.ValuesTokens += int64(len(idx))
	s.mu.Unlock()
	return out, nil
}

// protectAll applies a local operator — FF1, pseudonymize or mask — across up
// to Workers goroutines.
//
// Each is arithmetic on one value with no reference to any other, which is
// what makes this safe to split and why the output does not depend on how it
// was split: worker w writes only out[idx[k]] for the k it owns, and
// protecting a value is a pure function of the value, the key and the tweak.
// A run with four workers and a run with one produce the same bytes.
//
// The split is contiguous rather than interleaved so each worker walks values
// of similar shape, and each holds its own scratch — the buffers and the HMAC
// state in it are reused down the worker's slice and shared with nobody.
func (s *Stage) protectAll(c *column, out []string, idx []int, raw []string) error {
	n := len(raw)
	workers := s.workers
	if max := n / minPerWorker; workers > max {
		workers = max
	}
	if workers <= 1 {
		sc := newScratch(len(raw[0]))
		for k := range raw {
			v, err := c.protect(raw[k], sc)
			if err != nil {
				return err
			}
			out[idx[k]] = v
		}
		return nil
	}

	errs := make([]error, workers)
	var wg sync.WaitGroup
	size := (n + workers - 1) / workers
	for w := 0; w < workers; w++ {
		lo := w * size
		hi := lo + size
		if hi > n {
			hi = n
		}
		if lo >= hi {
			break
		}
		wg.Add(1)
		go func(w, lo, hi int) {
			defer wg.Done()
			sc := newScratch(len(raw[lo]))
			for k := lo; k < hi; k++ {
				v, err := c.protect(raw[k], sc)
				if err != nil {
					errs[w] = err
					return
				}
				out[idx[k]] = v
			}
		}(w, lo, hi)
	}
	wg.Wait()

	// Fail on the first worker's error rather than the first to be reported, so
	// the same bad value in the same column names itself the same way run to
	// run. A column that cannot be enciphered fails the batch: the alternative
	// is writing part of a column protected and part of it in the clear.
	for _, err := range errs {
		if err != nil {
			return err
		}
	}
	return nil
}

// Stats returns what to record in the manifest.
func (s *Stage) Stats() Stats {
	if s == nil {
		return Stats{}
	}
	s.mu.Lock()
	out := s.stats
	out.FPEColumns = append([]string(nil), s.stats.FPEColumns...)
	cols := make([]*column, 0, len(s.cols))
	for _, c := range s.cols {
		cols = append(cols, c)
	}
	s.mu.Unlock()

	// Asked once per distinct client, because several protected columns
	// normally share one connection and counting it twice would double the
	// run's headline number.
	seen := map[Vault]bool{}
	for _, c := range cols {
		if c.vault == nil || seen[c.vault] {
			continue
		}
		seen[c.vault] = true
		r, ok := c.vault.(VaultReporter)
		if !ok {
			continue
		}
		minted, lookedUp, reported := r.VaultCounts()
		if !reported {
			continue
		}
		out.VaultReported = true
		out.VaultMinted += minted
		out.VaultLookedUp += lookedUp
	}
	return out
}

// scratch is the per-value working space for encrypt, held by the caller and
// reused down the column. Values in a column are all the same shape, so after
// the first one these buffers stop growing and the format-preserving wrapper
// stops allocating — which matters because it runs once per value and the
// cipher underneath it has already been stripped down to almost nothing.
//
// Not shared between goroutines: each worker in a parallel column gets its own.
type scratch struct {
	runes []rune
	pos   []int
	vals  []uint16
	enc   []uint16 // the cipher's output, written in place of a fresh slice
	upper []bool

	// The keyed HMAC for pseudonymize, built on first use and Reset between
	// values. Constructing one per value meant a fresh hash state and the
	// inner and outer key pads recomputed a million times a second; Reset
	// keeps the pads and clears only the running digest.
	mac hash.Hash
	sum [sha256.Size]byte
}

// newScratch sizes the buffers from the first value in the column, which for a
// column of SINs or card numbers is the size every later value wants too. A
// byte length is an upper bound on the rune count, so nothing here grows again
// unless a value is genuinely longer.
func newScratch(n int) *scratch {
	return &scratch{
		runes: make([]rune, 0, n),
		pos:   make([]int, 0, n),
		vals:  make([]uint16, 0, n),
		enc:   make([]uint16, 0, n),
		upper: make([]bool, 0, n),
	}
}

// protect applies the column's local operator to one value.
func (c *column) protect(value string, sc *scratch) (string, error) {
	switch c.spec.Mode {
	case ModePseudonymize:
		return c.pseudonymize(value, sc), nil
	case ModeMask:
		return c.mask(value), nil
	default:
		return c.encrypt(value, sc)
	}
}

// pseudonymize is a keyed HMAC over the scope's tweak plus the value —
// deterministic, so the same name maps to the same surrogate everywhere the
// contract allows linkage, and different wherever it forbids it. Truncated to
// 80 bits: beyond collision-range honesty there is nothing to preserve, which
// is the point — unlike fpe there is no format to keep.
func (c *column) pseudonymize(value string, sc *scratch) string {
	if sc.mac == nil {
		sc.mac = hmac.New(sha256.New, c.pkey)
	} else {
		sc.mac.Reset()
	}
	sc.mac.Write([]byte(value))
	sc.mac.Sum(sc.sum[:0])

	// "psn_" and the first twenty hex characters, which are the first ten
	// bytes of the MAC: the same output the string concatenation produced,
	// built once on the stack and converted once.
	var buf [4 + 20]byte
	copy(buf[:4], "psn_")
	hex.Encode(buf[4:], sc.sum[:10])
	return string(buf[:])
}

// mask keeps shape, hides content. Separators survive (a masked phone number
// still reads as a phone number); trailing alphanumerics may survive per
// MaskKeepLast for display conventions like card-last-four.
//
// MaskKeepLast is clamped against the value in hand, not just against its
// authored bound. A keep at or above the number of alphanumerics returned the
// value completely untouched — a 16-digit PAN under mask_keep_last: 16 came
// back whole — while Masks() still reported the column protected, so the
// lineage facet and the catalog tag both asserted a masking that had not
// happened. At least one character is always masked; a mode named mask that
// returns its input is worse than no mode at all.
func (c *column) mask(value string) string {
	runes := []rune(value)
	alnum := 0
	for _, r := range runes {
		if isAlnumRune(r) {
			alnum++
		}
	}
	keep := c.spec.MaskKeepLast
	if keep >= alnum {
		keep = alnum - 1
	}
	if keep < 0 {
		keep = 0
	}
	masked := 0
	out := make([]rune, len(runes))
	for i, r := range runes {
		switch {
		case !isAlnumRune(r):
			out[i] = r // separators stay; shape survives
		case alnum-masked <= keep:
			out[i] = r
		default:
			out[i] = '•'
			masked++
		}
	}
	return string(out)
}

func isAlnumRune(r rune) bool {
	return r >= '0' && r <= '9' || unicode.IsLetter(r)
}

// encrypt format-preserves: the alphanumeric characters are encrypted as one
// string and everything else — the dashes in a SIN, the @ in an address — is
// left exactly where it was, so downstream format validation keeps passing.
//
// The radix follows the payload: all digits stays in the digits, anything else
// uses base 36. Mixing them would map a digit-only value into letters and break
// the format this mode exists to preserve.
func (c *column) encrypt(value string, sc *scratch) (string, error) {
	runes := sc.runes[:0]
	for _, r := range value {
		runes = append(runes, r)
	}
	sc.runes = runes

	pos, vals, upper := sc.pos[:0], sc.vals[:0], sc.upper[:0]
	radix := 10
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
	sc.pos, sc.vals, sc.upper = pos, vals, upper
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
	var enc []uint16
	var err error
	if c.spec.Luhn {
		// The promise was digit values; a letter in the payload cannot carry
		// a recomputed check digit, and quietly dropping the Luhn guarantee
		// would hand the next system a value it will refuse.
		if radix != 10 {
			return "", fmt.Errorf(
				"tokstage: luhn column received a non-digit value %q", value)
		}
		enc, err = cipher.EncryptLuhnTo(sc.enc[:0], c.tweak, vals)
	} else {
		enc, err = cipher.EncryptTo(sc.enc[:0], c.tweak, vals)
	}
	if err != nil {
		return "", err
	}
	sc.enc = enc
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

// SubjectColumn names the column carrying the subject for a protected column,
// or "" when that column's key is not a person's.
//
// The caller uses it to know which other column to read out of the same
// record. The subject has to come from the same record as the value it keys;
// there is nowhere else it could correctly come from.
func (s *Stage) SubjectColumn(name string) string {
	if s == nil {
		return ""
	}
	c, ok := s.cols[strings.ToUpper(name)]
	if !ok {
		return ""
	}
	return c.spec.SubjectColumn
}

// ApplyColumnWithSubjects protects an encrypt column, given the subject each
// value belongs to.
//
// subjects[i] is the raw identifier for values[i], as read from the record. It
// is namespaced here rather than by the caller, so that every caller
// namespaces it the same way and none of them can forget.
func (s *Stage) ApplyColumnWithSubjects(ctx context.Context, name string,
	values []string, present []bool, subjects []string) ([]string, error) {

	if s == nil {
		return values, nil
	}
	c, ok := s.cols[strings.ToUpper(name)]
	if !ok {
		return values, nil
	}
	if c.keys == nil {
		// Not an encrypt column: the subjects are irrelevant and ignoring
		// them is right, but going through the normal path is what keeps one
		// caller able to handle every mode.
		return s.ApplyColumnCtx(ctx, name, values, present)
	}
	if len(subjects) != len(values) {
		return nil, fmt.Errorf(
			"tokstage: column %s: %d subjects for %d values", name, len(subjects), len(values))
	}

	out := make([]string, len(values))
	copy(out, values)

	idx := make([]int, 0, len(values))
	want := make([]string, 0, len(values))
	var empty int64
	for i := range values {
		if present != nil && !present[i] {
			continue
		}
		if values[i] == "" {
			empty++
			continue
		}
		if subjects[i] == "" {
			// A row whose subject is missing cannot be given a key, and
			// guessing one would attribute this person's data to nobody.
			return nil, fmt.Errorf(
				"tokstage: column %s: row %d has no value in subject column %q",
				name, i, c.spec.SubjectColumn)
		}
		idx = append(idx, i)
		want = append(want, c.spec.SubjectType+":"+subjects[i])
	}
	if empty > 0 {
		s.mu.Lock()
		s.stats.ValuesEmpty += empty
		s.mu.Unlock()
	}
	if len(idx) == 0 {
		return out, nil
	}

	// The values go to the vault. Only the rows that carry one are sent, in the
	// same order as their subjects.
	payload := make([]string, len(idx))
	for k, i := range idx {
		payload[k] = values[i]
	}
	sealed, err := c.keys.Encrypt(ctx, want, payload, c.spec.Determinism)
	if err != nil {
		return nil, fmt.Errorf("tokstage: column %s: %w", name, err)
	}
	if len(sealed) != len(want) {
		return nil, fmt.Errorf(
			"tokstage: column %s: key vault returned %d values for %d",
			name, len(sealed), len(want))
	}
	for k, i := range idx {
		out[i] = sealed[k]
	}

	s.mu.Lock()
	s.stats.ValuesTokens += int64(len(idx))
	s.stats.ValuesEncrypted += int64(len(idx))
	s.stats.ValuesSent += int64(len(want))
	s.mu.Unlock()
	return out, nil
}
