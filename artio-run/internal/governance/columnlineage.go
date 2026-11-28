package governance

// Column-level lineage, as the OpenLineage columnLineage dataset facet.
//
// # Why this is not optional here
//
// Every other ingestion tool treats column lineage as a nice-to-have for
// analysts. For this platform it is the evidence. The design's claim is that
// specific columns were tokenized, in a specific mode, before anything left the
// premises — and a per-run artifact naming exactly which output column came from
// which input column, and whether it was masked on the way, is that claim in a
// form a machine can check and an assessor can read.
//
// The facet already has the vocabulary. A transformation carries a `masking`
// boolean, which is precisely "this column's value was obscured rather than
// carried through". Tokenized columns set it; passthrough columns do not. Nothing
// bespoke is needed, and a stock Marquez shows it without knowing anything about
// tokenization.
//
// # The rule that makes this safe
//
// A lineage facet is emitted into a governance system that is not in the CDE, so
// it must carry no cardholder data. It carries column *names* and *modes*, never
// values, never samples, never counts precise enough to be a fingerprint. That is
// enforced by construction: nothing in this file has access to a row.
//
// # Reference
//
// https://openlineage.io/docs/spec/facets/dataset-facets/column_lineage_facet/
// https://github.com/OpenLineage/OpenLineage

// OpenLineageColumnLineageFacetURL is the versioned schema for the facet.
const OpenLineageColumnLineageFacetURL = "https://openlineage.io/spec/facets/1-2-0/ColumnLineageDatasetFacet.json"

// Transformation types and subtypes, from the facet specification. Only the ones
// this platform can legitimately emit are defined; an ingestion run does not
// aggregate, join or window, so those subtypes would be a lie.
const (
	// TransformationDirect means the output value is derived from the input
	// value. Every column an ingestion run writes is DIRECT.
	TransformationDirect = "DIRECT"

	// SubtypeIdentity means the value is carried through unchanged.
	SubtypeIdentity = "IDENTITY"

	// SubtypeTransformation means the value was altered on the way. Both
	// tokenization modes are this.
	SubtypeTransformation = "TRANSFORMATION"
)

// OpenLineageColumnLineageFacet is the `columnLineage` dataset facet.
type OpenLineageColumnLineageFacet struct {
	Producer  string                              `json:"_producer"`
	SchemaURL string                              `json:"_schemaURL"`
	Fields    map[string]OpenLineageColumnMapping `json:"fields"`
}

// OpenLineageColumnMapping is one output column's provenance.
type OpenLineageColumnMapping struct {
	InputFields []OpenLineageColumnInputField `json:"inputFields"`

	// TransformationDescription and TransformationType are the facet's older,
	// flatter representation. They are still populated because some consumers
	// read them and ignore the per-input transformations array.
	TransformationDescription string `json:"transformationDescription,omitempty"`
	TransformationType        string `json:"transformationType,omitempty"`
}

// OpenLineageColumnInputField names one upstream column.
type OpenLineageColumnInputField struct {
	Namespace string `json:"namespace"`
	Name      string `json:"name"`
	Field     string `json:"field"`

	// Transformations must be present. A consumer that requires it — Marquez
	// among them — silently drops column lineage that omits it, which fails in
	// the worst way: the run looks like it emitted lineage and the UI shows
	// nothing.
	Transformations []OpenLineageTransformation `json:"transformations"`
}

// OpenLineageTransformation describes how one input became one output.
type OpenLineageTransformation struct {
	Type        string `json:"type"`
	Subtype     string `json:"subtype,omitempty"`
	Description string `json:"description,omitempty"`

	// Masking is the field that carries this platform's whole claim. True means
	// the original value is not recoverable from the output by any consumer of
	// the output alone. Both tokenization modes set it, for different reasons:
	// a vault token is irreversible without the vault, and an FPE ciphertext is
	// irreversible without the key. Neither is present downstream.
	Masking bool `json:"masking"`
}

// ColumnMode is how one column was carried through a run.
type ColumnMode string

const (
	// ColumnPassthrough is a column copied unchanged.
	ColumnPassthrough ColumnMode = "passthrough"

	// ColumnVaultToken is artio-custody's random surrogate. Irreversible
	// without the vault.
	ColumnVaultToken ColumnMode = "vault-token"

	// ColumnFPE is format-preserving encryption. Reversible with the key, which
	// downstream does not have — but the distinction matters to an assessor and
	// so it is reported separately rather than merged into "masked".
	ColumnFPE ColumnMode = "fpe"

	// ColumnEncrypt is Artio Keyring's envelope encryption under the subject's own
	// key. Reversible only while that key exists, which is the property an
	// erasure relies on; to a downstream reader it is ciphertext.
	ColumnEncrypt ColumnMode = "encrypt"

	// ColumnGenerated is a column the pipeline created: a process timestamp, a
	// batch date, a source-system label. It has no input column, and saying so
	// is the point — an assessor tracing a field back wants "this did not come
	// from the source" stated, not an empty result they have to interpret.
	ColumnGenerated ColumnMode = "generated"

	// ColumnClassifiedClear is a column classified as sensitive and carried in
	// the clear. The value is unchanged, so it is not masked — but it is not the
	// same as a column nobody classified, and the facet has to keep them apart.
	//
	// This is the ordinary state of a person's name. Reporting it as plain
	// passthrough would make the lineage graph agree with a contract that never
	// mentioned the column, which is precisely the confusion worth removing:
	// "not protected" and "not personal data" are different facts.
	ColumnClassifiedClear ColumnMode = "classified-clear"
)

// ColumnDerivation is one output column and where it came from.
type ColumnDerivation struct {
	// Output is the column name in the target.
	Output string

	// InputDataset and InputField identify the source column. Empty
	// InputDataset means "the run's sole input", resolved by the caller.
	InputDataset string
	InputField   string

	// Mode is how the value was carried.
	Mode ColumnMode
}

// masking reports whether a mode obscures the value from a downstream reader.
//
// ColumnClassifiedClear is deliberately not masking. The flag means "a reader
// cannot see the original value", and for an unprotected column they plainly
// can — overstating it here would put a false assurance in front of the one
// person most likely to rely on it.
func (m ColumnMode) masking() bool {
	return m == ColumnVaultToken || m == ColumnFPE || m == ColumnEncrypt
}

// subtype maps a mode onto the facet's vocabulary.
func (m ColumnMode) subtype() string {
	if m == ColumnPassthrough || m == ColumnClassifiedClear {
		// The value is unchanged in both cases. Classification is a statement
		// about the data, not a transformation of it.
		return SubtypeIdentity
	}
	return SubtypeTransformation
}

// description is what a human reads in Marquez. It says what happened and what
// it implies, because the person reading it is usually deciding whether a column
// is in scope, not admiring the pipeline.
func (m ColumnMode) description() string {
	switch m {
	case ColumnVaultToken:
		return "tokenized by artio-custody: replaced with a random 8-byte token, " +
			"irreversible without the vault. Not cardholder data downstream."
	case ColumnFPE:
		return "format-preserving encryption (FF1, NIST SP 800-38G): format and " +
			"length retained, reversible only with the key, which is not downstream. " +
			"Pseudonymised, not anonymised."
	case ColumnEncrypt:
		return "encrypted by Artio Keyring under the data subject's own key: ciphertext " +
			"downstream, reversible only while that person's key exists. Destroying " +
			"the key erases the value in every dataset it reached."
	case ColumnGenerated:
		return "generated by the pipeline, constant for the run: no source column " +
			"contributes to it. The value is recorded in the run manifest."
	case ColumnClassifiedClear:
		return "classified as sensitive and carried in the clear: the value is " +
			"unchanged and readable downstream. Declared deliberately, not omitted — " +
			"in scope for access, retention and subject-access purposes."
	default:
		return "carried through unchanged"
	}
}

// BuildColumnLineage assembles the facet for one output dataset.
//
// defaultInput names the dataset to attribute a derivation to when it does not
// name one itself — the common case, since an ingestion run usually has exactly
// one source.
func BuildColumnLineage(producer string, derivations []ColumnDerivation, defaultInput LineageDataset) *OpenLineageColumnLineageFacet {
	if len(derivations) == 0 {
		return nil
	}

	fields := make(map[string]OpenLineageColumnMapping, len(derivations))
	for _, d := range derivations {
		if d.Output == "" || d.InputField == "" {
			// A derivation missing either end says nothing. Emitting it would
			// put a dangling edge in the graph, which is worse than an absent
			// one because it looks like knowledge.
			continue
		}

		namespace := defaultInput.Namespace
		name := d.InputDataset
		if name == "" {
			name = defaultInput.Name
		}

		fields[d.Output] = OpenLineageColumnMapping{
			InputFields: []OpenLineageColumnInputField{{
				Namespace: namespace,
				Name:      name,
				Field:     d.InputField,
				Transformations: []OpenLineageTransformation{{
					Type:        TransformationDirect,
					Subtype:     d.Mode.subtype(),
					Description: d.Mode.description(),
					Masking:     d.Mode.masking(),
				}},
			}},
			TransformationType:        d.Mode.subtype(),
			TransformationDescription: d.Mode.description(),
		}
	}

	if len(fields) == 0 {
		return nil
	}
	return &OpenLineageColumnLineageFacet{
		Producer:  producer,
		SchemaURL: OpenLineageColumnLineageFacetURL,
		Fields:    fields,
	}
}

// MaskedColumns lists the output columns the facet reports as masked.
//
// This is the summary an evidence pack wants and the one a chain verifier can
// assert against the contract: the set of columns the contract said to tokenize
// must equal the set the run reports masking. A mismatch in either direction is
// a finding — a column tokenized without being declared, or declared and not
// tokenized.
func (f *OpenLineageColumnLineageFacet) MaskedColumns() []string {
	if f == nil {
		return nil
	}
	var out []string
	for name, mapping := range f.Fields {
		for _, in := range mapping.InputFields {
			for _, t := range in.Transformations {
				if t.Masking {
					out = append(out, name)
				}
			}
		}
	}
	return out
}
