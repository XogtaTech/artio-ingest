package contract

import (
	"fmt"
	"strings"
)

// The tokenization block: which columns snook-custody protects, and how.
//
// This is the seam between the authoring UI, which writes it, and snook-run,
// which executes it. The JSON Schema in the Snook repository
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
	// snook-custody. Irreversible without the vault.
	ModeVaultToken TokenMode = "vault-token"

	// ModeFPE is format-preserving encryption. Reversible with the key.
	ModeFPE TokenMode = "fpe"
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

	// TweakScope applies to fpe only, and has no default on purpose: a
	// contract that omits it is one whose cross-dataset linkage nobody decided,
	// and choosing on the author's behalf turns an opt-in into an opt-out.
	TweakScope TweakScope `yaml:"tweak_scope" json:"tweak_scope,omitempty"`

	// ClassifiedBy records what the proposal was based on, so a later reviewer
	// can tell a name-inferred column from an observed one.
	ClassifiedBy string `yaml:"classified_by" json:"classified_by,omitempty"`

	// The downgrade block. Present only when a pci column runs as fpe because
	// no licensed vault was available. All of it or none of it — see Validate.
	DowngradedFrom  TokenMode `yaml:"downgraded_from" json:"downgraded_from,omitempty"`
	DowngradeReason string    `yaml:"downgrade_reason" json:"downgrade_reason,omitempty"`
	Descoping       string    `yaml:"descoping" json:"descoping,omitempty"`
	AcknowledgedBy  string    `yaml:"acknowledged_by" json:"acknowledged_by,omitempty"`
	AcknowledgedAt  string    `yaml:"acknowledged_at" json:"acknowledged_at,omitempty"`
}

// DLP is the free-text scan for values that escaped classification.
type DLP struct {
	LuhnScan string `yaml:"luhn_scan" json:"luhn_scan,omitempty"`
}

// Downgraded reports whether this column is a pci column running as fpe.
func (col TokenColumn) Downgraded() bool {
	return col.Class == ClassPCI && col.Mode == ModeFPE
}

// Masks reports whether the column's value is obscured downstream. Both modes
// do; the difference between them is recorded elsewhere, not flattened here.
func (col TokenColumn) Masks() bool {
	return col.Mode == ModeVaultToken || col.Mode == ModeFPE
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
		case ModeVaultToken, ModeFPE:
		default:
			return fmt.Errorf("tokenization column %q: mode %q invalid (vault-token|fpe)", col.Name, col.Mode)
		}

		if col.TweakScope != "" {
			if col.Mode != ModeFPE {
				return fmt.Errorf("tokenization column %q: tweak_scope applies to fpe only", col.Name)
			}
			switch col.TweakScope {
			case ScopeShared, ScopeDataset, ScopeColumn:
			default:
				return fmt.Errorf("tokenization column %q: tweak_scope %q invalid (shared|dataset|column)",
					col.Name, col.TweakScope)
			}
		}

		if err := col.validateDowngrade(); err != nil {
			return err
		}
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
			"tokenization column %q is class pci running as fpe, which is NOT PCI-descoped. "+
				"That requires an explicit acknowledged downgrade; missing: %s",
			col.Name, strings.Join(missing, ", "))
	}
	return nil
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
