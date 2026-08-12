import { useEffect, useMemo, useState } from "react";
import { api, emptyDraft, type ClassifyResult, type Connection, type ContractResult, type Discovery, type Draft, type Proposal, type Region } from "./api";
import { Sources } from "./Sources";
import { ContractPanel } from "./Contract";
import { DQPanel } from "./DQ";

/** What the reviewer decided about one column. Starts unset — deliberately.
 *
 * Nothing is pre-accepted. §4.3: the evidence pack's claim is that a person
 * declared these columns, and a screen that arrives with everything ticked
 * collects a click rather than a declaration. */
type Decision = {
  accepted: boolean;
  dataClass: string;
  mode: string;
  tweakScope: string;
};

function badgeFor(p: Proposal): { cls: string; text: string } {
  if (p.free_text && p.name_entities.length === 0) return { cls: "dlp", text: "DLP, not tokenization" };
  switch (p.agreement) {
    case "agree": return { cls: "agree", text: "agree" };
    case "disagree": return { cls: "disagree", text: "disagree — review" };
    case "names-only": return { cls: "names-only", text: "name only" };
    case "values-only": return { cls: "values-only", text: "values only" };
    default: return { cls: "none", text: "—" };
  }
}

export default function App() {
  const [regions, setRegions] = useState<Region[]>([]);
  const [selected, setSelected] = useState<string[]>(["CA"]);
  const [connections, setConnections] = useState<Connection[]>([]);
  const [connection, setConnection] = useState("");
  const [discovery, setDiscovery] = useState<Discovery | null>(null);
  const [result, setResult] = useState<ClassifyResult | null>(null);
  const [decisions, setDecisions] = useState<Record<string, Decision>>({});
  const [draft, setDraft] = useState<Draft>(emptyDraft("new-contract"));
  const [rendered, setRendered] = useState<ContractResult | null>(null);
  const [saving, setSaving] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const patchDraft = (patch: Partial<Draft>) => setDraft((d) => ({ ...d, ...patch }));

  async function saveDraft(extra: Partial<Draft> = {}) {
    setSaving(true);
    setError(null);
    try {
      const next = { ...draft, ...extra, connection, fields: discovery?.fields ?? draft.fields };
      const saved = await api.saveDraft(next);
      setDraft(saved);
      return saved;
    } catch (e) {
      setError(String(e instanceof Error ? e.message : e));
      return null;
    } finally {
      setSaving(false);
    }
  }

  async function renderContract() {
    const accepted = Object.entries(decisions)
      .filter(([, d]) => d.accepted)
      .map(([name, d]) => ({
        name, class: d.dataClass, mode: d.mode,
        ...(d.mode === "fpe" ? { tweak_scope: d.tweakScope } : {}),
        classified_by: result?.columns.find((c) => c.column === name)?.basis ?? undefined,
      }));
    const saved = await saveDraft({ tokenization_columns: accepted });
    if (!saved) return;
    try {
      setRendered(await api.renderContract(saved.name));
    } catch (e) {
      setError(String(e instanceof Error ? e.message : e));
    }
  }

  const loadConnections = () =>
    api.connections().then(setConnections).catch((e) => setError(String(e)));

  useEffect(() => {
    api.regions().then(setRegions).catch((e) => setError(String(e)));
    loadConnections();
  }, []);

  async function readSchema() {
    if (!connection) return;
    setBusy(true);
    setError(null);
    try {
      const d = await api.discover(connection);
      setDiscovery(d);
      patchDraft({ fields: d.fields });
      setResult(null);
      setRendered(null);
    } catch (e) {
      setError(String(e instanceof Error ? e.message : e));
      setDiscovery(null);
    } finally {
      setBusy(false);
    }
  }

  const toggle = (code: string) => {
    if (code === "GLOBAL") return; // always on; nothing to toggle
    setSelected((s) => (s.includes(code) ? s.filter((c) => c !== code) : [...s, code]));
    setResult(null);
    setRendered(null);
  };

  async function runClassification() {
    setBusy(true);
    setError(null);
    setRendered(null);
    try {
      const r = await api.classify(selected, connection);
      setResult(r);
      const next: Record<string, Decision> = {};
      for (const p of r.columns) {
        if (!p.class || !p.mode) continue;
        next[p.column] = {
          accepted: false, // never pre-accepted
          dataClass: p.class,
          mode: p.mode,
          tweakScope: p.mode === "fpe" ? "column" : "",
        };
      }
      setDecisions(next);
    } catch (e) {
      setError(String(e));
    } finally {
      setBusy(false);
    }
  }

  const acceptedCount = useMemo(
    () => Object.values(decisions).filter((d) => d.accepted).length,
    [decisions],
  );

  const update = (col: string, patch: Partial<Decision>) =>
    setDecisions((d) => ({ ...d, [col]: { ...d[col], ...patch } }));

  return (
    <div className="wrap">
      <header>
        <h1>Snook — contract authoring</h1>
        <p>Classify columns, review every proposal, emit the tokenization block.</p>
      </header>

      <div className="notice">
        <strong>Classification is a helper, not the classification.</strong>
        <p>
          Everything below is a <em>proposal</em>. Each column must be vetted by a
          subject-matter or business expert who knows what it actually holds and what
          depends on it downstream. A classifier sees shapes, not meaning — it cannot know
          that <code>ACCT_REF</code> holds cards for one line of business and loyalty IDs
          for another. An unreviewed proposal set produces a contract that looks
          authoritative and is merely plausible, which is worse than an empty one because
          nobody goes back to check it.
        </p>
      </div>

      {error && <div className="err">{error}</div>}

      <section className="panel">
        <h2>1 · Contract</h2>
        <p className="hint">
          Name it, and the draft — including every accepted classification decision —
          is saved to disk. Authoring is not one sitting: a schema is read on Monday, a
          column is queried with the business on Wednesday, the destination is agreed on
          Friday.
        </p>
        <div className="row" style={{ marginTop: 0 }}>
          <input
            className="text"
            placeholder="contract name, e.g. customers-daily"
            value={draft.name}
            onChange={(e) => patchDraft({ name: e.target.value })}
          />
          {draft.updated_at && <span className="muted">saved {draft.updated_at}</span>}
        </div>
      </section>

      <section className="panel">
        <h2>2 · Jurisdictions</h2>
        <p className="hint">
          The highest-impact choice here, and it has no safe default. Presidio ships
          US-only, so leaving this alone means no <code>CA_SIN</code> — and a missing
          recogniser is invisible, since a column returning nothing looks like a column
          with nothing in it. Selecting everything is not safer: <code>AU_TFN</code>
          {" "}matches Canadian SINs, both being nine-digit checksummed identifiers. Pick
          the jurisdictions the data actually spans.
        </p>
        <div className="chips">
          {regions.map((r) => {
            const locked = r.code === "GLOBAL";
            return (
              <button
                key={r.code}
                className="chip"
                aria-pressed={locked || selected.includes(r.code)}
                data-locked={locked}
                onClick={() => toggle(r.code)}
                title={r.actionable_entities.join(", ") || "nothing this platform acts on"}
              >
                {r.name}
                <small>{r.actionable_entities.length}</small>
              </button>
            );
          })}
        </div>
      </section>

      <Sources
        connections={connections}
        selected={connection}
        onSelect={(n) => { setConnection(n); setDiscovery(null); setResult(null); setRendered(null); }}
        onCreated={loadConnections}
        discovery={discovery}
        onDiscover={readSchema}
        busy={busy}
      />

      <section className="panel">
        <h2>4 · Classify</h2>
        <p className="hint">
          Samples the selected connection and runs both bases over it.
        </p>
        <div className="row" style={{ marginTop: 0 }}>
          <button className="primary" onClick={runClassification} disabled={busy || !connection}>
            {busy ? "Classifying…" : "Classify columns"}
          </button>
          {result && (
            <span className="muted">
              {result.rows_sampled} rows via <code>{result.decoder}</code> ·{" "}
              {result.recognizers_registered} recognisers · {result.regions_used.join(", ")}
            </span>
          )}
        </div>
        {result?.warnings.map((w) => <p className="warnline" key={w}>{w}</p>)}
      </section>

      {result && (
        <section className="panel">
          <h2>5 · Review — {acceptedCount} of {Object.keys(decisions).length} accepted</h2>
          <p className="hint">
            Nothing is pre-accepted. Disagreements between the two bases are the signal
            worth your attention, not noise to average away.
          </p>
          <table>
            <thead>
              <tr>
                <th>Column</th>
                <th>By values</th>
                <th>By name</th>
                <th>Verdict</th>
                <th>Class / mode</th>
                <th>Accept</th>
              </tr>
            </thead>
            <tbody>
              {result.columns.map((p) => {
                const b = badgeFor(p);
                const d = decisions[p.column];
                return (
                  <tr key={p.column}>
                    <td><code>{p.column}</code></td>
                    <td>
                      {p.entity ? (
                        <>
                          <code>{p.entity}</code>
                          <div className="note">
                            {(p.mean_score).toFixed(2)} · {(p.hit_rate * 100).toFixed(0)}% of rows
                          </div>
                        </>
                      ) : <span className="muted">—</span>}
                    </td>
                    <td>
                      {p.name_entities.length ? (
                        <code>{p.name_entities.join(", ")}</code>
                      ) : <span className="muted">—</span>}
                    </td>
                    <td>
                      <span className={`badge ${b.cls}`}>{b.text}</span>
                      {p.note && <div className="note">{p.note}</div>}
                    </td>
                    <td>
                      {d ? (
                        <>
                          <select value={d.dataClass} onChange={(e) => update(p.column, { dataClass: e.target.value })}>
                            <option value="pci">pci</option>
                            <option value="pii">pii</option>
                          </select>{" "}
                          <select value={d.mode} onChange={(e) => update(p.column, { mode: e.target.value })}>
                            <option value="vault-token">vault-token</option>
                            <option value="fpe">fpe</option>
                          </select>
                          {d.mode === "fpe" && (
                            <div style={{ marginTop: 6 }}>
                              <select value={d.tweakScope} onChange={(e) => update(p.column, { tweakScope: e.target.value })}>
                                <option value="column">tweak: column</option>
                                <option value="dataset">tweak: dataset</option>
                                <option value="shared">tweak: shared</option>
                              </select>
                            </div>
                          )}
                        </>
                      ) : <span className="muted">—</span>}
                    </td>
                    <td>
                      {d ? (
                        <input
                          type="checkbox"
                          checked={d.accepted}
                          onChange={(e) => update(p.column, { accepted: e.target.checked })}
                          aria-label={`accept ${p.column}`}
                        />
                      ) : <span className="muted">—</span>}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
          <div className="row">
            <span className="muted">
              Accepted columns become the contract's tokenization block below.
            </span>
          </div>
        </section>
      )}

      <DQPanel
        rules={draft.dq_rules as never[]}
        fields={discovery?.fields ?? draft.fields}
        proposals={result?.columns ?? []}
        onChange={(rules) => patchDraft({ dq_rules: rules as never[] })}
      />

      <ContractPanel
        draft={draft}
        fields={discovery?.fields ?? draft.fields}
        onChange={patchDraft}
        onSave={() => saveDraft()}
        onRender={renderContract}
        rendered={rendered}
        saving={saving}
      />
    </div>
  );
}
