import type { ClassifyResult, Proposal, Region } from "./../api";

export type Decision = {
  accepted: boolean;
  dataClass: string;
  mode: string;
  tweakScope: string;
};

function verdict(p: Proposal): { cls: string; text: string } {
  if (p.free_text && p.name_entities.length === 0) return { cls: "dlp", text: "DLP rule" };
  switch (p.agreement) {
    case "agree": return { cls: "agree", text: "agree" };
    case "disagree": return { cls: "disagree", text: "disagree" };
    case "names-only": return { cls: "names-only", text: "name only" };
    case "values-only": return { cls: "values-only", text: "values only" };
    default: return { cls: "none", text: "—" };
  }
}

export function ClassifyPage({
  regions, selectedRegions, onToggleRegion, connection, sourceLabel,
  result, decisions, onDecide, onRun, busy,
}: {
  regions: Region[];
  selectedRegions: string[];
  onToggleRegion: (code: string) => void;
  connection: string;
  /** What is actually being read. A file source has no connection, so
   *  naming one as the prerequisite told people to go and do something
   *  that no longer applies. */
  sourceLabel: string;
  result: ClassifyResult | null;
  decisions: Record<string, Decision>;
  onDecide: (column: string, patch: Partial<Decision>) => void;
  onRun: () => void;
  busy: boolean;
}) {
  const accepted = Object.values(decisions).filter((d) => d.accepted).length;
  const decidable = Object.keys(decisions).length;

  return (
    <div className="page-stack">
      <div className="intro-row">
        <div>
          <h2>Classify</h2>
          <p>
            Proposals only. Every column needs vetting by someone who knows what it
            holds — a classifier sees shapes, not meaning.
          </p>
        </div>
        <button className="primary-button" onClick={onRun} disabled={busy || !sourceLabel}>
          {busy ? "Classifying…" : "Run classification"}
        </button>
      </div>

      {!sourceLabel ? (
        <p className="inline-notice" style={{ margin: 0 }}>
          Choose what this pipeline reads on the Source page first.
        </p>
      ) : (
        <p className="inline-notice" style={{ margin: 0 }}>
          Reading <code>{sourceLabel}</code>.
        </p>
      )}

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">Jurisdictions</span>
            <h3>{selectedRegions.length + 1} selected</h3>
          </div>
          {result && (
            <span className="status-text muted">
              {result.rows_sampled} rows · {result.recognizers_registered} recognisers
            </span>
          )}
        </header>
        <div className="panel-body">
          <div className="pills">
            {regions.map((r) => {
              const locked = r.code === "GLOBAL";
              return (
                <button
                  key={r.code}
                  className="pill"
                  aria-pressed={locked || selectedRegions.includes(r.code)}
                  data-locked={locked}
                  onClick={() => onToggleRegion(r.code)}
                  title={r.actionable_entities.join(", ") || "nothing this platform acts on"}
                >
                  {r.name}
                  <small>{r.actionable_entities.length}</small>
                </button>
              );
            })}
          </div>

          <details className="disclosure">
            <summary>Why this matters more than it looks</summary>
            <div className="disclosure-body">
              <p>
                Presidio ships US-only, so leaving this alone means no <code>CA_SIN</code> —
                and a missing recogniser is invisible, because a column that returns
                nothing looks exactly like a column with nothing in it.
              </p>
              <p>
                Selecting everything is not safer. <code>AU_TFN</code> matches Canadian
                SINs, both being nine-digit checksummed identifiers; measured at 10% of
                rows on the test bed. Pick the jurisdictions the data actually spans.
              </p>
            </div>
          </details>
        </div>
      </div>

      {result && (
        <div className="panel">
          <header>
            <div>
              <span className="eyebrow">Review</span>
              <h3>{accepted} of {decidable} accepted</h3>
            </div>
            <span className="status-text muted">nothing is pre-accepted</span>
          </header>
          <div className="table-scroll">
            <table>
              <thead>
                <tr>
                  <th>Column</th><th>By values</th><th>By name</th>
                  <th>Verdict</th><th>Class / protection</th><th>Accept</th>
                </tr>
              </thead>
              <tbody>
                {result.columns.map((p) => {
                  const v = verdict(p);
                  const d = decisions[p.column];
                  return (
                    <tr key={p.column}>
                      <td className="mono"><strong>{p.column}</strong></td>
                      <td>
                        {p.entity ? (
                          <>
                            <span className="mono">{p.entity}</span>
                            <small>{p.mean_score.toFixed(2)} · {(p.hit_rate * 100).toFixed(0)}%</small>
                          </>
                        ) : <span className="status-text muted">—</span>}
                      </td>
                      <td className="mono">
                        {p.name_entities.length ? p.name_entities.join(", ")
                          : <span className="status-text muted">—</span>}
                      </td>
                      <td>
                        <span className={`verdict ${v.cls}`}>{v.text}</span>
                        {p.note && <small>{p.note}</small>}
                      </td>
                      <td>
                        {d ? (
                          <div className="inline-actions">
                            <select
                              value={d.dataClass}
                              onChange={(e) => onDecide(p.column, { dataClass: e.target.value })}
                            >
                              <option value="pci">pci</option>
                              <option value="pii">pii</option>
                            </select>
                            <select
                              value={d.mode}
                              onChange={(e) => onDecide(p.column, { mode: e.target.value })}
                              title="What is done to the value. Classification is
                                     recorded either way."
                            >
                              <option value="vault-token">vault-token</option>
                              <option value="fpe">fpe</option>
                              <option value="none">none — in the clear</option>
                            </select>
                            {d.mode === "fpe" && (
                              <select
                                value={d.tweakScope}
                                onChange={(e) => onDecide(p.column, { tweakScope: e.target.value })}
                              >
                                <option value="column">column</option>
                                <option value="dataset">dataset</option>
                                <option value="shared">shared</option>
                              </select>
                            )}
                          </div>
                        ) : <span className="status-text muted">—</span>}
                      </td>
                      <td>
                        {d ? (
                          <input
                            type="checkbox"
                            checked={d.accepted}
                            onChange={(e) => onDecide(p.column, { accepted: e.target.checked })}
                            aria-label={`accept ${p.column}`}
                          />
                        ) : <span className="status-text muted">—</span>}
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        </div>
      )}
    </div>
  );
}
