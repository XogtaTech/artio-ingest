package contract

import (
	"fmt"
	"strings"
)

// The tokenization block: which columns artio-custody protects, and how.
//
// This is the seam between the authoring UI, which writes it, and artio-run,
// which executes it. The JSON Schema in the Artio Ingest repository
// (api/tokenization-contract.schema.json) and this file describe the same
// document and must agree; the schema is the contract, this is the reader.
//
// The validation here is not a convenience. ui-integration-design.md §4.4 asks
// for the unlicensed-PCI downgrade to be machine-enforced rather than UI
// decoration, and this is the enforcement: a contract that hand-edits its way
// past the UI's warning hits exactly the same wall on the way into the engine.

// TokenMode is how one column's value is carried.
type TokenMode string

const (
	// ModeVaultToken replaces the value with a random 8-byte token from
	// artio-custody. Irreversible without the vault.
	ModeVaultToken TokenMode = "vault-token"

	// ModeFPE is format-preserving encryption. Reversible with the key.
	ModeFPE TokenMode = "fpe"

	// ModeMask carries text whose true value no downstream consumer needs:
	// shape survives (separators, trailing characters per mask_keep_last),
	// content does not. Destructive by design — the contract records that
	// someone decided this column's original is not coming back.
	ModeMask TokenMode = "mask"

	// ModePseudonymize replaces the value with a stable keyed surrogate that
	// preserves joins: the same input maps to the same surrogate wherever
	// tweak_scope allows linkage. The GDPR-recognised middle path for names,
	// identifiers and other text that analytics still has to count and join.
	ModePseudonymize TokenMode = "pseudonymize"

	// ModeNone is classified and deliberately not protected.
	//
	// Classification and protection are different questions, and collapsing them
	// loses the answer to the first. A person's name is PII on any reading —
	// Presidio flags it, a regulator would agree — and almost nobody tokenizes
	// it, because a warehouse full of encrypted names cannot be joined, searched
	// or supported. Without this mode such a column has to be left out of the
	// block entirely, and then the contract does not say it is PII at all.
	//
	// The difference matters when someone asks a question the contract should be
	// able to answer: where does personal data live, what would a subject access
	// request have to cover, what breaks under a retention rule. An omission
	// cannot be told apart from an oversight. A recorded decision can.
	//
	// It must be written explicitly. An omitted mode still defaults by class, so
	// the safe reading of silence stays "protect it", and declining protection is
	// always a thing somebody typed.
	ModeNone TokenMode = "none"

	// ModeEncrypt is envelope encryption under the subject's own key, held by
	// Artio Keyring. What it buys is erasure: destroy the subject's key and every
	// value encrypted under it, in every dataset, becomes unreadable without
	// a rewrite. It needs to know whose value each row carries, so it is the
	// one mode with required companions: subject_column and subject_type.
	ModeEncrypt TokenMode = "encrypt"
)

// DataClass selects a column's default mode.
type DataClass string

const (
	ClassPCI DataClass = "pci"
	ClassPII DataClass = "pii"
)

// TweakScope controls how far a deterministic FPE ciphertext links.
type TweakScope string

const (
	ScopeShared  TweakScope = "shared"
	ScopeDataset TweakScope = "dataset"
	ScopeColumn  TweakScope = "column"
)

// Tokenization is the contract's tokenization block.
type Tokenization struct {
	// Vault is a named endpoint reference carrying the mTLS identity. Not a
	// URL and not a credential: resolved at run time so no secret reaches the
	// contract, and so a contract can move between environments unchanged.
	Vault string `yaml:"vault" json:"vault"`

	// FailPolicy has exactly one legal value. It is present so an assessor can
	// read the policy off the contract, not so anyone can change it.
	FailPolicy string `yaml:"fail_policy" json:"fail_policy"`

	// RequiresSeed gates ingest on a completed seed manifest.
	RequiresSeed bool `yaml:"requires_seed" json:"requires_seed,omitempty"`

	Columns []TokenColumn `yaml:"columns" json:"columns"`
	DLP     *DLP          `yaml:"dlp" json:"dlp,omitempty"`
}

// TokenColumn is one column and how it is protected.
type TokenColumn struct {
	Name  string    `yaml:"name" json:"name"`
	Class DataClass `yaml:"class" json:"class"`

	// Mode overrides the class default. Defaulted by applyDefaults.
	Mode TokenMode `yaml:"mode" json:"mode,omitempty"`

	// TweakScope applies to fpe and pseudonymize, and has no default on
	// purpose: a contract that omits it is one whose cross-dataset linkage
	// nobody decided, and choosing on the author's behalf turns an opt-in
	// into an opt-out.
	TweakScope TweakScope `yaml:"tweak_scope" json:"tweak_scope,omitempty"`

	// MaskKeepLast applies to mask mode: how many trailing alphanumeric
	// characters survive unmasked. Zero masks everything — the default,
	// because a column chosen for masking is by declaration one whose
	// original nobody downstream needs.
	MaskKeepLast int `yaml:"mask_keep_last,omitempty" json:"mask_keep_last,omitempty"`

	// ClassifiedBy records what the proposal was based on, so a later reviewer
	// can tell a name-inferred column from an observed one.
	ClassifiedBy string `yaml:"classified_by" json:"classified_by,omitempty"`

	// SubjectColumn and SubjectType apply to encrypt: which column carries the
	// person's identifier, and what namespace it is in, so customer 7 and
	// patient 7 do not share a key. Both required for encrypt; refused on any
	// other mode, where they would be a claim nothing acts on.
	SubjectColumn string `yaml:"subject_column,omitempty" json:"subject_column,omitempty"`
	SubjectType   string `yaml:"subject_type,omitempty" json:"subject_type,omitempty"`

	// Determinism applies to encrypt: "none" (the default) or "subject".
	// It decides whether equality survives on the column — whether two
	// rows for one person with the same value encrypt alike — and so it is
	// written down rather than inherited.
	Determinism string `yaml:"determinism,omitempty" json:"determinism,omitempty"`

	// OnUnavailable applies to encrypt: "fail" (the default) or "skip", for
	// a key vault outage. Skip carries the value in the clear and the run
	// manifest says so; it never substitutes another mode.
	OnUnavailable string `yaml:"on_unavailable,omitempty" json:"on_unavailable,omitempty"`

	// The downgrade block. Present only when a pci column runs as fpe because
	// no licensed vault was available. All of it or none of it — see Validate.
	DowngradedFrom  TokenMode `yaml:"downgraded_from" json:"downgraded_from,omitempty"`
	DowngradeReason string    `yaml:"downgrade_reason" json:"downgrade_reason,omitempty"`
	Descoping       string    `yaml:"descoping" json:"descoping,omitempty"`
	AcknowledgedBy  string    `yaml:"acknowledged_by" json:"acknowledged_by,omitempty"`
	AcknowledgedAt  string    `yaml:"acknowledged_at" json:"acknowledged_at,omitempty"`

	// UnprotectedReason says why a classified column is carried in the clear.
	//
	// Optional for pii, where carrying names and addresses unprotected is
	// ordinary and demanding a justification would only push people into
	// omitting the classification instead. Required for pci, where it is the
	// difference between a decision and an accident.
	UnprotectedReason string `yaml:"unprotected_reason" json:"unprotected_reason,omitempty"`
}

// DLP is the free-text scan for values that escaped classification.
type DLP struct {
	LuhnScan string `yaml:"luhn_scan" json:"luhn_scan,omitempty"`
}

// PCIMaskKeepMax is the most a pci column may keep unmasked. Truncation is a
// recognised way to render a PAN unreadable, at last-four; keeping more than
// that is not truncation, it is publishing most of a card number.
const PCIMaskKeepMax = 4

// Downgraded reports whether this column is a pci column protected by
// something that is not a vault token.
//
// fpe and pseudonymize both are. Neither removes the value: fpe enciphers it
// reversibly, pseudonymize derives a keyed surrogate from it, and both leave
// the protection resting on custody of a key rather than on the original being
// absent. That is the position a person has to accept by name.
//
// mask is not a downgrade. It destroys the value rather than deriving from it,
// which is truncation — permitted, and bounded to last-four by validation.
func (col TokenColumn) Downgraded() bool {
	return col.Class == ClassPCI &&
		(col.Mode == ModeFPE || col.Mode == ModePseudonymize)
}

// Masks reports whether the column's value is obscured downstream. All four
// protecting modes do; the differences between them are recorded elsewhere,
// not flattened here.
func (col TokenColumn) Masks() bool {
	return col.Mode == ModeVaultToken || col.Mode == ModeFPE ||
		col.Mode == ModePseudonymize || col.Mode == ModeMask
}

// applyTokenizationDefaults fills in the class-driven mode.
//
// pci defaults to vault-token because descoping is the objective; pii defaults
// to fpe because format preservation and statelessness are, and because
// high-cardinality PII would grow the vault without bound.
func (t *Tokenization) applyDefaults() {
	if t == nil {
		return
	}
	if t.FailPolicy == "" {
		t.FailPolicy = "closed"
	}
	for i := range t.Columns {
		if t.Columns[i].Mode != "" {
			continue
		}
		switch t.Columns[i].Class {
		case ClassPCI:
			t.Columns[i].Mode = ModeVaultToken
		case ClassPII:
			t.Columns[i].Mode = ModeFPE
		}
	}
}

// Validate checks the block. The rules mirror the JSON Schema exactly.
func (t *Tokenization) Validate() error {
	if t == nil {
		return nil // tokenization is optional; a contract may protect nothing
	}
	if strings.TrimSpace(t.Vault) == "" {
		return fmt.Errorf("tokenization.vault is required")
	}
	if t.FailPolicy != "closed" {
		return fmt.Errorf("tokenization.fail_policy must be \"closed\", got %q", t.FailPolicy)
	}
	if len(t.Columns) == 0 {
		return fmt.Errorf("tokenization.columns must not be empty; omit the block entirely to protect nothing")
	}
	if t.DLP != nil && t.DLP.LuhnScan != "" {
		switch t.DLP.LuhnScan {
		case "fail", "quarantine", "warn":
		default:
			return fmt.Errorf("tokenization.dlp.luhn_scan %q invalid (fail|quarantine|warn)", t.DLP.LuhnScan)
		}
	}

	seen := make(map[string]bool, len(t.Columns))
	for _, col := range t.Columns {
		if strings.TrimSpace(col.Name) == "" {
			return fmt.Errorf("tokenization column has no name")
		}
		if seen[col.Name] {
			// Two entries for one column means two different answers to "how is
			// this protected", and whichever loses is silent.
			return fmt.Errorf("tokenization column %q appears twice", col.Name)
		}
		seen[col.Name] = true

		switch col.Class {
		case ClassPCI, ClassPII:
		default:
			return fmt.Errorf("tokenization column %q: class %q invalid (pci|pii)", col.Name, col.Class)
		}
		switch col.Mode {
		case ModeVaultToken, ModeFPE, ModePseudonymize, ModeMask, ModeNone, ModeEncrypt:
		default:
			return fmt.Errorf("tokenization column %q: mode %q invalid "+
				"(vault-token|fpe|pseudonymize|mask|encrypt|none)", col.Name, col.Mode)
		}
		if err := col.validateEncrypt(); err != nil {
			return err
		}
		if err := col.validateUnprotected(); err != nil {
			return err
		}

		if col.TweakScope != "" {
			if col.Mode != ModeFPE && col.Mode != ModePseudonymize {
				return fmt.Errorf(
					"tokenization column %q: tweak_scope applies to fpe and pseudonymize only",
					col.Name)
			}
			switch col.TweakScope {
			case ScopeShared, ScopeDataset, ScopeColumn:
			default:
				return fmt.Errorf("tokenization column %q: tweak_scope %q invalid (shared|dataset|column)",
					col.Name, col.TweakScope)
			}
		}
		if col.Mode == ModeMask {
			if col.MaskKeepLast < 0 || col.MaskKeepLast > 32 {
				return fmt.Errorf(
					"tokenization column %q: mask_keep_last %d out of range (0-32)",
					col.Name, col.MaskKeepLast)
			}
			// A pci column keeping more than last-four is not truncated, and a
			// keep at or above the value's own length is not masked at all —
			// the masker would return the card number whole while the lineage
			// facet and the catalog tag both said it was protected.
			if col.Class == ClassPCI && col.MaskKeepLast > PCIMaskKeepMax {
				return fmt.Errorf(
					"tokenization column %q: mask_keep_last %d on a pci column "+
						"keeps more than the last %d, which is not truncation; "+
						"a 16-digit pan under this would be published almost whole",
					col.Name, col.MaskKeepLast, PCIMaskKeepMax)
			}
		}

		if err := col.validateDowngrade(); err != nil {
			return err
		}
	}
	return nil
}

// validateEncrypt checks the companions encrypt needs and the others refuse.
func (col TokenColumn) validateEncrypt() error {
	if col.Mode != ModeEncrypt {
		if col.SubjectColumn != "" || col.SubjectType != "" || col.Determinism != "" || col.OnUnavailable != "" {
			return fmt.Errorf("tokenization column %q: subject_column, subject_type, determinism and "+
				"on_unavailable apply to encrypt only", col.Name)
		}
		return nil
	}
	if col.Class == ClassPCI {
		// A PAN under a person's key is reversible by anyone holding that
		// key, which is not descoping; pci stays with the vault.
		return fmt.Errorf("tokenization column %q: encrypt is a pii mode; a pci column takes vault-token", col.Name)
	}
	if strings.TrimSpace(col.SubjectColumn) == "" {
		return fmt.Errorf("tokenization column %q: encrypt needs subject_column, the column carrying whose value this is", col.Name)
	}
	if col.SubjectColumn == col.Name {
		return fmt.Errorf("tokenization column %q: subject_column cannot be the column being encrypted", col.Name)
	}
	if strings.TrimSpace(col.SubjectType) == "" {
		return fmt.Errorf("tokenization column %q: encrypt needs subject_type, the namespace of the identifier (customer, patient, ...)", col.Name)
	}
	switch col.Determinism {
	case "", "none", "subject":
	default:
		return fmt.Errorf("tokenization column %q: determinism %q invalid (none|subject)", col.Name, col.Determinism)
	}
	switch col.OnUnavailable {
	case "", "fail", "skip":
	default:
		return fmt.Errorf("tokenization column %q: on_unavailable %q invalid (fail|skip)", col.Name, col.OnUnavailable)
	}
	if col.TweakScope != "" {
		return fmt.Errorf("tokenization column %q: tweak_scope applies to fpe and pseudonymize, not encrypt", col.Name)
	}
	return nil
}

// validateDowngrade enforces §4.4 point 4.
//
// A pci column running as fpe is a contradiction — pci's default is vault-token
// — so it is only legal as a deliberate, acknowledged exception. Without the
// full block the contract is rejected, which is what makes the loud downgrade
// machine-enforced: someone hand-editing the YAML to dodge the UI warning hits
// this, and so does a generator with a bug.
//
// The failure this prevents is specific: a pci column silently running as fpe
// would hand an operator a false descoping belief, which is worse than refusing
// them outright.
func (col TokenColumn) validateDowngrade() error {
	// An unprotected pci column carries its own acknowledgement, and it shares
	// these fields: a named person, a date, and descoping: none say the same
	// thing in both cases. Only the downgrade-specific pair is out of place
	// there, so only that pair is treated as a stray block.
	if col.Mode == ModeNone {
		if col.DowngradedFrom != "" || col.DowngradeReason != "" {
			return fmt.Errorf(
				"tokenization column %q has no protection, so it cannot also be a "+
					"downgrade from one; drop downgraded_from and downgrade_reason",
				col.Name)
		}
		return nil
	}

	hasAny := col.DowngradedFrom != "" || col.DowngradeReason != "" ||
		col.Descoping != "" || col.AcknowledgedBy != "" || col.AcknowledgedAt != ""

	if !col.Downgraded() {
		if hasAny {
			return fmt.Errorf("tokenization column %q carries a downgrade block but is not a downgraded pci column",
				col.Name)
		}
		return nil
	}

	var missing []string
	if col.DowngradedFrom != ModeVaultToken {
		missing = append(missing, "downgraded_from: vault-token")
	}
	if col.DowngradeReason != "no_licensed_vault" {
		missing = append(missing, "downgrade_reason: no_licensed_vault")
	}
	if col.Descoping != "none" {
		missing = append(missing, "descoping: none")
	}
	if strings.TrimSpace(col.AcknowledgedBy) == "" {
		missing = append(missing, "acknowledged_by")
	}
	if strings.TrimSpace(col.AcknowledgedAt) == "" {
		missing = append(missing, "acknowledged_at")
	}

	if len(missing) > 0 {
		return fmt.Errorf(
			"tokenization column %q is class pci running as %s, which is NOT "+
				"PCI-descoped: the value is still derivable by whoever holds the "+
				"key. That requires an explicit acknowledged downgrade; missing: %s",
			col.Name, col.Mode, strings.Join(missing, ", "))
	}
	return nil
}

// validateUnprotected governs declaring a column classified but not protected.
//
// For pii this is ordinary and stays cheap on purpose. Names, addresses and
// dates of birth are PII that most warehouses carry in the clear, and if
// recording that fact required a ceremony people would simply leave the column
// out of the block — which is the outcome this mode exists to prevent. A
// contract that under-reports its PII is worse than one that reports it
// unprotected.
//
// For pci it is a compliance event and is treated like one. Unprotected
// cardholder data is the thing this platform exists to prevent, so it needs the
// same acknowledgement an fpe downgrade needs: a named person, a date, and an
// explicit statement that nothing is descoped. Someone hand-editing the YAML to
// dodge the UI hits this, and so does a generator with a bug.
func (col TokenColumn) validateUnprotected() error {
	if col.Mode != ModeNone {
		return nil
	}
	if col.Class != ClassPCI {
		return nil
	}
	var missing []string
	if col.Descoping != "none" {
		missing = append(missing, "descoping: none")
	}
	if strings.TrimSpace(col.UnprotectedReason) == "" {
		missing = append(missing, "unprotected_reason")
	}
	if strings.TrimSpace(col.AcknowledgedBy) == "" {
		missing = append(missing, "acknowledged_by")
	}
	if strings.TrimSpace(col.AcknowledgedAt) == "" {
		missing = append(missing, "acknowledged_at")
	}
	if len(missing) > 0 {
		return fmt.Errorf(
			"tokenization column %q is class pci with no protection, which leaves "+
				"cardholder data in the clear and descopes nothing. That requires an "+
				"explicit acknowledgement; missing: %s",
			col.Name, strings.Join(missing, ", "))
	}
	return nil
}

// ClassifiedColumns returns every column the contract classifies, protected or
// not — the answer to "where is the personal data", which MaskedColumns cannot
// give because it only knows about the columns something was done to.
func (t *Tokenization) ClassifiedColumns() []TokenColumn {
	if t == nil {
		return nil
	}
	return t.Columns
}

// UnprotectedColumns returns the columns classified as sensitive and carried in
// the clear. Reported rather than merely permitted: it is the list an assessor
// asks for first, and the one a contract cannot produce if declining protection
// is expressed by omission.
func (t *Tokenization) UnprotectedColumns() []TokenColumn {
	if t == nil {
		return nil
	}
	var out []TokenColumn
	for _, col := range t.Columns {
		if col.Mode == ModeNone {
			out = append(out, col)
		}
	}
	return out
}

// MaskedColumns returns the columns this contract protects, for comparison
// against what a run reports. A mismatch either way is a finding — declared and
// not tokenized, or tokenized and not declared.
func (t *Tokenization) MaskedColumns() []string {
	if t == nil {
		return nil
	}
	out := make([]string, 0, len(t.Columns))
	for _, col := range t.Columns {
		if col.Masks() {
			out = append(out, col.Name)
		}
	}
	return out
}
