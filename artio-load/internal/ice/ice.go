// Package ice is artio-load's Iceberg adapter. EVERY iceberg-go call in the
// tool lives in this file, deliberately: iceberg-go is pre-1.0 and its API
// moves, so uncertain call shapes are isolated here and marked // SEAM:.
// If the build pass finds drift, this is the only file to fix.
//
// Verified against iceberg-go v0.8.0 (the fork in third_party/iceberg-go):
//
//	Transaction.AddDataFilesByPath(ctx, files []string, snapshotProps, ignoreDuplicates)
//	Transaction.ReplaceDataFilesByPath(ctx, filesToDelete, filesToAdd []string, snapshotProps)
//
// v0.8.0 renamed these from AddFiles and the []string ReplaceDataFiles, and
// gave every FileIO method a context.
//
// ReplaceDataFilesByPath is the current, version-compatible copy-on-write update
// primitive. Iceberg v2+ tables can also use RowDelta with equality or position
// deletes for merge-on-read updates; that is a separate execution strategy, not
// a prerequisite for Iceberg update support.
package ice

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-load/internal/catalogprofile"
	"github.com/xogtatech/artio-ingest/artio-load/internal/inmanifest"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog"

	// iceberg-go's catalog implementations register themselves in init(), so a
	// catalog type is only usable if its package is linked. Importing only the
	// parent package compiles fine and then fails at run time with
	// "catalog type not registered: rest" — which reads like a configuration
	// error and is not one.
	//
	// catalogprofile advertises rest, glue, sql and hive, so all four are
	// registered here. Advertising a provider that cannot be constructed is the
	// same bug with a different message.
	_ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog/glue"
	_ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog/hive"
	_ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog/rest"
	_ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog/sql"

	// The driver that makes the sql catalog reachable.
	//
	// The provider was registered and advertised in -catalog-provider's help
	// for as long as it has existed, and could not be constructed: every
	// attempt ended at `sql: unknown driver "sqlite" (forgotten import?)`,
	// because nothing linked one. A provider offered to an operator who finds
	// out it does not work at the point they try to use it is worse than one
	// that was never offered.
	//
	// modernc.org/sqlite is pure Go — it was already in the module graph as an
	// indirect dependency — so this costs a blank import and no CGO, and the
	// binary stays a static one.
	iceio "github.com/xogtatech/artio-ingest/third_party/iceberg-go/io"
	_ "modernc.org/sqlite"
	// Object-store schemes register themselves by import. Without this, every
	// catalog above loads and every table resolves, and then the first read of
	// an s3:// path fails with "io scheme not registered" — so the platform
	// could be pointed at object storage, accept the configuration, and only
	// admit it could not reach it once a run was already underway.
	//
	// Found by running the loader against MinIO rather than a local warehouse,
	// which is the only difference that would have shown it.
	_ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/io/gocloud"
	// hdfs:// for the same reason: a Hive Metastore on an on-premises
	// cluster (Cloudera CDP) keeps its warehouse on HDFS, so a table it
	// places there is otherwise created and then cannot be written.
	_ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/io/hdfs"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/table"
)

// Handle wraps an open catalog + table.
type Handle struct {
	Cat   catalog.Catalog
	Tbl   *table.Table
	ident table.Identifier
	// oneSnapshotPerCommit is set at Open from the catalog this handle is
	// against. See oneSnapshotPerCommit.
	oneSnapshotPerCommit bool

	// afterCommit, when set, runs after each commit of a multi-step plan and
	// can end the plan early by returning an error. Nil in every real run.
	//
	// A test seam, and a deliberate one: the interesting failures of a split
	// merge are between its two commits, and that window cannot be reached
	// from outside because the loop that walks the plan is in here. A process
	// dying there is the case the SupersededProp design exists for, and it had
	// never been exercised.
	afterCommit func(step string) error
}

// Open loads a catalog and table.
//
//	catalogType: "rest" | "glue" | "sql" | "hive" | "biglake" (rest with Google credentials)
//	uri:         catalog endpoint (REST URI, metastore URI, ...)
//	ident:       namespace.table (dots separate levels)
//	props:       extra catalog properties (credentials, warehouse, ...)
func Open(ctx context.Context, catalogType, uri, ident string, props map[string]string) (*Handle, error) {
	if _, err := SkipVerify(props); err != nil {
		return nil, err
	}
	p := iceberg.Properties{"type": catalogType, "uri": uri}
	for k, v := range props {
		p[k] = v
	}
	awsEnvFrom(p)
	// A transaction writes schema.name-mapping.default whenever the table has
	// none, and Unity Catalog refuses any request carrying that key — on
	// creation and on commit alike — so an append to a managed table is
	// impossible while the write is unconditional. The mapping exists to name
	// the columns of files that carry no Iceberg field ids; on Unity the files
	// must carry them anyway (StampFieldIDs, before the push), so nothing is
	// lost by leaving it out. Nothing changes for any other catalog.
	//
	// Set both ways, not only on: it is a package variable of iceberg-go, so
	// a process that opened Unity and then opened something else would go on
	// suppressing the mapping for a catalog that wants one.
	provider := props[catalogprofile.ProviderProp]
	table.SuppressDefaultNameMapping = omitsNameMapping(provider)
	cat, isBigLake, err := openBigLake(ctx, "artio-load", p)
	if err != nil {
		return nil, err
	}
	if !isBigLake {
		cat, err = catalog.Load(ctx, "artio-load", p)
	}
	// SEAM: catalog loading. v0.6.0 registers implementations under type
	// names and loads by properties. If this signature drifted, the
	// replacement is catalog.LoadCatalog(ctx, name, props) or the
	// per-implementation constructor (e.g. rest.NewCatalog).
	if err != nil {
		return nil, fmt.Errorf("load catalog (%s %s): %w", catalogType, uri, err)
	}
	// SEAM: table identifiers. v0.6.0 uses table.Identifier ([]string).
	parts := strings.Split(ident, ".")
	tbl, err := cat.LoadTable(ctx, parts)
	if err != nil {
		// The catalog is not handed on, so close it here: a SQL catalog holds
		// its database open, which on Windows also keeps the file from being
		// removed.
		_ = cat.Close()
		return nil, fmt.Errorf("load table %s: %w", ident, err)
	}
	return &Handle{
		Cat:                  cat,
		Tbl:                  tbl,
		ident:                parts,
		oneSnapshotPerCommit: oneSnapshotPerCommit(provider),
	}, nil
}

// omitsNameMapping reports whether a commit on this catalog must leave
// schema.name-mapping.default out.
//
// A named function beside oneSnapshotPerCommit rather than an expression
// inside Open, for the same reason that one is named: it is a decision about a
// catalog, it is answered from the shared table, and a decision that lives
// inside a constructor can only be tested by building one.
func omitsNameMapping(provider string) bool {
	return !catalogprofile.Of(provider, catalogprofile.AcceptsNameMapping).Available
}

// oneSnapshotPerCommit reports whether this catalog refuses an update that
// adds more than one snapshot at a time.
//
// Iceberg's REST protocol lets a client send several AddSnapshot updates in
// one updateTable request, and most catalogs take them: Glue, BigLake, Polaris
// and the reference REST server all apply an overwrite and an append together,
// which is how a partition replacement stays a single atomic change. Unity
// Catalog does not — it answers
//
//	CommitFailedException: ... requirement failed:
//	Adding multiple snapshots in a single update is not supported.
//
// and the whole commit is rejected.
//
// It is keyed on the provider's name because there is no honest question to
// ask instead: the REST config endpoint is the only place a catalog describes
// itself before the first commit, and Unity's answer carries nothing that says
// so. The claim, when it was last checked against a live workspace, and why it
// cannot be asked for, are in catalogprofile — where a conformance run can
// re-run the experiment against any reachable catalog rather than leaving the
// date to go stale in a comment.
//
// The alternative — commit optimistically and split after the catalog says no
// — is not taken deliberately: a rejected commit and a commit that failed
// halfway are the same error to a client, and re-running the removal and the
// addition against a commit that might have landed is how a partition gets
// doubled. The decision is made before anything is written, so nothing has to
// be inferred from a failure.
func oneSnapshotPerCommit(provider string) bool {
	return !catalogprofile.Of(provider, catalogprofile.MultipleSnapshotsPerCommit).Available
}

// SchemaFields returns (name, type-string, required) for every top-level
// field of the table's current schema — the comparison side for the
// artio-extract fingerprint check.
func (h *Handle) SchemaFields() []SchemaField {
	sch := h.Tbl.Schema()
	out := make([]SchemaField, 0, len(sch.Fields()))
	for _, f := range sch.Fields() {
		out = append(out, SchemaField{
			ID:       f.ID,
			Name:     f.Name,
			Type:     f.Type.String(),
			Required: f.Required,
		})
	}
	return out
}

// InputManifestProp is the snapshot-summary property carrying the SHA-256 of
// the input manifest a commit was built from.
const InputManifestProp = "artio-load.input-manifest-sha256"

// BusinessDateProp is the snapshot-summary property carrying the day the
// batch was for. It is what lets a consumer ask its own catalog how far it has
// got without reaching another cloud: the business date on the latest snapshot
// is the last day this catalog has been brought to.
//
// The run manifest has carried the business date all along, and a run manifest
// is a file on the machine that ran the load. A reader of the table in another
// cloud has no access to it and no way to ask.
const BusinessDateProp = "artio-load.business-date"

// DayCompleteProp marks a commit that made its business date whole in this
// table — a snapshot load, which replaces the day's partition entire.
//
// Set only there, deliberately. An append may be one of several batches for a
// day and the loader cannot know whether more are coming, so claiming
// completeness on one would be claiming something nobody checked. A consumer
// reading this property learns "this day is finished here"; its absence means
// "rows for this day have landed", which is a weaker and true statement.
const DayCompleteProp = "artio-load.day-complete"

// BatchKeyProp is the snapshot-summary property carrying the batch key —
// the window the batch covers, as inmanifest.BatchKey derives it. Unlike
// InputManifestProp it survives re-extraction of the same window, which is
// what a rerun after a lost response does. Absent when the manifest has no
// watermark, since then there is no window to name.
const BatchKeyProp = "artio-load.batch-key"

// snapshotSource is the slice of *table.Table the replay guard needs.
type snapshotSource interface {
	CurrentSnapshot() *table.Snapshot
	SnapshotByID(id int64) *table.Snapshot
}

// batchApplied walks the current branch's ancestry looking for this
// input-manifest SHA-256. Walking rather than checking only the head means a
// retried older batch is caught even after later batches landed.
func batchApplied(src snapshotSource, key string) bool {
	if key == "" {
		return false
	}
	for snap := src.CurrentSnapshot(); snap != nil; {
		// Either key identifies the batch: the digest of the manifest file
		// stops a retried ingest step, and the batch key stops a rerun that
		// extracted the same window again. A commit carries both, and older
		// snapshots carry only the first, so a table written before the batch
		// key existed still answers for what is in it.
		if snap.Summary != nil &&
			(snap.Summary.Properties[InputManifestProp] == key ||
				snap.Summary.Properties[BatchKeyProp] == key) {
			return true
		}
		if snap.ParentSnapshotID == nil {
			return false
		}
		snap = src.SnapshotByID(*snap.ParentSnapshotID)
	}
	return false
}

// WatermarkColumnProp and WatermarkValueProp carry, on the commit, how far the
// source had been read when this batch was extracted.
//
// The watermark decides what the next extract reads, which makes it the most
// consequential durable fact in ingestion — and it lived in a symlink on the
// filesystem of whichever machine ran the last load. Lose that machine and
// every contract starts again from nothing; run the same contract from two
// machines and each has its own idea of where it got to, with no way to tell
// they disagree.
//
// It belongs where the effect is, which is the table the batch landed in. The
// value is opaque here on purpose: for a SQL source it is a column's maximum,
// for Kafka a JSON array of per-partition offsets, and the loader has no
// business knowing which.
const (
	WatermarkColumnProp = "artio-load.watermark-column"
	WatermarkValueProp  = "artio-load.watermark-value"
)

// LatestWatermark answers, from the table alone, how far the source had been
// read when this table was last loaded. Empty when no commit has carried one.
//
// Newest first, stopping at the first commit that names a watermark, for the
// same reason as LatestBusinessDate: a compaction writes a snapshot and names
// none, and it must not look like the contract has never run.
func LatestWatermark(src snapshotSource) (column, value string) {
	for snap := src.CurrentSnapshot(); snap != nil; {
		if snap.Summary != nil {
			if c := snap.Summary.Properties[WatermarkColumnProp]; c != "" {
				return c, snap.Summary.Properties[WatermarkValueProp]
			}
		}
		if snap.ParentSnapshotID == nil {
			return "", ""
		}
		snap = src.SnapshotByID(*snap.ParentSnapshotID)
	}

	return "", ""
}

// LatestBusinessDate answers, from the table alone, how far this catalog has
// been brought: the business date of the most recent commit that named one,
// and whether that commit made the day whole.
//
// This is the consumer's side of the consistency model. The fan-out writes
// each catalog with its own process, so a mirror can be behind the
// destination — that is expected and is what "eventual convergence" means.
// What was missing was any way for a reader to find out. Asking the table
// needs nothing but the table: no run manifest on somebody's machine, no
// second cloud, no service.
//
// The walk is over the current branch's ancestry, newest first, and stops at
// the first commit carrying a date, so a later commit that named none — a
// compaction, a property change — does not hide the answer.
func LatestBusinessDate(src snapshotSource) (date string, dayComplete bool) {
	for snap := src.CurrentSnapshot(); snap != nil; {
		if snap.Summary != nil {
			if d := snap.Summary.Properties[BusinessDateProp]; d != "" {
				return d, snap.Summary.Properties[DayCompleteProp] == "true"
			}
		}
		if snap.ParentSnapshotID == nil {
			return "", false
		}
		snap = src.SnapshotByID(*snap.ParentSnapshotID)
	}

	return "", false
}

// BatchAlreadyApplied reports whether any snapshot in the current branch's
// history was written for this key — either the input-manifest digest or the
// batch key — i.e. the batch being offered is already in the table.
//
// The walk is over the current branch's ancestry, so a snapshot that has been
// expired out of that history can no longer answer. Expiring snapshots younger
// than the window in which a run might be retried therefore removes the guard
// for those batches; the table's expiry policy and the retry policy are one
// decision, not two.
func (h *Handle) BatchAlreadyApplied(inputSHA string) bool {
	return batchApplied(h.Tbl, inputSHA)
}

type SchemaField struct {
	ID       int
	Name     string
	Type     string
	Required bool
}

// Optimistic concurrency: two writers commit against the same parent snapshot
// and one must lose. iceberg-go retries such conflicts itself, but only when
// the catalog wraps table.ErrCommitFailed — which today only the REST catalog
// does. Glue, SQL and Hive return their conflict errors raw, so without a
// retry here a concurrent load or compaction job would fail the run outright.
const (
	maxCommitRetries    = 5
	commitRetryBaseWait = 250 * time.Millisecond
	commitRetryMaxWait  = 5 * time.Second
)

// commitConflict reports whether err looks like an optimistic-concurrency
// conflict worth retrying. Deliberately broad on message text: the catalogs
// disagree on how they report it (REST wraps the sentinel; AWS surfaces
// "ConflictException"; SQL metastores phrase contention their own way).
func commitConflict(err error) bool {
	if err == nil ||
		errors.Is(err, context.Canceled) ||
		errors.Is(err, context.DeadlineExceeded) {
		return false
	}
	if errors.Is(err, table.ErrCommitFailed) {
		return true
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "conflict") ||
		strings.Contains(msg, "concurrent")
}

// Reload re-reads the table so a retried transaction builds on whatever the
// competing writer committed, not on the stale parent that lost.
func (h *Handle) Reload(ctx context.Context) error {
	tbl, err := h.Cat.LoadTable(ctx, h.ident)
	if err != nil {
		return fmt.Errorf("reload table: %w", err)
	}
	h.Tbl = tbl
	return nil
}

// commit runs op, retrying while the failure looks like a conflict. Each call
// of op rebuilds its transaction from h.Tbl's current state — after Reload
// that is the winner's snapshot, so the retry replays the intent rather than
// a doomed transaction.
func (h *Handle) commit(ctx context.Context, what string, op func() error) error {
	// A column the schema gained since the mapping was written would read as
	// null from every file this commit adds. See NameMappingFollowsSchema.
	if _, err := h.NameMappingFollowsSchema(ctx); err != nil {
		return fmt.Errorf("commit %s: %w", what, err)
	}
	for attempt := 0; ; attempt++ {
		err := op()
		if err == nil {
			return nil
		}
		if !commitConflict(err) || attempt == maxCommitRetries {
			return fmt.Errorf("commit %s: %w", what, err)
		}
		wait := commitRetryBaseWait << attempt
		if wait > commitRetryMaxWait {
			wait = commitRetryMaxWait
		}
		select {
		case <-time.After(wait):
		case <-ctx.Done():
			return fmt.Errorf("commit %s: %w", what, ctx.Err())
		}
		if rerr := h.Reload(ctx); rerr != nil {
			return fmt.Errorf("commit %s: %w; reload after conflict failed: %w", what, err, rerr)
		}
	}
}

// AppendFiles commits already-written Parquet files to the table without
// rewriting them (Iceberg add_files semantics).
func (h *Handle) AppendFiles(ctx context.Context, paths []string, props map[string]string) error {
	return h.commit(ctx, "append", func() error {
		txn := h.Tbl.NewTransaction()
		// SEAM: verified signature from the v0.6+ commit stream; the final
		// bool is ignoreDuplicates (false = error on already-referenced file).
		if err := txn.AddDataFilesByPath(ctx, paths, iceberg.Properties(props), false); err != nil {
			return fmt.Errorf("add files: %w", err)
		}
		// SEAM: commit shape. Alternatives if drifted: txn.Commit(ctx)
		// returning (*table.Table, error).
		if _, err := txn.Commit(ctx); err != nil {
			return err
		}
		return nil
	})
}

// Properties returns the table's current properties.
func (h *Handle) Properties() map[string]string {
	out := map[string]string{}
	for key, value := range h.Tbl.Properties() {
		out[key] = value
	}
	return out
}

// SetProperties writes table properties, and reports whether anything changed.
//
// The comparison is not an optimisation. Committing identical properties adds a
// metadata version to the table on every run, so a year of unchanged
// classification would bury the commits that actually did something — and the
// table history is where somebody looks to answer "when did this change".
func (h *Handle) SetProperties(ctx context.Context, props map[string]string) (bool, error) {
	current := h.Tbl.Properties()
	changed := false
	for key, value := range props {
		if current[key] != value {
			changed = true
			break
		}
	}
	if !changed {
		return false, nil
	}
	if err := h.commit(ctx, "properties", func() error {
		txn := h.Tbl.NewTransaction()
		if err := txn.SetProperties(iceberg.Properties(props)); err != nil {
			return fmt.Errorf("set properties: %w", err)
		}
		if _, err := txn.Commit(ctx); err != nil {
			return err
		}
		return nil
	}); err != nil {
		return false, err
	}
	return true, nil
}

// DeleteMode reports how this table wants row deletions performed.
//
// The table decides, not us. `write.delete.mode` is a table property precisely
// so the owner can choose whether a merge rewrites data files or writes delete
// files, and a loader that overrides it would be making a read-performance
// decision on behalf of everyone who queries the table.
//
// Merge-on-read requires format version 2; on v1 Iceberg ignores the property
// and copy-on-write is the only option, which is reported here rather than
// discovered as a surprise.
func (h *Handle) DeleteMode() (mode string, mergeOnReadAvailable bool) {
	mode = h.Tbl.Properties()["write.delete.mode"]
	if mode == "" {
		mode = "copy-on-write"
	}
	v2 := h.Tbl.Metadata().FormatVersion() >= 2
	return mode, v2
}

// MergeOnReadUnsafe reports whether asking Iceberg for merge-on-read on this
// table would silently do nothing.
//
// It would. Verified against iceberg-go v0.6.0 with a REST catalog: on a table
// whose data files arrived through add_files — which is every table this loader
// writes — a merge-on-read delete commits a snapshot with zero delete files and
// zero rows removed, and reports success. The rows are not superseded, the
// batch is appended anyway, and the table ends up holding both versions.
//
// The same predicate against the same table in copy-on-write mode rewrites the
// file correctly, so the fault is not in the predicate or in the scan. Files
// added by add_files carry no Iceberg field ids, and the positional-delete
// writer appears not to cope with that; a name mapping is present and does not
// help.
//
// Reported rather than worked around silently, and the caller falls back to
// copy-on-write. Overriding a table's stated write mode is unpleasant;
// duplicating its rows is worse.
func (h *Handle) MergeOnReadUnsafe() bool {
	mode, v2 := h.DeleteMode()
	return mode == "merge-on-read" && v2
}

// CommitShape says how a merge reached the table, for the ingest manifest to
// record: a run that took two commits did not do the same thing as a run that
// took one, and the record of the load should not claim otherwise.
type CommitShape string

const (
	// CommitAtomic: removal and addition in one snapshot. No reader can see
	// the table between them.
	CommitAtomic CommitShape = "atomic"
	// CommitSplit: the removal, then the addition, as two commits — for a
	// catalog that will not accept both snapshots in one update.
	CommitSplit CommitShape = "split"
)

// SupersededProp marks the removal half of a split merge with the input
// manifest it was made for, so the history still says why those rows left.
//
// Deliberately NOT InputManifestProp. The replay guard (BatchAlreadyApplied)
// matches that key, and it has to keep meaning "this batch is fully applied":
// a run that died between the two commits must still be rerunnable, and it
// would not be if the removal alone already answered the guard.
const SupersededProp = "artio-load.superseded-for-input-manifest-sha256"

// mergeCommit is one catalog commit of a merge: what it does, and the snapshot
// summary it carries.
type mergeCommit struct {
	what   string
	remove bool
	add    bool
	props  map[string]string
}

// mergePlan lays out the commits a merge will make.
//
// Written as a plan rather than inline so the ordering can be asserted in a
// test without a catalog: the order is the whole of the correctness argument
// below, and it is not something a live run makes visible.
//
// When the catalog takes several snapshots at once there is one commit and
// nothing to argue about. When it does not, the removal goes FIRST. Both
// orders leave a window a reader can fall into, and they are not equally bad:
//
//   - Addition first would leave the day's rows in the table twice. Duplicate
//     rows are silently wrong — a total doubles and nothing says so — and a
//     process that died before the removal would leave them doubled for good:
//     the addition's snapshot already carries the input-manifest SHA, so the
//     replay guard would refuse the rerun that was the way out.
//   - Removal first leaves the day's rows missing. Missing rows announce
//     themselves, and the run is recoverable: the SHA goes on the addition
//     alone, so a process that died after the removal has left nothing for the
//     guard to match, and the rerun deletes an already-empty partition and
//     then appends. The window is also the shorter of the two — nothing has to
//     be read or rewritten between the commits, the files are already landed.
//
// Wrong-and-obvious that a rerun fixes beats wrong-and-silent that a rerun
// cannot.
func mergePlan(split, hasFilesToAdd bool, props map[string]string) []mergeCommit {
	if !split {
		return []mergeCommit{{what: "merge", remove: true, add: hasFilesToAdd, props: props}}
	}
	removal := map[string]string{}
	for k, v := range props {
		switch k {
		case InputManifestProp:
			removal[SupersededProp] = v
		case BusinessDateProp, DayCompleteProp:
			// Nothing a consumer reads goes on the removal, for the same
			// reason the input-manifest key does not: between the two commits
			// the day's rows are gone, and a snapshot saying "this day is
			// complete" — or even "rows for this day have landed" — would be
			// making a claim about a partition that is empty at that instant.
			//
			// Left off, a reader walking the ancestry falls through to the
			// last day that did finish. That under-reports for the width of
			// the window and never over-reports, which is the direction a
			// consumer can act on: waiting for a day that has not arrived is
			// recoverable, reading one that is not there is not.
		default:
			removal[k] = v
		}
	}
	plan := []mergeCommit{{what: "merge delete", remove: true, props: removal}}
	if hasFilesToAdd {
		plan = append(plan, mergeCommit{what: "merge append", add: true, props: props})
	}
	return plan
}

// MergeDelete supersedes rows matching filter and adds the incoming files.
//
// One transaction wherever the catalog will take one, because that is what an
// upsert means: after it, the superseded rows are gone and the new ones are
// present, with no snapshot in between where a reader could see either the
// old set or both. The previous implementation rewrote files itself and
// committed a replace — correct, but it did the row-finding work Iceberg
// already does, and it always rewrote whether or not the table asked for that.
//
// Iceberg chooses copy-on-write or merge-on-read from the table's own property.
// Passing the predicate rather than the rewritten files is what makes that
// choice available at all.
//
// A delete snapshot and an append snapshot in one update is what most catalogs
// want and one catalog refuses; when the catalog refuses it (see
// oneSnapshotPerCommit) the same work is done as two commits in the order
// mergePlan explains. The returned CommitShape says which happened.
func (h *Handle) MergeDelete(ctx context.Context, filter iceberg.BooleanExpression,
	filesToAdd []string, props map[string]string) (CommitShape, error) {
	shape := CommitAtomic
	if h.oneSnapshotPerCommit {
		shape = CommitSplit
	}
	for _, step := range mergePlan(h.oneSnapshotPerCommit, len(filesToAdd) > 0, props) {
		if err := h.commit(ctx, step.what, func() error {
			txn := h.Tbl.NewTransaction()
			if step.remove {
				if err := txn.Delete(ctx, filter, iceberg.Properties(step.props)); err != nil {
					return fmt.Errorf("stage delete: %w", err)
				}
			}
			if step.add {
				if err := txn.AddDataFilesByPath(ctx, filesToAdd, iceberg.Properties(step.props), false); err != nil {
					return fmt.Errorf("stage add: %w", err)
				}
			}
			tbl, err := txn.Commit(ctx)
			if err != nil {
				return err
			}
			// The next commit of a split has to build on this one, not on the
			// snapshot it replaced. Harmless on the single-commit path, where
			// there is no next commit.
			if tbl != nil {
				h.Tbl = tbl
			}
			return nil
		}); err != nil {
			return shape, err
		}
		if h.afterCommit != nil {
			if err := h.afterCommit(step.what); err != nil {
				return shape, err
			}
		}
	}
	return shape, nil
}

// ReplaceFiles atomically updates the table by swapping data files:
// filesToDelete leave and filesToAdd join in one copy-on-write snapshot.
//
// One snapshot, not two, on every catalog: ReplaceDataFilesByPath builds a single
// overwrite producer that carries both the removals and the additions, so this
// needs no equivalent of MergeDelete's split — the constraint that forced that
// split is on the number of snapshots in an update, and this is one.
func (h *Handle) ReplaceFiles(ctx context.Context, filesToDelete, filesToAdd []string, props map[string]string) error {
	return h.commit(ctx, "replace", func() error {
		txn := h.Tbl.NewTransaction()
		if err := txn.ReplaceDataFilesByPath(ctx, filesToDelete, filesToAdd, iceberg.Properties(props)); err != nil {
			return fmt.Errorf("replace data files: %w", err)
		}
		if _, err := txn.Commit(ctx); err != nil {
			return err
		}
		return nil
	})
}

// DataFileInfo describes one live data file with per-column bounds for
// client-side pruning.
type DataFileInfo struct {
	Path        string
	RecordCount int64
	// Lower/Upper bounds per column NAME, in Iceberg single-value binary
	// serialization (int64: 8-byte little-endian; string: UTF-8 bytes).
	Lower map[string][]byte
	Upper map[string][]byte
}

// PlanDataFiles lists the table's current live data files with bounds.
func (h *Handle) PlanDataFiles(ctx context.Context) ([]DataFileInfo, error) {
	// Column-ID -> name mapping for bounds keys.
	idToName := map[int]string{}
	for _, f := range h.Tbl.Schema().Fields() {
		idToName[int(f.ID)] = f.Name
	}

	// SEAM: file planning. v0.6.0 exposes a scan whose plan yields
	// FileScanTask{File iceberg.DataFile, ...}. If Scan options drifted,
	// the fallback is walking CurrentSnapshot().Manifests + entries.
	scan := h.Tbl.Scan()
	tasks, err := scan.PlanFiles(ctx)
	if err != nil {
		return nil, fmt.Errorf("plan files: %w", err)
	}
	var out []DataFileInfo
	for _, t := range tasks {
		df := t.File
		info := DataFileInfo{
			Path:        df.FilePath(),
			RecordCount: df.Count(),
			Lower:       map[string][]byte{},
			Upper:       map[string][]byte{},
		}
		// SEAM: bounds accessors — LowerBoundValues/UpperBoundValues
		// map[int][]byte per the DataFile interface.
		for id, v := range df.LowerBoundValues() {
			if name, ok := idToName[id]; ok {
				info.Lower[name] = v
			}
		}
		for id, v := range df.UpperBoundValues() {
			if name, ok := idToName[id]; ok {
				info.Upper[name] = v
			}
		}
		out = append(out, info)
	}
	return out, nil
}

// ReadFile opens a table data file for reading through the table's FileIO
// (so object-store credentials come from catalog/table config).
// ObjectSize reports the size of an object the table's FileIO can reach,
// and false when there is no such object or it cannot say.
func (h *Handle) ObjectSize(ctx context.Context, path string) (int64, bool) {
	fs, err := h.Tbl.FS(ctx)
	if err != nil {
		return 0, false
	}
	f, err := fs.Open(ctx, path)
	if err != nil {
		return 0, false
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return 0, false
	}
	return st.Size(), true
}

// Holding is what an object store holds at a name a file is about to land
// under.
type Holding int

const (
	HoldsNothing Holding = iota // no object there
	HoldsThis                   // the file's own bytes, by the manifest's digest
	HoldsOther                  // something else, or something it cannot vouch for
)

// Holds reports what is at path, measured against the manifest's record of
// the file about to land there. Only a matching SHA-256 is HoldsThis: a name
// and a size are not evidence of content. The size is compared first, so an
// object that differs in it is not read. comparable is false when what lands
// is not the file the manifest describes (a field-id stamped rewrite), and
// then anything there is HoldsOther.
func (h *Handle) Holds(ctx context.Context, path string, file inmanifest.Part, comparable bool) Holding {
	size, ok := h.ObjectSize(ctx, path)
	if !ok {
		return HoldsNothing
	}
	if !comparable || file.SHA256 == "" || (file.Bytes > 0 && size != file.Bytes) {
		return HoldsOther
	}
	if _, digest, ok := h.ObjectSHA256(ctx, path); ok && digest == file.SHA256 {
		return HoldsThis
	}
	return HoldsOther
}

// ObjectSHA256 reports the size and "sha256:<hex>" digest of an object the
// table's FileIO can reach, streamed rather than read in, and false when
// there is no such object or it cannot be read.
func (h *Handle) ObjectSHA256(ctx context.Context, path string) (int64, string, bool) {
	fs, err := h.Tbl.FS(ctx)
	if err != nil {
		return 0, "", false
	}
	f, err := fs.Open(ctx, path)
	if err != nil {
		return 0, "", false
	}
	defer f.Close()
	sum := sha256.New()
	n, err := io.Copy(sum, f)
	if err != nil {
		return 0, "", false
	}
	return n, "sha256:" + hex.EncodeToString(sum.Sum(nil)), true
}

// OpenFile opens a file through the table's FileIO, for a caller that needs a
// part of it: what it returns can usually be read at an offset.
func (h *Handle) OpenFile(ctx context.Context, path string) (io.ReadCloser, error) {
	fs, err := h.Tbl.FS(ctx)
	if err != nil {
		return nil, fmt.Errorf("table io: %w", err)
	}
	f, err := fs.Open(ctx, path)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", path, err)
	}
	return f, nil
}

// ReadFile reads a whole file through the table's FileIO.
func (h *Handle) ReadFile(ctx context.Context, path string) ([]byte, error) {
	// SEAM: FileIO access. v0.6.0: table.FS() (or .IO()) returns an
	// iceio.IO with Open(path) -> File (io.ReadCloser + ReaderAt).
	fs, err := h.Tbl.FS(ctx)
	if err != nil {
		return nil, fmt.Errorf("table io: %w", err)
	}
	f, err := fs.Open(ctx, path)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", path, err)
	}
	defer f.Close()
	var buf []byte
	tmp := make([]byte, 1<<20)
	for {
		n, rerr := f.Read(tmp)
		buf = append(buf, tmp[:n]...)
		if rerr != nil {
			if errors.Is(rerr, io.EOF) {
				break
			}
			return nil, fmt.Errorf("read %s: %w", path, rerr)
		}
	}
	return buf, nil
}

// WriteFile writes bytes to a path under the table location through the
// table's FileIO.
func (h *Handle) WriteFile(ctx context.Context, path string, data []byte) error {
	fs, err := h.Tbl.FS(ctx)
	if err != nil {
		return fmt.Errorf("table io: %w", err)
	}
	// This asserted a structural interface whose Create returned an anonymous
	// interface{Write;Close}. iceberg-go's Create returns a *named* FileWriter,
	// and Go requires exact signature identity for a method-set assertion — so
	// the assertion could never succeed against any FileIO, and every write
	// failed with "table io does not support writes" regardless of how the
	// catalog was configured. Asserting the real interface is the fix; the %T
	// is there so the next failure of this kind says what it actually got.
	wfs, ok := fs.(iceio.WriteFileIO)
	if !ok {
		return fmt.Errorf("table io does not support writes (%T)", fs)
	}
	w, err := wfs.Create(ctx, path)
	if err != nil {
		return fmt.Errorf("create %s: %w", path, err)
	}
	if _, err := w.Write(data); err != nil {
		_ = w.Close()
		return fmt.Errorf("write %s: %w", path, err)
	}
	return w.Close()
}

// WriteFrom streams a reader to a path under the table location through the
// table's FileIO.
//
// The difference from WriteFile is the whole point: WriteFile takes the bytes
// already in memory, so pushing a data file that way costs as much RAM as the
// file is large. A 2.6GB extract needed 2.6GB here, on a source system that was
// never sized for it, and the failure mode is an OOM at the very end of a run
// that has already done all its work.
func (h *Handle) WriteFrom(ctx context.Context, path string, r io.Reader) (int64, error) {
	fs, err := h.Tbl.FS(ctx)
	if err != nil {
		return 0, fmt.Errorf("table io: %w", err)
	}
	wfs, ok := fs.(iceio.WriteFileIO)
	if !ok {
		return 0, fmt.Errorf("table io does not support writes (%T)", fs)
	}
	w, err := wfs.Create(ctx, path)
	if err != nil {
		return 0, fmt.Errorf("create %s: %w", path, err)
	}
	n, err := io.Copy(w, r)
	if err != nil {
		_ = w.Close()
		return n, fmt.Errorf("write %s: %w", path, err)
	}
	// Closed explicitly rather than deferred: for an object store this is the
	// upload completing, so its error is the write's error.
	if err := w.Close(); err != nil {
		return n, fmt.Errorf("close %s: %w", path, err)
	}
	return n, nil
}

// DataLocation returns the directory new data files should be written
// under.
// Location is the table's own root, as the catalog reports it. A managed
// table's root is the catalog's to choose, which is what @table resolves
// against (see LandingPrefix).
func (h *Handle) Location() string {
	// SEAM: metadata accessor — Location() on table metadata.
	return strings.TrimRight(h.Tbl.Location(), "/")
}

// DataLocation is where this run's files go: what the table says, when it
// says anything, and the Iceberg default under its root otherwise.
//
// write.data.path is the table's own answer to "where do data files live",
// and a managed table can have a different one from its root. Unity's is:
// the table reports location <root>/tables/<uuid>/_iceberg, which is the
// metadata subtree, and write.data.path <root>/tables/<uuid>. It refuses a
// commit whose files sit under _iceberg, so following the location alone put
// every file somewhere the catalog would not accept it. This is also what
// -object-prefix @table resolves against, so the files land where the commit
// will be allowed to name them.
func (h *Handle) DataLocation() string {
	if p := strings.TrimRight(strings.TrimSpace(h.Tbl.Properties()[table.WriteDataPathKey]), "/"); p != "" {
		return p + "/data"
	}
	return h.Location() + "/data"
}

// DiscardOrphans deletes candidate files that the table's current snapshot
// does not reference — files this run wrote into the data location before a
// commit that never happened. The reference check first is what makes this
// safe on an ambiguous failure: if the commit actually landed despite the
// error, the files are live data and are left alone. Best-effort per file;
// individual removal failures count toward failed but do not stop the rest.
func (h *Handle) DiscardOrphans(ctx context.Context, candidates []string) (removed []string, failed int, err error) {
	if len(candidates) == 0 {
		return nil, 0, nil
	}
	// Re-read before judging: our view may predate the competing writer's
	// commit, and a stale plan would delete files someone else just made live.
	if rerr := h.Reload(ctx); rerr != nil {
		return nil, 0, fmt.Errorf("reload for cleanup: %w", rerr)
	}
	live := map[string]bool{}
	tasks, err := h.Tbl.Scan().PlanFiles(ctx)
	if err != nil {
		return nil, 0, fmt.Errorf("plan files for cleanup: %w", err)
	}
	for _, t := range tasks {
		live[t.File.FilePath()] = true
	}
	fs, err := h.Tbl.FS(ctx)
	if err != nil {
		return nil, 0, fmt.Errorf("table io: %w", err)
	}
	for _, p := range candidates {
		if live[p] {
			continue
		}
		if rerr := fs.Remove(ctx, p); rerr != nil {
			failed++
			continue
		}
		removed = append(removed, p)
	}
	return removed, failed, nil
}

// PartitionColumns names the columns the table's current spec partitions
// by with the identity transform, in spec order.
func (h *Handle) PartitionColumns() []string {
	spec := h.Tbl.Spec()
	schema := h.Tbl.Schema()
	var out []string
	for i := 0; i < spec.NumFields(); i++ {
		f := spec.Field(i)
		if _, ok := f.Transform.(iceberg.IdentityTransform); !ok {
			continue
		}
		for _, id := range f.SourceIDs {
			if col, ok := schema.FindColumnName(id); ok {
				out = append(out, col)
			}
		}
	}
	return out
}

// PartitionEqual is the predicate "column = value" typed the way the column
// is: a date as YYYY-MM-DD, an integer as digits, anything else as text.
// It is what a snapshot load deletes by before it adds the day's files.
func (h *Handle) PartitionEqual(column, value string) (iceberg.BooleanExpression, error) {
	f, ok := h.Tbl.Schema().FindFieldByName(column)
	if !ok {
		return nil, fmt.Errorf("column %q is not in %s", column, h.Tbl.Identifier())
	}
	ref := iceberg.Reference(column)
	switch f.Type.(type) {
	case iceberg.DateType:
		t, err := time.Parse("2006-01-02", value)
		if err != nil {
			return nil, fmt.Errorf("partition value %q for date column %s is not YYYY-MM-DD", value, column)
		}
		return iceberg.EqualTo(ref, iceberg.Date(t.Unix()/86400)), nil // #nosec G115 -- days since epoch of a YYYY-MM-DD date (years 0000-9999) is within +-3.7 million, far inside int32
	case iceberg.Int32Type:
		n, err := strconv.ParseInt(value, 10, 32)
		if err != nil {
			return nil, fmt.Errorf("partition value %q for int column %s is not an integer", value, column)
		}
		return iceberg.EqualTo(ref, int32(n)), nil
	case iceberg.Int64Type:
		n, err := strconv.ParseInt(value, 10, 64)
		if err != nil {
			return nil, fmt.Errorf("partition value %q for long column %s is not an integer", value, column)
		}
		return iceberg.EqualTo(ref, n), nil
	case iceberg.StringType:
		return iceberg.EqualTo(ref, value), nil
	}
	return nil, fmt.Errorf("column %s is %s; a snapshot partitions by a date, integer or string column", column, f.Type)
}

// awsEnvFrom puts a catalog's region and credentials where the AWS SDK's
// default chain looks for them, when nothing is there already.
//
// A Glue catalog resolves its tables' files through the SDK's own
// configuration rather than the catalog properties: the first cloud
// snapshot had s3.region in its properties, by reference from Vault, and
// its first shard was refused at CreateMultipartUpload with "region was not
// a valid DNS name" — the properties were the declaration, and the SDK had
// not seen them. A process that already has the environment (a pod with a
// role) keeps it.
func awsEnvFrom(props iceberg.Properties) {
	set := func(env string, keys ...string) {
		if os.Getenv(env) != "" {
			return
		}
		for _, k := range keys {
			if v := props[k]; v != "" {
				os.Setenv(env, v)
				return
			}
		}
	}
	set("AWS_REGION", "glue.region", "s3.region", "client.region")
	set("AWS_ACCESS_KEY_ID", "glue.access-key-id", "s3.access-key-id")
	set("AWS_SECRET_ACCESS_KEY", "glue.secret-access-key", "s3.secret-access-key")
	set("AWS_SESSION_TOKEN", "glue.session-token", "s3.session-token")
}
