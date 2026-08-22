import { type AddedColumn } from "./../api";
import { MappingPanel } from "./Mapping";
import { DestinationPanel } from "./Destination";
import { useEffect, useState } from "react";
import {
  api, type ContractResult, type DQProblem, type DQSuggestion,
  type Draft, type Field, type Proposal, type WriteResult,
} from "./../api";

type Rule = {
  check: string; column?: string; columns?: string[]; values?: string[];
  pattern?: string; min?: number | null; max?: number | null;
  value?: number | null; on_fail: string;
};

const COLUMN_CHECKS = ["not_null", "accepted_values", "accepted_range", "matches_pattern", "max_length"];
const AGGREGATE_CHECKS = ["unique", "row_count_min", "row_count_delta_pct_max"];

const needs = (c: string) => ({
  column: ["accepted_values", "accepted_range", "matches_pattern", "max_length"].includes(c),
  columns: ["not_null", "unique"].includes(c),
  values: c === "accepted_values",
  pattern: c === "matches_pattern",
  value: ["max_length", "row_count_min", "row_count_delta_pct_max"].includes(c),
  bounds: c === "accepted_range",
});

// The locations a deployed run reads and writes. Anything not listed here is
// the same everywhere by definition.
const PATH_FIELDS: [string, string, string][] = [
  ["data", "Data", "/mnt/mainframe/drop/CUSTOMER.EBCDIC"],
  ["copybook", "Copybook", "/mnt/mainframe/copybooks/customer.cpy"],
  ["path", "File", "/mnt/landing/customer.parquet"],
  ["landed_prefix", "Landed prefix", "s3://prod-landing/customer"],
];

export function ContractPage({
  draft, fields, proposals, accepted, onChange, onRender, onWrite, rendered, saving,
  onRename, onSkip, onAddedChange, mappingKey, saved,
}: {
  draft: Draft;
  fields: Field[];
  onRename: (sourceName: string, alias: string) => void;
  onSkip: (sourceName: string, skip: boolean) => void;
  onAddedChange: (next: AddedColumn[]) => void;
  mappingKey: number;
  proposals: Proposal[];
  /** The decisions as they stand on the Classify step, saved or not. */
  accepted: { name: string; class: string; mode: string }[];
  onChange: (patch: Partial<Draft>) => void;
  onRender: () => void;
  onWrite: (path: string) => Promise<WriteResult>;
  rendered: ContractResult | null;
  saving: boolean;
  saved: boolean;
}) {
  const [writePath, setWritePath] = useState("");
  const [written, setWritten] = useState<string | null>(null);
  const [writeError, setWriteError] = useState<string | null>(null);
  const [suggestions, setSuggestions] = useState<DQSuggestion[]>([]);
  const [problems, setProblems] = useState<DQProblem[]>([]);
  const [dqError, setDqError] = useState<string | null>(null);
  // A copy that worked and a clipboard the browser refused looked identical:
  // nothing happened, and the rejected promise went nowhere.
  const [copied, setCopied] = useState<string | null>(null);
  const rules = (draft.dq_rules ?? []) as Rule[];

  useEffect(() => {
    if (!fields.length) return;
    api.dqSuggest(fields, proposals).then((r) => setSuggestions(r.suggestions))
      .catch((e) => setDqError(`suggestions unavailable: ${e instanceof Error ? e.message : String(e)}`));
  }, [fields, proposals]);

  useEffect(() => {
    if (!rules.length) { setProblems([]); return; }
    // No problems reported and no check performed look the same, and the
    // second must never read as the first.
    api.dqValidate(rules, fields)
      .then((r) => { setProblems(r.problems); setDqError(null); })
      .catch((e) => setDqError(`rules could not be checked: ${e instanceof Error ? e.message : String(e)}`));
  }, [draft.dq_rules, fields]);

  const setRules = (r: Rule[]) => onChange({ dq_rules: r as never[] });
  const patchRule = (i: number, p: Partial<Rule>) =>
    setRules(rules.map((r, j) => (j === i ? { ...r, ...p } : r)));

  // What the contract says, falling back to what has been accepted in this
  // session for a draft that has not been saved yet.
  // The decisions on the Classify step, which are the truth here, and the
  // ones on the last save, which are all that survives a reload. Reading only
  // the saved copy hid the two budgets below until after a save — which is
  // exactly the moment somebody has stopped thinking about them.
  const protectedCols = accepted.length
    ? accepted
    : ((draft.tokenization_columns ?? []) as unknown as
        { name: string; class: string; mode: string }[]);
  const tokenizedCount = protectedCols.length;

  // The framing, not the encoding and not whether a copybook exists — a
  // copybook describes RDW and BDW files too. Only fixed-width records divide
  // without being read first.
  const describedSource = Boolean(
    (draft.copybook ?? "").trim() || (draft.layout ?? []).length,
  );
  const fixedLengthSource =
    describedSource && (draft.record_format ?? "fixed") === "fixed";

  const keyed = draft.load_mode === "upsert";
  const envPaths = draft.env_paths ?? {};
  const envNames = Object.keys(envPaths).sort();
  const transfers = draft.flow === "extract-transfer-ingest" || draft.flow === "transfer-ingest";

  return (
    <div className="page-stack">
      <div className="intro-row">
        <div>
          <h2>Contract</h2>
          <p>
            {/* The draft's own count, not the count of decisions taken in this
                session. Those are empty for a contract that was opened rather
                than authored just now, so this line used to read "0 tokenized
                columns" directly above a table showing a tokenized one. */}
            {tokenizedCount} tokenized column{tokenizedCount === 1 ? "" : "s"} ·{" "}
            {fields.length} field{fields.length === 1 ? "" : "s"} · validated by snook-run
          </p>
        </div>
        <div className="contract-actions">
          <button className="primary-button" onClick={onRender} disabled={saving}>
            Validate and save
          </button>
          <details className="disclosure write-by-path">
            <summary>Write to a path instead</summary>
            <div className="disclosure-body">
              <p>
                Validate and save asks for a folder the first time and
                remembers it. This is for when there is no desktop to raise a
                dialog on, or for a one-off somewhere else.
              </p>
              <div className="inline-actions">
                <input
                  aria-label="Where to write the contract file"
                  value={writePath}
                  placeholder="/path/to/contracts  or  …/claims.yaml"
                  onChange={(e) => setWritePath(e.target.value)}
                />
                <button
                  className="secondary-button"
                  onClick={async () => {
                    setWritten(null);
                    setWriteError(null);
                    try {
                      const r = await onWrite(writePath);
                      setWritten(`${r.replaced ? "Replaced" : "Wrote"} ${r.path} (${r.bytes} bytes)`);
                    } catch (e: any) {
                      setWriteError(e?.message ?? String(e));
                    }
                  }}
                  disabled={saving || !writePath.trim()}
                >
                  Write
                </button>
              </div>
            </div>
          </details>
        </div>
      </div>

      {written && (
        <p className="inline-notice">
          {written} — this is the file snook-run executes, and the one to commit.
        </p>
      )}
      {writeError && (
        <p className="inline-notice error">Not written: {writeError}</p>
      )}

      <MappingPanel
        draftName={draft.name}
        fields={fields}
        onRename={onRename}
        onSkip={onSkip}
        added={draft.added_columns ?? []}
        onAddedChange={onAddedChange}
        reloadKey={mappingKey}
        saved={saved}
      />

      <DestinationPanel
        draft={draft}
        onChange={onChange}
        sourceColumns={fields.filter((f) => !f.skip).map((f) => f.target || f.name)}
      />

      <div className="authoring-panel">
      <div className="repeat-list">
        <header>
          <div>
            <span className="eyebrow">Paths elsewhere</span>
            <h3>
              {envNames.length === 0
                ? "Same everywhere"
                : `${envNames.length} environment${envNames.length === 1 ? "" : "s"}`}
            </h3>
            <p>
              The paths above are where these files are on this machine, and
              they are what every environment uses. An environment that keeps
              them somewhere else states only what differs — leave this empty
              and the pipeline runs the same everywhere.
            </p>
          </div>
          <button
            className="secondary-button"
            onClick={() => {
              const name = (prompt("Environment name, e.g. prod") ?? "").trim();
              if (!name) return;
              if (envPaths[name]) return;
              onChange({ env_paths: { ...envPaths, [name]: {} } });
            }}
          >
            Add environment
          </button>
        </header>

        {envNames.length === 0 ? (
          <p className="empty-inline">
            Add an environment only where the paths differ.
          </p>
        ) : (
          envNames.map((env) => (
            <div className="repeat-row" key={env}
                 style={{ gridTemplateColumns: "minmax(0, 1fr)" }}>
              <div className="inline-actions" style={{ justifyContent: "space-between" }}>
                <strong className="mono">{env}</strong>
                <button
                  className="danger-button"
                  onClick={() => {
                    const next = { ...envPaths };
                    delete next[env];
                    onChange({ env_paths: next });
                  }}
                >
                  Remove
                </button>
              </div>
              <div className="form-grid" style={{ marginTop: 10 }}>
                {PATH_FIELDS.map(([key, label, hint]) => (
                  <label key={key}>
                    {label}
                    <input
                      placeholder={hint}
                      value={envPaths[env]?.[key] ?? ""}
                      onChange={(e) =>
                        onChange({
                          env_paths: {
                            ...envPaths,
                            [env]: { ...envPaths[env], [key]: e.target.value },
                          },
                        })}
                    />
                    <small>Empty inherits what is authored above.</small>
                  </label>
                ))}
              </div>
            </div>
          ))
        )}
      </div>
      </div>

      <div className="authoring-panel">
        <header>
          <div>
            <span className="eyebrow">Destination</span>
            <h3>How it merges</h3>
          </div>
        </header>
        <div className="form-grid">
          <label>
            Flow
            <select value={draft.flow} onChange={(e) => onChange({ flow: e.target.value })}>
              {/* direct-ingest is the flow: the platform runs where the data
                  is, writes Parquet at the destination prefix and commits it by
                  reference. Every source works this way — a database is read, a
                  CSV converted, a Parquet file copied — so there is no cluster
                  and nothing deployed next to the warehouse. The rest are kept
                  because existing contracts name them; they stage the dataset
                  through an extra copy to get to the same place. */}
              <option value="direct-ingest">direct-ingest (recommended)</option>
              <option value="extract-ingest">extract-ingest (staged)</option>
              <option value="extract-transfer-ingest">extract-transfer-ingest (staged)</option>
              <option value="transfer-ingest">transfer-ingest (staged)</option>
              <option value="ingest-only">ingest-only (staged)</option>
            </select>
          </label>
          <label>
            Format
            <select value={draft.dest_format} onChange={(e) => onChange({ dest_format: e.target.value })}>
              <option value="iceberg">iceberg</option>
              <option value="delta">delta</option>
            </select>
          </label>
          <label>
            Load mode
            <select value={draft.load_mode} onChange={(e) => onChange({ load_mode: e.target.value })}>
              <option value="append">append</option>
              <option value="upsert">upsert</option>
            </select>
          </label>
          {(draft.load_mode === "append" || draft.flow === "direct-ingest") && (
            // There was no field for this at all, so the UI's own default load
            // mode produced a contract that read the whole source and then
            // refused to load it. Shown only where it is required, because it
            // means nothing for upsert.
            <label>
              Landed prefix
              <input
                value={draft.landed_prefix ?? ""}
                placeholder="s3://bucket/landed  ·  file:///path/landed"
                onChange={(e) => onChange({ landed_prefix: e.target.value || null })}
              />
            </label>
          )}
          <label>
            Watermark column
            <select
              value={draft.watermark_column ?? ""}
              onChange={(e) => onChange({ watermark_column: e.target.value || null })}
            >
              <option value="">none — full extract each run</option>
              {fields.map((f) => <option key={f.name} value={f.name}>{f.name}</option>)}
            </select>
          </label>
          <label>
            Split strategy
            <select
              value={draft.split_strategy ?? ""}
              onChange={(e) => onChange({ split_strategy: e.target.value || null })}
            >
              <option value="">let the extractor choose</option>
              <option value="range">range</option>
              <option value="ntile">ntile</option>
              <option value="pagination">pagination</option>
            </select>
            <small>
                How a parallel read is divided. The extractor's own choice is right nearly always.
              </small>
          </label>
          <label>
            Shard size (MB)
            <input
              type="number"
              min={0}
              placeholder="128"
              value={draft.shard_bytes ? Math.round(draft.shard_bytes / (1024 * 1024)) : ""}
              onChange={(e) => {
                const mb = Number(e.target.value);
                onChange({ shard_bytes: mb > 0 ? mb * 1024 * 1024 : 0 });
              }}
            />
            <small>
                The output rolls to a new file at about this size. Empty uses 128MB.
              </small>
          </label>
          {fixedLengthSource && (
            <label>
              Decode workers
              <input
                type="number"
                min={0}
                max={64}
                placeholder="1"
                value={draft.decode_workers || ""}
                onChange={(e) => {
                  const n = Number(e.target.value);
                  onChange({ decode_workers: n > 0 ? n : 0 });
                }}
              />
              <small>
                How many stretches of the file are decoded at once. Empty reads on one core.
              </small>
            </label>
          )}
          <label>
            Batch size (rows)
            <input
              type="number"
              min={0}
              max={1000000}
              placeholder="8192"
              value={draft.batch_rows || ""}
              onChange={(e) => {
                const n = Number(e.target.value);
                onChange({ batch_rows: n > 0 ? n : 0 });
              }}
            />
            <small>
                How many records are decoded before the batch moves on. Empty uses 8192.
              </small>
          </label>
          {protectedCols.some((c) => c.mode && c.mode !== "none") && (
            <label>
              Tokenization workers
              <input
                type="number"
                min={0}
                max={64}
                placeholder="4"
                value={draft.tokenize_workers || ""}
                onChange={(e) => {
                  const n = Number(e.target.value);
                  onChange({ tokenize_workers: n > 0 ? n : 0 });
                }}
              />
              <small>
                How much of the source host's CPU tokenizing may use. Empty uses 4.
              </small>
            </label>
          )}
          {protectedCols.some((c) => c.mode === "vault-token") && (
            <label>
              Vault requests in flight
              <input
                type="number"
                min={0}
                max={64}
                placeholder="4"
                value={draft.vault_concurrency || ""}
                onChange={(e) => {
                  const n = Number(e.target.value);
                  onChange({ vault_concurrency: n > 0 ? n : 0 });
                }}
              />
              <small>
                How many tokenize requests stay open at once — load on the vault, not this host. Empty uses 4.
              </small>
            </label>
          )}
          {protectedCols.some((c) => c.mode === "vault-token") && (
            <label>
              Values per vault request
              <input
                type="number"
                min={0}
                max={1000000}
                placeholder="10000"
                value={draft.vault_window || ""}
                onChange={(e) => {
                  const n = Number(e.target.value);
                  onChange({ vault_window: n > 0 ? n : 0 });
                }}
              />
              <small>
                How many card numbers ride in one request, and so one vault transaction. Empty uses 10000.
              </small>
            </label>
          )}
          <label>
            Schema evolution
            <select
              value={draft.schema_evolution ?? "none"}
              onChange={(e) => onChange({ schema_evolution: e.target.value })}
            >
              <option value="none">fail</option>
              <option value="add">add missing columns</option>
              <option value="force">force</option>
            </select>
            <small>
                What happens when the extract carries a column the table does not have.
              </small>
          </label>
          <label>
            Description
            <input
              value={draft.description ?? ""}
              placeholder="what this pipeline is for, and who owns it"
              onChange={(e) => onChange({ description: e.target.value || null })}
            />
            <small>
                Travels into the contract and the run manifest, where lineage reads it.
              </small>
          </label>
          <label>
            Accepted by
            <input
              value={draft.accepted_by ?? ""}
              placeholder="who reviewed the classification"
              onChange={(e) => onChange({ accepted_by: e.target.value || null })}
            />
          </label>
        </div>

        <details className="disclosure">
          <summary>What these settings cost</summary>
          <div className="disclosure-body">
            <p>
              Measured on 50 million records of wide EBCDIC on a 12-core laptop.
              Another machine will differ; the shape of the curves will not.
            </p>
            <p>
              <strong>Decode workers</strong> divides the file by arithmetic, so
              it needs fixed-length records. One worker took 17.6 minutes, eight
              took 4.3, and past eight it stopped paying.
            </p>
            <p>
              <strong>Batch size</strong> is the unit every later stage works in,
              so it also sets how much work one vault round trip carries. It is
              not free: every decode worker holds a batch, so it multiplies by
              the workers before it becomes memory. 32768 measured 13% faster for
              twice the memory; 100000 was no faster for six times.
            </p>
            <p>
              <strong>Shard size</strong> decides memory while writing against
              the number of objects created. With a cloud destination each shard
              leaves as it completes, so nothing accumulates locally.
            </p>
            <p>
              <strong>Vault window</strong> and <strong>vault concurrency</strong>{" "}
              work together: a batch is split to fill the requests in flight, so
              8192 rows at 4 in flight arrive as four requests of 2048, not one
              of 8192. Each request is one transaction at the vault, and each
              waits for the standby to confirm before returning.
            </p>
            <p>
              <strong>Tokenize workers</strong> is CPU on the host running the
              job; <strong>vault concurrency</strong> is load on the vault, which
              is shared with whatever else is authorising card traffic. The gain
              from more workers flattens past about six.
            </p>
          </div>
        </details>

        {keyed && (
          <div className="repeat-list">
            <header>
              <div>
                <span className="eyebrow">Merge keys</span>
                <p>Which columns identify a row for {draft.load_mode}.</p>
              </div>
            </header>
            <div className="pills">
              {fields.map((f) => (
                <button
                  key={f.name}
                  className="pill"
                  aria-pressed={draft.load_keys.includes(f.name)}
                  onClick={() => onChange({
                    load_keys: draft.load_keys.includes(f.name)
                      ? draft.load_keys.filter((k) => k !== f.name)
                      : [...draft.load_keys, f.name],
                  })}
                >
                  {f.name}
                </button>
              ))}
            </div>
            {draft.load_keys.length === 0 && (
              <p className="inline-notice" style={{ margin: 0 }}>
                {draft.load_mode} with no keys cannot identify a row to merge onto.
              </p>
            )}
          </div>
        )}

        {draft.load_mode === "scd2" && (
          <div className="repeat-list">
            <header>
              <div>
                <span className="eyebrow">History</span>
                <p>
                  scd2 keeps old versions instead of overwriting them. The engine
                  refuses the contract without a column to order them by.
                </p>
              </div>
            </header>
            <div className="form-grid">
              <label>
                Effective from
                <select
                  value={draft.scd2_effective_from ?? ""}
                  onChange={(e) =>
                    onChange({ scd2_effective_from: e.target.value || null })}
                >
                  <option value="">— choose a timestamp column —</option>
                  {fields.map((f) => (
                    <option key={f.name} value={f.name}>{f.target || f.name}</option>
                  ))}
                </select>
                <small>Which column says when a version started.</small>
              </label>
              <label>
                Effective to
                <input
                  placeholder="EFFECTIVE_TO"
                  value={draft.scd2_effective_to_column ?? ""}
                  onChange={(e) =>
                    onChange({ scd2_effective_to_column: e.target.value || null })}
                />
                <small>
                Where a version's end is written. Empty uses EFFECTIVE_TO.
              </small>
              </label>
              <label>
                Current flag
                <input
                  placeholder="optional"
                  value={draft.scd2_current_flag_column ?? ""}
                  onChange={(e) =>
                    onChange({ scd2_current_flag_column: e.target.value || null })}
                />
                <small>Optional column marking the live version.</small>
              </label>
              <label>
                Still current means
                <input
                  placeholder="9999-12-31T00:00:00"
                  value={draft.scd2_end_of_time ?? ""}
                  onChange={(e) => onChange({ scd2_end_of_time: e.target.value || null })}
                />
                <small>The value an open-ended version carries.</small>
              </label>
            </div>
            <p className="eyebrow" style={{ margin: "10px 0 6px" }}>Track columns</p>
            <p className="status-text" style={{ margin: "0 0 8px" }}>
              A change in one of these opens a new version. Everything else is
              updated in place. Choosing none tracks every column.
            </p>
            <div className="chip-row">
              {fields.map((f) => {
                const on = (draft.scd2_track_columns ?? []).includes(f.name);
                return (
                  <button
                    key={f.name}
                    className={`chip${on ? " is-on" : ""}`}
                    aria-pressed={on}
                    onClick={() => onChange({
                      scd2_track_columns: on
                        ? (draft.scd2_track_columns ?? []).filter((k) => k !== f.name)
                        : [...(draft.scd2_track_columns ?? []), f.name],
                    })}
                  >
                    {f.target || f.name}
                  </button>
                );
              })}
            </div>
            {!draft.scd2_effective_from && (
              <p className="inline-notice" style={{ margin: "10px 0 0" }}>
                Without this the contract will not validate.
              </p>
            )}
          </div>
        )}

        {transfers && (
          <div className="repeat-list">
            <header>
              <div>
                <span className="eyebrow">Transfer</span>
                <p>This flow crosses to object storage, so the block is required.</p>
              </div>
            </header>
            <div className="form-grid">
              <label>
                Provider
                <select
                  value={draft.transfer_provider ?? "azure"}
                  onChange={(e) => onChange({ transfer_provider: e.target.value })}
                >
                  <option value="azure">azure</option><option value="aws">aws</option>
                  <option value="gcs">gcs</option><option value="s3compat">s3compat</option>
                </select>
              </label>
              <label>
                Bucket
                <input
                  value={draft.transfer_bucket ?? ""}
                  onChange={(e) => onChange({ transfer_bucket: e.target.value })}
                />
              </label>
              <label>
                Auth ref
                <input
                  value={draft.transfer_auth_ref ?? ""}
                  placeholder="env:AZURE_AUTH"
                  onChange={(e) => onChange({ transfer_auth_ref: e.target.value })}
                />
              </label>
            </div>
          </div>
        )}
      </div>

      <div className="authoring-panel">
        <header>
          <div>
            <span className="eyebrow">Data quality</span>
            <h3>{rules.length} rule{rules.length === 1 ? "" : "s"}</h3>
          </div>
          <div className="button-group">
            <select value="" onChange={(e) => {
              if (!e.target.value) return;
              const base: Rule = { check: e.target.value, on_fail: "fail" };
              if (needs(e.target.value).columns) base.columns = [];
              setRules([...rules, base]);
            }}
            aria-label="Add a column check">
              <option value="">Add column check…</option>
              {COLUMN_CHECKS.map((c) => <option key={c} value={c}>{c}</option>)}
            </select>
            <select value="" onChange={(e) => {
              if (!e.target.value) return;
              const base: Rule = { check: e.target.value, on_fail: "fail" };
              if (needs(e.target.value).columns) base.columns = [];
              setRules([...rules, base]);
            }}
            aria-label="Add a aggregate check">
              <option value="">Add aggregate check…</option>
              {AGGREGATE_CHECKS.map((c) => <option key={c} value={c}>{c}</option>)}
            </select>
          </div>
        </header>

        {dqError && (
          <p className="inline-notice error" style={{ margin: 0 }}>{dqError}</p>
        )}
        {suggestions.length > 0 && (
          <div className="repeat-list" style={{ marginTop: 0, paddingTop: 0, borderTop: 0 }}>
            {suggestions.map((s, i) => {
              const r = s.rule as unknown as Rule;
              const already = rules.some((x) => x.check === r.check && (x.column ?? "") === (r.column ?? ""));
              return (
                <div className="suggestion-row" key={i}>
                  <div>
                    <strong className="mono">{r.check}{r.column ? ` · ${r.column}` : ""}</strong>
                    <p>{s.why}</p>
                  </div>
                  <button className="secondary-button" disabled={already}
                          onClick={() => setRules([...rules, r])}>
                    {already ? "Added" : "Add"}
                  </button>
                </div>
              );
            })}
          </div>
        )}

        {rules.length === 0 ? (
          <p className="empty-inline">
            No rules. Valid without them — but an extract that silently returns nothing,
            or a column that quietly starts arriving null, will load without complaint.
          </p>
        ) : (
          <div className="repeat-list">
            {rules.map((rule, i) => {
              const n = needs(rule.check);
              const probs = problems.filter((p) => p.index === i);
              return (
                <div key={i}>
                  <div className={`repeat-row rule-row${probs.length ? " invalid" : ""}`}>
                    <label>Check<input value={rule.check} disabled /></label>
                    {n.column && (
                      <label>Column
                        <select value={rule.column ?? ""}
                                onChange={(e) => patchRule(i, { column: e.target.value })}>
                          <option value="">…</option>
                          {fields.map((f) => <option key={f.name} value={f.name}>{f.name}</option>)}
                        </select>
                      </label>
                    )}
                    {n.values && (
                      <label>Values
                        <input value={(rule.values ?? []).join(",")}
                               placeholder="M,F,U"
                               onChange={(e) => patchRule(i, {
                                 values: e.target.value.split(",").map((v) => v.trim()).filter(Boolean),
                               })} />
                      </label>
                    )}
                    {n.pattern && (
                      <label>Pattern
                        <input value={rule.pattern ?? ""}
                               onChange={(e) => patchRule(i, { pattern: e.target.value })} />
                      </label>
                    )}
                    {n.value && (
                      <label>Value
                        <input type="number" value={rule.value ?? ""}
                               onChange={(e) => patchRule(i, {
                                 value: e.target.value === "" ? null : Number(e.target.value),
                               })} />
                      </label>
                    )}
                    {n.bounds && (
                      <>
                        <label>Min
                          <input type="number" value={rule.min ?? ""}
                                 onChange={(e) => patchRule(i, {
                                   min: e.target.value === "" ? null : Number(e.target.value),
                                 })} />
                        </label>
                        <label>Max
                          <input type="number" value={rule.max ?? ""}
                                 onChange={(e) => patchRule(i, {
                                   max: e.target.value === "" ? null : Number(e.target.value),
                                 })} />
                        </label>
                      </>
                    )}
                    <label>On fail
                      <select value={rule.on_fail}
                              onChange={(e) => patchRule(i, { on_fail: e.target.value })}>
                        <option value="fail">fail</option><option value="warn">warn</option>
                      </select>
                    </label>
                    <button className="danger-button"
                            onClick={() => setRules(rules.filter((_, j) => j !== i))}>
                      Remove
                    </button>
                  </div>
                  {n.columns && (
                    <div className="pills" style={{ marginTop: 8 }}>
                      {fields.map((f) => (
                        <button key={f.name} className="pill"
                                aria-pressed={(rule.columns ?? []).includes(f.name)}
                                onClick={() => patchRule(i, {
                                  columns: (rule.columns ?? []).includes(f.name)
                                    ? (rule.columns ?? []).filter((c) => c !== f.name)
                                    : [...(rule.columns ?? []), f.name],
                                })}>
                          {f.name}{!f.nullable && <small>NOT NULL</small>}
                        </button>
                      ))}
                    </div>
                  )}
                  {probs.map((p, k) => (
                    <p className="inline-notice" style={{ margin: "8px 0 0" }} key={k}>{p.problem}</p>
                  ))}
                </div>
              );
            })}
          </div>
        )}

        <details className="disclosure">
          <summary>Why shape is checked here</summary>
          <div className="disclosure-body">
            <p>
              The engine validates the check name and <code>on_fail</code> and nothing
              else, so <code>{"{check: accepted_values, on_fail: fail}"}</code> with no
              column is a valid contract that ships and enforces nothing. A gate somebody
              relies on and nothing enforces is worse than no gate.
            </p>
          </div>
        </details>
      </div>

      {rendered && (
        <div className="panel">
          <header>
            <div>
              <span className="eyebrow">snook-run validate</span>
              <h3>{rendered.validation.ok === null ? "Validator unavailable"
                : rendered.validation.ok ? "Valid" : "Invalid"}</h3>
            </div>
            <button
              className="secondary-button"
              onClick={async () => {
                try {
                  await navigator.clipboard.writeText(rendered.yaml);
                  setCopied("Copied");
                } catch {
                  setCopied("Blocked — select the text below");
                }
                setTimeout(() => setCopied(null), 2500);
              }}
            >
              {copied ?? "Copy YAML"}
            </button>
          </header>
          <div className="panel-body">
            {rendered.warnings.map((w) => (
              <p className="inline-notice" style={{ margin: "0 0 10px" }} key={w}>{w}</p>
            ))}
            <pre className="mono" style={{ margin: 0 }}>{rendered.validation.detail}</pre>
          </div>
          <pre className="yaml-out">{rendered.yaml}</pre>
        </div>
      )}
    </div>
  );
}
