import { useEffect, useState } from "react";
import { api, type AddedColumn, type ColumnMapping, type Field } from "./../api";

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
  added,
  onAddedChange,
  reloadKey,
  saved,
}: {
  draftName: string;
  fields: Field[];
  onRename: (sourceName: string, alias: string) => void;
  onSkip: (sourceName: string, skip: boolean) => void;
  added: AddedColumn[];
  onAddedChange: (next: AddedColumn[]) => void;
  reloadKey: number;
  /** Whether the server has this draft. A new pipeline has no mapping to
   *  fetch, and asking produced a 404 the user was shown. */
  saved: boolean;
}) {
  const [mapping, setMapping] = useState<ColumnMapping | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);

  useEffect(() => {
    // Nothing to ask about a pipeline the server has never been told about.
    if (!draftName || !saved) { setMapping(null); return; }
    // The mapping is per draft; dropping a response that arrives after the
    // draft has changed keeps a slow reply for the previous pipeline from
    // overwriting the current one.
    let live = true;
    setLoading(true);
    setError(null);
    api
      .mapping(draftName)
      .then((m) => { if (live) setMapping(m); })
      .catch((e) => {
        if (!live) return;
        // A pipeline that has not been saved has no draft on the server, so the
        // mapping 404s. That is the ordinary state of a new pipeline, not a
        // failure, and reporting it put "no draft 'untitled'" in red on the
        // Contract page the first time anyone used New pipeline. The source
        // side is known from the draft and shows regardless.
        if ((e as { status?: number })?.status === 404) {
          setMapping(null);
          return;
        }
        setError(e instanceof Error ? e.message : String(e));
      })
      .finally(() => { if (live) setLoading(false); });
    return () => { live = false; };
  }, [draftName, reloadKey, saved]);

  // Fall back to the draft's own fields so the table is never empty while the
  // mapping is in flight or the draft has not been saved yet.
  //
  // The source side is known from the draft and is shown straight away. The
  // destination side is not, and the fallback used to fill it with "unknown"
  // and "not classified" — which is not an absence of information, it is the
  // opposite of the information. For the five seconds this call can take
  // against an unreachable catalog, an open contract that tokenizes a card
  // number stated on screen that nothing was classified.
  //
  // The rows carry the server's view, but the alias and the write flag are
  // edited here and land in the draft, which the server has not been told about
  // yet. Controlling those inputs from the response alone made both of them
  // inert: a keystroke updated the draft, the row re-rendered from the mapping
  // that had not changed, and the box went back to what it said before. The
  // draft wins for the two fields the draft owns.
  const edited = new Map(fields.map((f) => [f.name, f]));

  const rows = (
    mapping?.columns ??
    fields.map((f) => ({
      skip: !!f.skip, generated: false, value: null,
      source_name: f.name, source_type: f.type, source_descriptor: f.type,
      nullable: f.nullable, target_type_source: null,
      alias: null, target_name: f.name, target_type: null, in_table: false,
      data_class: null, mode: null, tweak_scope: null, classified_by: null,
      effect: null,
    }))
  ).map((c) => {
    const f = c.generated ? undefined : edited.get(c.source_name ?? "");
    if (!f) return c;
    return {
      ...c,
      alias: f.target ?? null,
      skip: !!f.skip,
      // The destination name follows the alias as it is typed. Showing the old
      // one until a save would make the rename look like it had not taken.
      target_name: f.target || c.target_name,
    };
  });

  return (
    <div className="authoring-panel">
      <header>
        <div>
          <span className="eyebrow">Columns</span>
          <h3>Source to destination</h3>
          <p>
            {rows.length} column{rows.length === 1 ? "" : "s"}
            {mapping
              ? ` · ${mapping.classified} classified (${mapping.tokenized} protected)`
                + ` · ${mapping.renamed} renamed`
                + (mapping.skipped ? ` · ${mapping.skipped} skipped` : "")
                + (mapping.added ? ` · ${mapping.added} added` : "")
              : ""}
          </p>
        </div>
      </header>

      {error && <p className="form-error">{error}</p>}

      {mapping?.catalog_error && (
        // Not the same as "no table yet", and it used to be shown as if it
        // were: the destination column simply read "unknown" whether the table
        // was absent or the catalog was unreachable. One of those is a thing to
        // go and fix, and only this message says which.
        <p className="form-error" style={{ margin: "0 0 12px" }}>
          Destination types could not be read — {mapping.catalog_error}. What is
          shown below is the contract's own view, not the table's.
        </p>
      )}

      {rows.length > 0 && mapping && !mapping.catalog_error && !mapping.table_exists && (
        <p className="inline-notice" style={{ margin: "0 0 12px" }}>
          The destination table does not exist yet — nothing in this platform
          creates it. Types marked <em>planned</em> are the ones artio-extract
          recorded when it wrote the file, so they are what the table would need
          to accept; anything left <em>unknown</em> has never been written and is
          not guessed at here.
        </p>
      )}

      {rows.length === 0 ? (
        <p className="empty-inline" style={{ margin: 0 }}>
          No columns yet. Read the schema on the Source page and they appear
          here, with what is written and what is protected.
        </p>
      ) : (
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
              <tr
                key={c.generated ? `+${c.target_name}` : c.source_name}
                className={c.skip ? "is-skipped" : undefined}
              >
                <td>
                  {c.generated ? (
                    <small className="status-text">+</small>
                  ) : (
                    <input
                      type="checkbox"
                      checked={!c.skip}
                      title={c.skip ? "Not written to the destination" : "Written to the destination"}
                      onChange={(e) => onSkip(c.source_name!, !e.target.checked)}
                    />
                  )}
                </td>
                <td>
                  {c.generated ? (
                    <small className="status-text">no source column</small>
                  ) : (
                    <>
                      <strong>{c.source_name}</strong>
                      {c.nullable === false && <small>required</small>}
                    </>
                  )}
                </td>
                <td className="mono">
                  {c.generated ? (
                    <small className="status-text">value: {c.value}</small>
                  ) : (
                    <>
                      <small title={c.source_descriptor ?? undefined}>{c.source_type}</small>
                      {c.source_descriptor && c.source_descriptor !== c.source_type && (
                        <small className="status-text">{c.source_descriptor}</small>
                      )}
                    </>
                  )}
                </td>
                <td>
                  {c.generated ? (
                    <small className="status-text">—</small>
                  ) : (
                    <input
                      className="text"
                      style={{ minWidth: 130 }}
                      placeholder="—"
                      value={c.alias ?? ""}
                      disabled={c.skip}
                      onChange={(e) => onRename(c.source_name!, e.target.value.trim())}
                    />
                  )}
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
                  {loading && !mapping ? (
                    <small className="status-text">reading…</small>
                  ) : c.skip ? (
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
                  {loading && !mapping ? (
                    <small className="status-text">reading…</small>
                  ) : c.data_class ? (
                    <span className="pill" aria-pressed>{c.data_class}</span>
                  ) : (
                    <small className="status-text">—</small>
                  )}
                </td>
                <td>
                  {loading && !mapping ? (
                    <small className="status-text">reading…</small>
                  ) : c.mode === "none" ? (
                    // Distinct from passthrough on purpose: that means nobody
                    // classified the column, this means somebody did and chose
                    // not to protect it.
                    <>
                      <span className="status-text warning">in the clear</span>
                      {c.classified_by && <small>by {c.classified_by}</small>}
                    </>
                  ) : c.mode ? (
                    <>
                      <span className="mono">{c.mode}</span>
                      {c.tweak_scope && <small>tweak: {c.tweak_scope}</small>}
                      {c.classified_by && <small>by {c.classified_by}</small>}
                    </>
                  ) : (
                    <small className="status-text">not classified</small>
                  )}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      )}

      {mapping && mapping.unmatched_table_columns.length > 0 && (
        <p className="inline-notice" style={{ margin: "12px 0 0" }}>
          On the table but not written by this contract:{" "}
          {mapping.unmatched_table_columns.map((c) => c.name).join(", ")}. Either
          the pipeline stopped writing them, or a rename landed somewhere
          unintended.
        </p>
      )}

      <div className="repeat-list">
        <header>
          <div>
            <span className="eyebrow">Added columns</span>
            <p>
              Columns the pipeline supplies rather than reads. Constant for the
              whole run.
            </p>
          </div>
          <button
            className="secondary-button"
            onClick={() =>
              onAddedChange([...added, { name: "", type: "string", value: "" }])}
          >
            Add column
          </button>
        </header>
        {added.length === 0 ? (
          <p className="empty-inline">None.</p>
        ) : (
          added.map((a, i) => (
            <div className="repeat-row" key={i}>
              <label>
                Name
                <input
                  value={a.name}
                  placeholder="processed_ts"
                  onChange={(e) =>
                    onAddedChange(added.map((x, j) =>
                      j === i ? { ...x, name: e.target.value.trim() } : x))}
                />
              </label>
              <label>
                Type
                <select
                  value={a.type}
                  onChange={(e) =>
                    onAddedChange(added.map((x, j) =>
                      j === i ? { ...x, type: e.target.value } : x))}
                >
                  <option value="string">string</option>
                  <option value="long">long</option>
                  <option value="date">date</option>
                  <option value="timestamp">timestamp</option>
                </select>
              </label>
              <label style={{ gridColumn: "span 3" }}>
                Value
                <input
                  value={a.value}
                  placeholder="${run.started_at} or a literal"
                  onChange={(e) =>
                    onAddedChange(added.map((x, j) =>
                      j === i ? { ...x, value: e.target.value } : x))}
                />
              </label>
              <button
                className="link-button"
                style={{ color: "var(--error)" }}
                onClick={() => onAddedChange(added.filter((_, j) => j !== i))}
              >
                Remove
              </button>
            </div>
          ))
        )}
      </div>

      {mapping && mapping.unprotected > 0 && (
        <p className="inline-notice" style={{ margin: "12px 0 0" }}>
          {mapping.unprotected} classified column
          {mapping.unprotected === 1 ? " is" : "s are"} carried in the clear.
          That is a recorded decision rather than an omission — which is the
          point of recording it — but it is the list to hand over when somebody
          asks where personal data lives, or what a subject access request has
          to cover.
        </p>
      )}

      <details className="disclosure">
        <summary>Classified but not protected</summary>
        <p>
          Classification and protection are separate questions, and collapsing
          them loses the answer to the first. A person&rsquo;s name is personal
          data on any reading, and almost nobody tokenizes it — a warehouse full
          of encrypted names cannot be joined, searched or supported. Before
          this, such a column had to be left out of the tokenization block
          entirely, so the contract did not say it was PII at all, and an
          omission could not be told apart from an oversight.
        </p>
        <p>
          Presidio identified these columns all along; the proposals were being
          discarded because they carried no protection mode. They are now kept,
          proposed as <span className="mono">none</span>, and recorded when
          accepted. Silence still means protect — an omitted mode defaults by
          class — so declining protection is always something somebody chose.
          Unprotected <span className="mono">pci</span> is the exception: it
          needs a named acknowledgement, a date and an explicit statement that
          nothing is descoped, because that one is a compliance event rather
          than a preference.
        </p>
      </details>

      <details className="disclosure">
        <summary>Adding a column</summary>
        <p>
          A column the pipeline knows and the record does not carry: when the run
          started, which system it came from, the batch date the scheduler passed
          in. Values may be literals or references —{" "}
          <span className="mono">{"${run.started_at}"}</span>,{" "}
          <span className="mono">{"${run.date}"}</span>,{" "}
          <span className="mono">{"${run.business_date}"}</span> (the day the
          data is for, as the control file or the scheduler said it; the run's
          date otherwise),{" "}
          <span className="mono">{"${run.id}"}</span>,{" "}
          <span className="mono">{"${contract.name}"}</span> — resolved once per
          run, so an extract that takes four minutes does not stamp its rows with
          timestamps four minutes apart.
        </p>
        <p>
          A misspelled reference is an error, not literal text: a column
          containing <span className="mono">{"${run.startd_at}"}</span> for every
          row of every run is not noticed until somebody tries to use it. Added
          columns stay out of the schema fingerprint — they are not facts about
          the source — and in lineage they carry a derivation with no input,
          because “this did not come from the source” is worth stating rather
          than leaving as an empty result to interpret.
        </p>
      </details>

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
