import { useState } from "react";
import { api, type ContractResult, type Draft, type Field } from "./api";

/** Destination, load semantics, flow — the rest of the contract.
 *
 * Classification produces one block of nine. A tool that stopped there would
 * leave the actual contract to be written by hand, which is the work it exists
 * to remove. */
const FLOWS = [
  "extract-ingest",
  "extract-transfer-ingest",
  "transfer-ingest",
  "ingest-only",
] as const;

export function ContractPanel({
  draft,
  fields,
  onChange,
  onSave,
  onRender,
  rendered,
  saving,
}: {
  draft: Draft;
  fields: Field[];
  onChange: (patch: Partial<Draft>) => void;
  onSave: () => void;
  onRender: () => void;
  rendered: ContractResult | null;
  saving: boolean;
}) {
  const [copied, setCopied] = useState(false);
  const keyed = draft.load_mode === "upsert" || draft.load_mode === "scd2";
  const transfers =
    draft.flow === "extract-transfer-ingest" || draft.flow === "transfer-ingest";

  const toggleKey = (name: string) =>
    onChange({
      load_keys: draft.load_keys.includes(name)
        ? draft.load_keys.filter((k) => k !== name)
        : [...draft.load_keys, name],
    });

  return (
    <>
      <section className="panel">
        <h2>6 · Destination and load</h2>
        <p className="hint">
          Where it lands and how it merges. <code>upsert</code> and{" "}
          <code>scd2</code> need keys; <code>append</code> does not. The flow
          decides which stages run at all — pick <code>extract-transfer-ingest</code>{" "}
          only if the data crosses to object storage on the way.
        </p>

        <div className="row" style={{ marginTop: 0 }}>
          <label className="lbl">flow</label>
          <select value={draft.flow} onChange={(e) => onChange({ flow: e.target.value })}>
            {FLOWS.map((f) => <option key={f} value={f}>{f}</option>)}
          </select>

          <label className="lbl">format</label>
          <select
            value={draft.dest_format}
            onChange={(e) => onChange({ dest_format: e.target.value })}
          >
            <option value="iceberg">iceberg</option>
            <option value="delta">delta</option>
          </select>

          <label className="lbl">load</label>
          <select
            value={draft.load_mode}
            onChange={(e) => onChange({ load_mode: e.target.value })}
          >
            <option value="append">append</option>
            <option value="upsert">upsert</option>
            <option value="scd2">scd2</option>
          </select>
        </div>

        <div className="row">
          <input
            className="text"
            placeholder="target table, e.g. raw.customers"
            value={draft.dest_table ?? ""}
            onChange={(e) => onChange({ dest_table: e.target.value })}
          />
          <input
            className="text"
            placeholder="catalog uri"
            value={draft.catalog_uri ?? ""}
            onChange={(e) => onChange({ catalog_uri: e.target.value })}
          />
          <input
            className="text"
            placeholder="catalog props ref, e.g. env:CATALOG_PROPS"
            value={draft.catalog_props_ref ?? ""}
            onChange={(e) => onChange({ catalog_props_ref: e.target.value })}
          />
        </div>

        {keyed && (
          <div className="subpanel">
            <p className="hint" style={{ marginBottom: 8 }}>
              Merge keys for <code>{draft.load_mode}</code> — which columns identify a row.
            </p>
            <div className="chips">
              {fields.map((f) => (
                <button
                  key={f.name}
                  className="chip"
                  aria-pressed={draft.load_keys.includes(f.name)}
                  onClick={() => toggleKey(f.name)}
                >
                  {f.name}
                </button>
              ))}
            </div>
            {draft.load_keys.length === 0 && (
              <p className="warnline">
                {draft.load_mode} with no keys cannot identify a row to merge onto.
              </p>
            )}
          </div>
        )}

        {transfers && (
          <div className="subpanel">
            <p className="hint" style={{ marginBottom: 8 }}>
              This flow crosses to object storage, so the transfer block is required.
            </p>
            <div className="row" style={{ marginTop: 0 }}>
              <select
                value={draft.transfer_provider ?? "azure"}
                onChange={(e) => onChange({ transfer_provider: e.target.value })}
              >
                <option value="azure">azure</option>
                <option value="aws">aws</option>
                <option value="gcs">gcs</option>
                <option value="s3compat">s3compat</option>
              </select>
              <input
                className="text"
                placeholder="bucket"
                value={draft.transfer_bucket ?? ""}
                onChange={(e) => onChange({ transfer_bucket: e.target.value })}
              />
              <input
                className="text"
                placeholder="auth ref, e.g. env:AZURE_AUTH"
                value={draft.transfer_auth_ref ?? ""}
                onChange={(e) => onChange({ transfer_auth_ref: e.target.value })}
              />
            </div>
          </div>
        )}

        <div className="row">
          <label className="lbl">watermark</label>
          <select
            value={draft.watermark_column ?? ""}
            onChange={(e) => onChange({ watermark_column: e.target.value || null })}
          >
            <option value="">none (full extract each run)</option>
            {fields.map((f) => <option key={f.name} value={f.name}>{f.name}</option>)}
          </select>
          <input
            className="text"
            placeholder="accepted by — who reviewed the classification"
            value={draft.accepted_by ?? ""}
            onChange={(e) => onChange({ accepted_by: e.target.value || null })}
          />
        </div>
      </section>

      <section className="panel">
        <h2>8 · Contract</h2>
        <p className="hint">
          The whole document — source, schema, extract, destination, policy, run and
          tokenization — validated by <code>snook-run</code> itself rather than by a
          second implementation of its rules that would drift.
        </p>
        <div className="row" style={{ marginTop: 0 }}>
          <button className="ghost" onClick={onSave} disabled={saving}>
            {saving ? "Saving…" : "Save draft"}
          </button>
          <button className="primary" onClick={onRender} disabled={saving}>
            Generate and validate
          </button>
          {rendered && (
            <span className={rendered.validation.ok ? "badge agree" : "badge disagree"}>
              {rendered.validation.ok === null
                ? "validator unavailable"
                : rendered.validation.ok
                  ? "valid"
                  : "invalid"}
            </span>
          )}
        </div>

        {rendered && (
          <>
            {rendered.warnings.map((w) => (
              <p className="warnline" key={w}>{w}</p>
            ))}
            <pre style={{ marginTop: 12 }}>{rendered.validation.detail}</pre>
            <div className="row">
              <button
                className="ghost"
                onClick={() => {
                  navigator.clipboard?.writeText(rendered.yaml);
                  setCopied(true);
                  setTimeout(() => setCopied(false), 1500);
                }}
              >
                {copied ? "Copied" : "Copy YAML"}
              </button>
              <span className="muted">Commit it beside the other job contracts.</span>
            </div>
            <pre>{rendered.yaml}</pre>
          </>
        )}
      </section>
    </>
  );
}
