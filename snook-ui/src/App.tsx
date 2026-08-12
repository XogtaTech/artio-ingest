import { useEffect, useMemo, useState } from "react";
import { api, type ClassifyResult, type Proposal, type Region } from "./api";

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

const SAMPLE_CSV = `customer_id,first_name,card_number,sin,phone,email,branch_code,notes
100001,ANA,378282246310708,864825518,(604) 555-4979,ana.smith@example.com,OTT-03,branch visit
100002,FARID,4111111111114289,818399339,(403) 555-9874,f.ng@example.com,TOR-01,paperless billing
100003,MEI,5500005555553456,812345675,(416) 555-1122,mei.kim@example.com,VAN-02,card on file 4111111111114289`;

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
  const [csvText, setCsvText] = useState(SAMPLE_CSV);
  const [result, setResult] = useState<ClassifyResult | null>(null);
  const [decisions, setDecisions] = useState<Record<string, Decision>>({});
  const [contract, setContract] = useState<unknown>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    api.regions().then(setRegions).catch((e) => setError(String(e)));
  }, []);

  const toggle = (code: string) => {
    if (code === "GLOBAL") return; // always on; nothing to toggle
    setSelected((s) => (s.includes(code) ? s.filter((c) => c !== code) : [...s, code]));
    setResult(null);
    setContract(null);
  };

  async function runClassification() {
    setBusy(true);
    setError(null);
    setContract(null);
    try {
      const r = await api.classify(selected, csvText);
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

  async function buildContract() {
    setError(null);
    const columns = Object.entries(decisions)
      .filter(([, d]) => d.accepted)
      .map(([name, d]) => ({
        name,
        class: d.dataClass,
        mode: d.mode,
        tweak_scope: d.mode === "fpe" ? d.tweakScope : null,
        classified_by: result?.columns.find((c) => c.column === name)?.basis ?? null,
      }));
    try {
      setContract(await api.contract(columns, "vault-prod"));
    } catch (e) {
      setError(String(e));
    }
  }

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
        <h2>1 · Jurisdictions</h2>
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

      <section className="panel">
        <h2>2 · Sample</h2>
        <p className="hint">
          A bounded sample from a <strong>development</strong> source. Pointing this at
          production is a decision someone owns — see §5.2.
        </p>
        <textarea value={csvText} onChange={(e) => setCsvText(e.target.value)} spellCheck={false} />
        <div className="row">
          <button className="primary" onClick={runClassification} disabled={busy || !csvText.trim()}>
            {busy ? "Classifying…" : "Classify columns"}
          </button>
          {result && (
            <span className="muted">
              {result.rows_sampled} rows · {result.recognizers_registered} recognisers ·{" "}
              {result.regions_used.join(", ")}
            </span>
          )}
        </div>
      </section>

      {result && (
        <section className="panel">
          <h2>3 · Review — {acceptedCount} of {Object.keys(decisions).length} accepted</h2>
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
            <button className="primary" onClick={buildContract} disabled={acceptedCount === 0}>
              Build tokenization block
            </button>
            <span className="muted">Only accepted columns are included.</span>
          </div>
        </section>
      )}

      {contract != null && (
        <section className="panel">
          <h2>4 · Contract block</h2>
          <p className="hint">
            Paste into the job contract. <code>snook-run</code> validates it again on the
            way in — a <code>pci</code> column running as <code>fpe</code> is refused
            without an acknowledged downgrade, whatever this screen produced.
          </p>
          <pre>{JSON.stringify(contract, null, 2)}</pre>
        </section>
      )}
    </div>
  );
}
