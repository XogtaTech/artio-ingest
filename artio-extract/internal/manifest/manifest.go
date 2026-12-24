// Package manifest emits artio-extract's chain-of-custody manifest: what was
// extracted, from where, with what schema, producing which bytes — and a
// hash chain across runs so the sequence is tamper-evident.
package manifest

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/datafile"
	"github.com/xogtatech/artio-ingest/artio-obs/version"
	"io"
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/xogtatech/gomainframe/copybook"
	"github.com/xogtatech/mainframeconv/parquetw"
)

// Field is one leaf column as seen at the source.
type Field struct {
	Name     string `json:"name"`
	Type     string `json:"type"`     // canonical descriptor (see typeDesc)
	Nullable bool   `json:"nullable"` // DB2: carries a null-indicator byte

	// Target is the column's name in the written file and in the table, when
	// the contract renamed it. Empty means the source name — which is what
	// every manifest written before this field existed means.
	//
	// Deliberately outside Fingerprint: the fingerprint answers "did the SOURCE
	// schema change", and an alias is a decision about the destination. Adding
	// one to a live pipeline must not surface as drift.
	Target string `json:"target,omitempty"`

	// PhysicalType is the Arrow/Parquet type the column is actually written as,
	// and IcebergType is that type's Iceberg spelling. Both are recorded from
	// the writer's own schema rather than re-derived from Type, because Type is
	// a SOURCE descriptor — `display:cat0:x10` is what the copybook declared,
	// not what the file holds and not what the table holds.
	//
	// Neither participates in the fingerprint: they describe writer mapping
	// choices, and the fingerprint exists to change when the SOURCE changes.
	PhysicalType string `json:"physical_type,omitempty"`
	IcebergType  string `json:"iceberg_type,omitempty"`

	// Skip records that the contract left this column out of the output. The
	// field stays in the manifest because the manifest describes the SOURCE and
	// the column is genuinely there — and because the fingerprint is computed
	// over these fields, so removing it would make skipping a column
	// indistinguishable from the column disappearing upstream.
	Skip bool `json:"skip,omitempty"`

	// Generated marks a column the pipeline created rather than read: a process
	// timestamp, a batch date. It is in the file, so the load step has to know
	// about it — but it is not part of the SOURCE, so it must stay out of the
	// fingerprint, or every run would look like the source schema had changed.
	Generated bool `json:"generated,omitempty"`
}

// TargetName is the column's name in the written file and in the table.
//
// One rule, one place. The manifest and the Parquet writer disagreeing about a
// column name is not hypothetical here: it shipped once, and the upsert failed
// with `key column "CUSTOMER-ID" not in batch`.
func (f Field) TargetName() string {
	if f.Target != "" {
		return f.Target
	}
	return f.Name
}

// Part is one parallel-extraction part file: its identity plus the exact
// partition query that produced it (per-part provenance).
type Part struct {
	Path   string `json:"path"`
	Bytes  int64  `json:"bytes"`
	SHA256 string `json:"sha256"`
	Rows   int    `json:"rows"`
	Query  string `json:"query"`
}

// Pending is a shard held on the machine that ran the extract because the
// destination would not take it.
//
// It records where the bytes are and where they were going, so a later sync
// needs no guesswork, and why the write failed, because "connection refused"
// and "access denied" are fixed by different people.
type Pending struct {
	Local  string `json:"local"`
	Name   string `json:"name"`
	Bytes  int64  `json:"bytes"`
	Reason string `json:"reason"`
}

// CombinedDigest hashes the ordered part digests into one set-level
// digest, so the manifest pins the exact set of parts, not just each part.
func CombinedDigest(parts []Part) string {
	h := sha256.New()
	for _, p := range parts {
		h.Write([]byte(p.SHA256))
		h.Write([]byte{'\n'})
	}
	return "sha256:" + hex.EncodeToString(h.Sum(nil))
}

// Manifest is the JSON document written next to every output file.
type Manifest struct {
	ManifestVersion string `json:"manifest_version"`
	Tool            string `json:"tool"`
	ToolVersion     string `json:"tool_version"`

	// Proxy is the outbound HTTP(S) proxy this run used (HTTPS_PROXY), with
	// any credentials replaced by REDACTED; null when it connected directly.
	// Through a proxy the address actually connected to is the proxy's
	// choice, so the record says one was there.
	Proxy *string `json:"proxy"`

	Mode  string `json:"mode"` // "db2-unload" | "sql"
	Table string `json:"table,omitempty"`

	// Description is the contract's own account of what this pipeline is for,
	// carried through so lineage has something a person wrote. Everything else
	// in this document is derived — schemas, digests, counts — and none of it
	// answers "why does this table exist".
	Description string `json:"description,omitempty"`

	Source struct {
		LoadcardPath   string `json:"loadcard_path,omitempty"`
		LoadcardSHA256 string `json:"loadcard_sha256,omitempty"`
		DataPath       string `json:"data_path,omitempty"`
		DataSHA256     string `json:"data_sha256,omitempty"`
		Host           string `json:"host,omitempty"`
		Database       string `json:"database,omitempty"`
		Driver         string `json:"driver,omitempty"`
		DSN            string `json:"dsn,omitempty"` // credentials masked before recording
		Query          string `json:"query,omitempty"`

		// Consistency is which state of the source the rows represent,
		// across every split read: "snapshot" (one point-in-time view,
		// named by Snapshot) or "best_effort" (each split read as the
		// source was when it read it). Recorded by connector reads.
		Consistency string `json:"consistency,omitempty"`
		Snapshot    string `json:"snapshot,omitempty"`

		// Transport is how the connector reached the source, as it reported
		// it (artio-connect connectv2.Plan.Transport): "tls-verified",
		// "tls-unverified", "plaintext", a weaker TLS variant, or
		// "unreported" when the connector reported none (every v1 read),
		// never assumed verified. TransportSettings are the connector's own
		// settings that chose it ("options.tls_skip_verify"), and
		// TransportNote the connector's sentence about it. Recorded by
		// connector reads.
		Transport         string   `json:"transport,omitempty"`
		TransportSettings []string `json:"transport_settings,omitempty"`
		TransportNote     string   `json:"transport_note,omitempty"`

		// Sandbox is what confined the connector's process on every run, as
		// artio-connect decided when it loaded the executable
		// (process.SandboxReport): the mode, the kernel's Landlock ABI and
		// each restriction not enforced. Recorded for a connector installed
		// as an executable; a compiled-in connector runs in this process and
		// has none.
		Sandbox *ConnectorSandbox `json:"sandbox,omitempty"`
	} `json:"source"`

	Output struct {
		Path   string `json:"path"`
		Bytes  int64  `json:"bytes"`
		SHA256 string `json:"sha256"` // single file digest, or combined digest over parts
		Rows   int    `json:"rows"`
		Parts  []Part `json:"parts,omitempty"` // parallel extraction: per-part identity

		// Mirrors are the other locations this same output was written to, in
		// the same pass. The digest above covers all of them: the bytes were
		// hashed once, above the fan-out. Recorded because an unrecorded copy
		// is one nobody can be held to.
		Mirrors []string `json:"mirrors,omitempty"`

		ExternalLocation string `json:"external_location,omitempty"` // engine-side exports (CETAS): files written server-side

		// PendingSync lists shards that were written on this machine and did
		// not reach the destination. Their presence means the extract is not
		// where the contract says it is, so nothing downstream may treat this
		// run as loaded until they have been pushed and this list is empty.
		PendingSync []Pending `json:"pending_sync,omitempty"`
	} `json:"output"`

	Schema struct {
		Fields      []Field `json:"fields"`
		Fingerprint string  `json:"fingerprint"` // sha256 over canonical tuples
	} `json:"schema"`

	// Watermark records the inclusive upper bound this run extracted to;
	// the next run passes this manifest via -since-manifest to continue.
	Watermark *Watermark `json:"watermark,omitempty"`

	// DQ carries the verdicts of the contract's column-scoped rules, evaluated
	// over the rows this manifest describes. Omitted when the contract declares
	// none, so a manifest without rules is byte-identical to before.
	DQ []DQResult `json:"dq,omitempty"`

	// Tokenization records that protection was actually applied to these rows,
	// and to which columns. Its presence is the difference between a contract
	// declaring a column protected and the values in this file being so.
	Tokenization *TokenStats `json:"tokenization,omitempty"`

	StartedAt   string `json:"started_at"`
	CompletedAt string `json:"completed_at"`

	// Chain links this manifest to the one before it. Status, BreakReason,
	// PrevRun and the expected and found digests are artio-run's: which run it
	// linked to, or why there is an earlier run and no link (chain.go). They
	// are absent from a manifest artio-run did not ask for.
	Chain struct {
		Status             string `json:"status,omitempty"`
		BreakReason        string `json:"break_reason,omitempty"`
		PrevRun            string `json:"prev_run,omitempty"`
		ExpectedPrevSHA256 string `json:"expected_prev_manifest_sha256,omitempty"`
		FoundPrevSHA256    string `json:"found_prev_manifest_sha256,omitempty"`
		PrevManifestSHA256 string `json:"prev_manifest_sha256,omitempty"`
		SelfSHA256         string `json:"self_sha256"`
	} `json:"chain"`
}

// TokenStats is what the tokenization stage did on this run.
//
// Both modes are reported separately because they are different claims: an FPE
// column is reversible with the key and a vault token is not, and an assessor
// reading "mode: fpe" over a card column would be reading something untrue.
type TokenStats struct {
	Mode                string   `json:"mode"` // fpe | vault-token | pseudonymize | mask | combinations
	Columns             []string `json:"columns,omitempty"`
	VaultColumns        []string `json:"vault_columns,omitempty"`
	PseudonymizeColumns []string `json:"pseudonymize_columns,omitempty"`
	MaskColumns         []string `json:"mask_columns,omitempty"`
	EncryptColumns      []string `json:"encrypt_columns,omitempty"`

	// ValuesEncrypted counts values enciphered under a subject's key — the
	// ones an erasure claim covers.
	ValuesEncrypted int64 `json:"values_encrypted,omitempty"`
	ValuesTokenized int64 `json:"values_tokenized"`
	ValuesEmpty     int64 `json:"values_empty"`

	// ValuesSent counts values put on the wire to the vault. It used to be
	// reported as values_minted, which was a claim about the vault rather than
	// a count of what we handed it: a 10M-row card file with a million distinct
	// cards read as ten million minted, when the vault assigned one million
	// surrogates and looked up nine million it already had.
	ValuesSent int64 `json:"values_sent,omitempty"`

	// ValuesMinted and ValuesLookedUp are the vault's own accounting. They
	// separate a first load from a reload of the same file, which cost very
	// different things and are otherwise indistinguishable in the evidence.
	//
	// Pointers, because "the vault assigned nothing, every card was already
	// held" and "the endpoint does not report this" are different facts and a
	// plain int with omitempty renders both as an absent key. A reload of an
	// already-loaded file is exactly the case that mints zero, so the
	// indistinguishable case is the common one rather than a corner.
	ValuesMinted   *int64 `json:"values_minted,omitempty"`
	ValuesLookedUp *int64 `json:"values_looked_up,omitempty"`
}

// DQResult is one data quality rule's verdict: pass, warn or fail.
type DQResult struct {
	Check   string   `json:"check"`
	Columns []string `json:"columns,omitempty"`
	Verdict string   `json:"verdict"`
	Detail  string   `json:"detail"`
}

// Watermark is the incremental-extraction cursor.
type Watermark struct {
	Column string `json:"column"`
	Value  string `json:"value"` // exact textual form, engine-agnostic
}

// Load reads a manifest written by Finalize.
func Load(path string) (*Manifest, error) {
	b, err := os.ReadFile(path) // #nosec G304 -- path is a manifest the operator names: -since/-since-manifest for an incremental lower bound, or verify's -manifest; parsed as JSON only
	if err != nil {
		return nil, err
	}
	var m Manifest
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, fmt.Errorf("parse manifest %s: %w", path, err)
	}
	return &m, nil
}

func New(mode, table string) *Manifest {
	m := &Manifest{ManifestVersion: "1", Tool: "artio-extract", ToolVersion: Version, Proxy: Proxy, Mode: mode, Table: table}
	m.StartedAt = time.Now().UTC().Format(time.RFC3339)
	return m
}

// Version is stamped into every manifest.
//
// It defers to the shared version package so there is one place a build is
// stamped rather than one per module — docs/install.sh sets that one, and this
// follows. Overriding this variable directly still works and still wins, for a
// build that wants the manifest to say something the binary does not.
var Version = version.Version

// Proxy is the outbound proxy this process uses, redacted, stamped into every
// manifest; nil for none. artio-extract's main sets it at startup.
var Proxy *string

// ── Schema derivation ─────────────────────────────────────────────────

// FieldsFromColumns describes the columns a mainframe file is written with
// (parquetw.Columns, from a copybook, a LOAD card or a layout), in order.
//
// The names are the writer's own, because the manifest must describe the file
// that was actually written. It did not, twice. The writer emitted customer_id
// while the manifest said CUSTOMER-ID, and an upsert key named in the contract
// could not be found in the batch. Then a group: the writer nested its leaves
// in a struct while the manifest listed them flat, and every load of such a
// copybook was refused with "input columns not on table". Taking the names from
// the writer's own column list leaves nothing to drift.
//
// Type is the copybook item's SOURCE descriptor (what the layout declared);
// PhysicalType and IcebergType are what the column is written as.
func FieldsFromColumns(cols []parquetw.Column) []Field {
	out := make([]Field, 0, len(cols))
	for _, c := range cols {
		out = append(out, Field{
			Name:         c.Name,
			Type:         typeDesc(c.Node),
			Nullable:     c.Node.HasNullInd,
			PhysicalType: PhysicalType(c.Type),
			IcebergType:  IcebergType(c.Type),
		})
	}
	return out
}

// typeDesc builds a deterministic, compact descriptor from the node's
// declared type. It is intentionally source-level (what the LOAD card /
// copybook said), not Parquet-level: the fingerprint should change when
// the SOURCE schema changes, independent of writer mapping choices.
func typeDesc(n *copybook.Node) string {
	var b strings.Builder
	if n.IsGroup() {
		// A group written whole (one that OCCURS is a list of structs): its
		// members are part of its layout, so they are part of its descriptor.
		b.WriteString("group{")
		first := true
		for _, c := range n.Children {
			if c.Drop {
				continue
			}
			if !first {
				b.WriteString(",")
			}
			first = false
			fmt.Fprintf(&b, "%s=%s", SanitizeName(c.Name), typeDesc(c))
		}
		b.WriteString("}")
		if n.Occurs > 1 {
			fmt.Fprintf(&b, ":occurs%d", n.Occurs)
		}
		return b.String()
	}
	switch n.Usage {
	case copybook.Display:
		b.WriteString("display")
	case copybook.Comp1:
		b.WriteString("float32")
	case copybook.Comp2:
		b.WriteString("float64")
	default:
		// Remaining usages (binary, packed, ...) render by ordinal; stable
		// because the Usage enum is append-only in artio-decode.
		fmt.Fprintf(&b, "usage%d", int(n.Usage))
	}
	if p := n.Pic; p != nil {
		fmt.Fprintf(&b, ":cat%d", int(p.Category))
		if p.Chars > 0 {
			fmt.Fprintf(&b, ":x%d", p.Chars)
		}
		if p.Digits > 0 {
			fmt.Fprintf(&b, ":d%d.s%d", p.Digits, p.Scale)
		}
		// Trailing P (9(2)PPP: the value is the digits times 10^3). Leading P
		// is already in the scale above. Written only when present, so every
		// layout without trailing P keeps the descriptor — and the fingerprint
		// — it always had; changing 9(2) to 9(2)PPP, which multiplies every
		// value by 1000, is now a layout change.
		if p.ScaleUp > 0 {
			fmt.Fprintf(&b, ":p%d", p.ScaleUp)
		}
		if p.Signed {
			b.WriteString(":signed")
		}
	}
	if n.VarLen > 0 {
		fmt.Fprintf(&b, ":var%d", n.VarLen)
	}
	if n.Occurs > 1 {
		fmt.Fprintf(&b, ":occurs%d", n.Occurs)
	}
	return b.String()
}

// Fingerprint computes sha256 over canonicalized (NAME_UPPER, type,
// nullable) tuples in a deterministic order. Same construction as the
// platform's schema fingerprints, so extract-side and ingest-side
// fingerprints are comparable.
func Fingerprint(fields []Field) string {
	canon := make([][3]string, 0, len(fields))
	for _, f := range fields {
		if f.Generated {
			// Not part of the source, so not part of the source's fingerprint.
			continue
		}
		canon = append(canon, [3]string{
			strings.ToUpper(f.Name), f.Type, fmt.Sprintf("%t", f.Nullable),
		})
	}
	sort.Slice(canon, func(i, j int) bool { // order-independent
		if canon[i][0] != canon[j][0] {
			return canon[i][0] < canon[j][0]
		}
		return canon[i][1] < canon[j][1]
	})
	blob, _ := json.Marshal(canon)
	sum := sha256.Sum256(blob)
	return "sha256:" + hex.EncodeToString(sum[:])
}

// ── Hashing helpers ───────────────────────────────────────────────────

// FileSHA256 returns "sha256:<hex>" of a file's contents plus its size.
func FileSHA256(path string) (digest string, size int64, err error) {
	f, err := datafile.Open(path) // #nosec G304 -- path is a file this run read or wrote (-data, -out, -loadcard/-copybook, -prev-manifest, or a part the manifest lists); opened read-only to hash
	if err != nil {
		return "", 0, err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return "", 0, err
	}
	return "sha256:" + hex.EncodeToString(h.Sum(nil)), n, nil
}

// FileSHA256Async starts FileSHA256 on its own goroutine and returns the
// function that waits for its result. The hash of a source file can then run
// beside the conversion that reads the same file instead of ahead of it: on a
// five-million-record EBCDIC unload the serial hash of the 820 MB input was
// 0.28 s of a 0.65 s run on twelve cores, the single largest piece of the
// critical path. The bytes hashed are the bytes on disk during the run, which
// is what hashing first recorded too; a file rewritten mid-run was never
// detectable either way.
func FileSHA256Async(path string) func() (digest string, size int64, err error) {
	type result struct {
		digest string
		size   int64
		err    error
	}
	ch := make(chan result, 1)
	go func() {
		d, n, err := FileSHA256(path)
		ch <- result{d, n, err}
	}()
	var once sync.Once
	var r result
	return func() (string, int64, error) {
		once.Do(func() { r = <-ch })
		return r.digest, r.size, r.err
	}
}

// ── Finalize / write ──────────────────────────────────────────────────

// Finalize stamps completion time, records the link to the previous manifest
// (if any), computes self_sha256 over the canonical bytes with the self hash
// empty, and writes the manifest to path.
func (m *Manifest) Finalize(path string, link Link) error {
	m.CompletedAt = time.Now().UTC().Format(time.RFC3339)
	m.Chain.Status, m.Chain.BreakReason = link.Status, link.Reason
	m.Chain.PrevRun, m.Chain.PrevManifestSHA256 = link.PrevRun, link.PrevManifestSHA256
	m.Chain.ExpectedPrevSHA256, m.Chain.FoundPrevSHA256 = link.ExpectedPrevSHA256, link.FoundPrevSHA256
	m.Chain.SelfSHA256 = ""
	pre, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	sum := sha256.Sum256(pre)
	m.Chain.SelfSHA256 = "sha256:" + hex.EncodeToString(sum[:])
	final, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	// 0600. The manifest carries the schema, the row counts, the tokenization
	// report and the masked DSN — a description of the data rather than the
	// data, which is still not something to leave readable by every account on
	// the host.
	return os.WriteFile(path, append(final, '\n'), 0o600)
}

// sanitizeName mirrors the Parquet writer's COBOL-to-snake_case conversion.
// Kept identical deliberately: downstream SQL engines handle snake_case without
// quoting, and the manifest has to name the columns the file actually has.
// SanitizeName is exported because the rename path has to match on exactly the
// name the manifest reports; a second, private copy of this rule is how the
// CUSTOMER-ID mismatch happened the first time.
func SanitizeName(name string) string {
	return strings.ToLower(strings.ReplaceAll(name, "-", "_"))
}

// ConnectorSandbox is artio-connect's process.SandboxReport as the manifest
// records it, field for field.
type ConnectorSandbox struct {
	// Mode is ARTIO_CONNECTORS_SANDBOX as loaded: "on", "strict",
	// "strict-degraded" or "off".
	Mode string `json:"mode"`
	// OS is the operating system; outside Linux there is no sandbox.
	OS string `json:"os"`
	// LandlockABI is the kernel's Landlock ABI version; 0 without Landlock.
	LandlockABI int `json:"landlock_abi"`
	// Seccomp says the seccomp filter was applied.
	Seccomp bool `json:"seccomp"`
	// NotEnforced names each restriction a capable kernel would enforce that
	// this one did not, with what it leaves open.
	NotEnforced []string `json:"not_enforced,omitempty"`
	// Substituted names each Landlock right the kernel lacks for which
	// seccomp stood in, and how.
	Substituted []string `json:"substituted,omitempty"`
	// Note is the line artio-connect logged when it loaded the connector.
	Note string `json:"note"`
}
