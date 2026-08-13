import { useEffect, useState } from "react";
import { api, type ColumnMapping, type Field } from "./../api";

/** Every column: where it comes from, what it becomes, what happens in between.
 *
 * This used to be visible only after a classification run, which meant a
 * pipeline loaded from disk showed no columns at all — the one case where you
 * most want to look, because you did not write it.
 *
 * The alias is editable here rather than on a separate screen: renaming a column
 * is a decision about the mapping, and it is made while looking at the source
 * name next to the destination name. */
export function MappingPanel({
  draftName,
  fields,
  onRename,
  onSkip,
  reloadKey,
}: {
  draftName: string;
  fields: Field[];
  onRename: (sourceName: string, alias: string) => void;
  onSkip: (sourceName: string, skip: boolean) => void;
  reloadKey: number;
}) {
  const [mapping, setMapping] = useState<ColumnMapping | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!draftName) return;
    api
      .mapping(draftName)
      .then(setMapping)
      .catch((e) => setError(e instanceof Error ? e.message : String(e)));
  }, [draftName, reloadKey]);

  // Fall back to the draft's own fields so the table is never empty while the
  // mapping is in flight or the draft has not been saved yet.
  const rows =
    mapping?.columns ??
    fields.map((f) => ({
      skip: !!f.skip,
      source_name: f.name, source_type: f.type, source_descriptor: f.type,
      nullable: f.nullable, target_type_source: null,
      alias: null, target_name: f.name, target_type: null, in_table: false,
      data_class: null, mode: null, tweak_scope: null, classified_by: null,
      effect: null,
    }));

  return (
    <div className="authoring-panel">
      <header>
        <div>
          <span className="eyebrow">Columns</span>
          <h3>Source to destination</h3>
          <p>
            {rows.length} column{rows.length === 1 ? "" : "s"}
            {mapping
              ? ` · ${mapping.tokenized} tokenized · ${mapping.renamed} renamed`
                + (mapping.skipped ? ` · ${mapping.skipped} skipped` : "")
              : ""}
          </p>
        </div>
      </header>

      {error && <p className="form-error">{error}</p>}

      {mapping && !mapping.table_exists && (
        <p className="inline-notice" style={{ margin: "0 0 12px" }}>
          The destination table does not exist yet — nothing in this platform
          creates it. Types marked <em>planned</em> are the ones snook-extract
          recorded when it wrote the file, so they are what the table would need
          to accept; anything left <em>unknown</em> has never been written and is
          not guessed at here.
        </p>
      )}

      <div className="table-scroll">
        <table>
          <thead>
            <tr>
              <th>Write</th>
              <th>Source column</th>
              <th>Source type</th>
              <th>Alias</th>
              <th>Destination column</th>
              <th>Destination type</th>
              <th>Classification</th>
              <th>Protection</th>
            </tr>
          </thead>
          <tbody>
            {rows.map((c) => (
              <tr key={c.source_name} className={c.skip ? "is-skipped" : undefined}>
                <td>
                  <input
                    type="checkbox"
                    checked={!c.skip}
                    title={c.skip ? "Not written to the destination" : "Written to the destination"}
                    onChange={(e) => onSkip(c.source_name, !e.target.checked)}
                  />
                </td>
                <td>
                  <strong>{c.source_name}</strong>
                  {c.nullable === false && <small>required</small>}
                </td>
                <td className="mono">
                  <small title={c.source_descriptor ?? undefined}>{c.source_type}</small>
                  {c.source_descriptor && c.source_descriptor !== c.source_type && (
                    <small className="status-text">{c.source_descriptor}</small>
                  )}
                </td>
                <td>
                  <input
                    className="text"
                    style={{ minWidth: 130 }}
                    placeholder="—"
                    value={c.alias ?? ""}
                    disabled={c.skip}
                    onChange={(e) => onRename(c.source_name, e.target.value.trim())}
                  />
                </td>
                <td className="mono">
                  {c.skip ? (
                    <small className="status-text">not written</small>
                  ) : (
                    <>
                      {c.target_name}
                      {c.alias && <small className="status-text">renamed</small>}
                    </>
                  )}
                </td>
                <td className="mono">
                  {c.skip ? (
                    <small className="status-text">—</small>
                  ) : c.target_type ? (
                    <>
                      <small>{c.target_type}</small>
                      {c.target_type_source === 'planned' && (
                        <small className="status-text">planned</small>
                      )}
                    </>
                  ) : (
                    <small className="status-text">unknown</small>
                  )}
                  {mapping?.table_exists && !c.in_table && (
                    <small className="status-text warning">not on table</small>
                  )}
                </td>
                <td>
                  {c.data_class ? (
                    <span className="pill" aria-pressed>{c.data_class}</span>
                  ) : (
                    <small className="status-text">—</small>
                  )}
                </td>
                <td>
                  {c.mode ? (
                    <>
                      <span className="mono">{c.mode}</span>
                      {c.tweak_scope && <small>tweak: {c.tweak_scope}</small>}
                      {c.classified_by && <small>by {c.classified_by}</small>}
                    </>
                  ) : (
                    <small className="status-text">passthrough</small>
                  )}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      {mapping && mapping.unmatched_table_columns.length > 0 && (
        <p className="inline-notice" style={{ margin: "12px 0 0" }}>
          On the table but not written by this contract:{" "}
          {mapping.unmatched_table_columns.map((c) => c.name).join(", ")}. Either
          the pipeline stopped writing them, or a rename landed somewhere
          unintended.
        </p>
      )}

      <details className="disclosure">
        <summary>Skipping a column</summary>
        <p>
          An unticked column is left out of the written file entirely, rather
          than written and ignored, so nothing downstream has to know it existed.
          It stays in the contract's schema and in the fingerprint, because the
          column is still there at the source — and the fingerprint's job is to
          notice when that stops being true. Dropping it from the fingerprint
          would make a skipped column disappearing upstream look like nothing had
          happened.
        </p>
        <p>
          A column cannot be skipped while something else in the contract still
          needs it: a merge key, the watermark or partition column, a column a DQ
          rule checks, or one that is classified. That last one reads most
          innocently — dropping a PCI column looks like data minimisation — but
          the contract would go on declaring the column protected, so the
          evidence bundle would assert a control over a column that is not there.
          Remove the classification too, and mean it.
        </p>
      </details>

      <details className="disclosure">
        <summary>Why an alias cannot always be applied</summary>
        <p>
          A rename is performed by whatever writes the data. The extract flows
          have such a step, so an alias is applied there — the Parquet file and
          the manifest are renamed together, from one set of names, and the
          schema fingerprint keeps using the source names so adding an alias to a
          running pipeline is not reported as drift.
        </p>
        <p>
          The file-source flows (<span className="mono">ingest-only</span>,{" "}
          <span className="mono">transfer-ingest</span>) have no such step: the
          source files are added to the table as metadata without ever being
          opened, so their column names cannot change. A contract that sets an
          alias on those flows is rejected rather than quietly ignored, because
          an ignored rename produces a table whose columns disagree with the
          contract describing it.
        </p>
      </details>
    </div>
  );
}
