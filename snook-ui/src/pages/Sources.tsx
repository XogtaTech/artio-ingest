import { useState } from "react";
import { api, type Connection, type Discovery } from "./../api";

const KINDS = ["postgres", "sqlite", "csv", "jsonl", "copybook", "mysql"] as const;

export function SourcesPage({
  connections, selected, onSelect, onCreated, discovery, onDiscover, busy,
}: {
  connections: Connection[];
  selected: string;
  onSelect: (name: string) => void;
  onCreated: () => void;
  discovery: Discovery | null;
  onDiscover: () => void;
  busy: boolean;
}) {
  const [adding, setAdding] = useState(false);
  const [draft, setDraft] = useState<Partial<Connection>>({ kind: "postgres", environment: "dev" });
  const [error, setError] = useState<string | null>(null);

  const relational = ["postgres", "mysql", "sqlite"].includes(draft.kind ?? "");
  const fileish = ["csv", "jsonl", "copybook"].includes(draft.kind ?? "");

  const field = (k: keyof Connection, label: string, placeholder = "") => (
    <label>
      {label}
      <input
        placeholder={placeholder}
        value={(draft[k] as string) ?? ""}
        onChange={(e) => setDraft({ ...draft, [k]: e.target.value })}
      />
    </label>
  );

  async function save() {
    setError(null);
    try {
      await api.createConnection(draft);
      setAdding(false);
      setDraft({ kind: "postgres", environment: "dev" });
      onCreated();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    }
  }

  return (
    <div className="page-stack">
      <div className="intro-row">
        <div>
          <h2>Sources</h2>
          <p>Samples are read from the source and decoded the way the pipeline will decode them.</p>
        </div>
        <div className="button-group">
          <button className="secondary-button" onClick={() => setAdding((a) => !a)}>
            {adding ? "Cancel" : "New connection"}
          </button>
          <button className="primary-button" onClick={onDiscover} disabled={!selected || busy}>
            {busy ? "Reading…" : "Read schema"}
          </button>
        </div>
      </div>

      {adding && (
        <div className="authoring-panel">
          <header>
            <div>
              <span className="eyebrow">Connection</span>
              <h3>Where the data comes from</h3>
            </div>
          </header>
          {error && <p className="form-error">{error}</p>}
          <div className="form-grid">
            {field("name", "Name", "crm-dev")}
            <label>
              Kind
              <select
                value={draft.kind}
                onChange={(e) => setDraft({ ...draft, kind: e.target.value })}
              >
                {KINDS.map((k) => <option key={k} value={k}>{k}</option>)}
              </select>
            </label>
            <label>
              Environment
              <select
                value={draft.environment}
                onChange={(e) => setDraft({ ...draft, environment: e.target.value })}
              >
                <option value="dev">dev</option>
                <option value="prod">prod</option>
              </select>
            </label>
            {relational && field("dsn_env", "DSN env var", "SNOOK_DSN_CRM")}
            {relational && field("table", "Table", "customers")}
            {relational && field("dsn", "Literal DSN", "this session only")}
            {fileish && field("path", "Path", "/data/customers.csv")}
            {draft.kind === "copybook" && field("copybook", "Copybook", "/data/customers.cpy")}
          </div>

          {draft.environment === "prod" && (
            <p className="inline-notice" style={{ margin: "14px 0 0" }}>
              Production source. Development with mocked data is the preferred posture;
              choosing otherwise is recorded on the connection.
            </p>
          )}

          <details className="disclosure">
            <summary>Why the DSN is not stored</summary>
            <div className="disclosure-body">
              <p>
                Credentials are never written to disk. The store keeps the environment
                variable <em>name</em>, mirroring <code>dsn_ref</code> in the job contract —
                a plaintext password in a home directory survives backups and is readable
                by anything running as that user.
              </p>
              <p>
                A literal DSN is held in memory for this process only. The connection
                survives a restart; its credential does not, and it says so.
              </p>
            </div>
          </details>

          <footer>
            <button className="primary-button" onClick={save} disabled={!draft.name}>
              Save connection
            </button>
          </footer>
        </div>
      )}

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">Registered</span>
            <h3>{connections.length} connection{connections.length === 1 ? "" : "s"}</h3>
          </div>
        </header>
        {connections.length === 0 ? (
          <div className="empty"><span>⛁</span><p>No connections yet.</p></div>
        ) : (
          <div className="table-scroll">
            <table>
              <thead>
                <tr><th>Name</th><th>Kind</th><th>Target</th><th>Env</th><th>Credential</th><th /></tr>
              </thead>
              <tbody>
                {connections.map((c) => (
                  <tr key={c.name}>
                    <td><strong>{c.name}</strong></td>
                    <td className="mono">{c.kind}</td>
                    <td className="mono">{c.table ?? c.path ?? "—"}</td>
                    <td>
                      <span className={`status-text ${c.environment === "prod" ? "warning" : "muted"}`}>
                        {c.environment}
                      </span>
                    </td>
                    <td>
                      <span className={`verdict ${credClass(c.credential)}`}>
                        {c.credential ?? "—"}
                      </span>
                    </td>
                    <td>
                      <button
                        className="link-button"
                        onClick={() => onSelect(c.name)}
                        disabled={selected === c.name}
                      >
                        {selected === c.name ? "Selected" : "Select"}
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>

      {discovery && (
        <div className="panel">
          <header>
            <div>
              <span className="eyebrow">Schema</span>
              <h3>{discovery.columns.length} columns</h3>
            </div>
            <span className="status-text muted">
              {discovery.row_count} rows · {discovery.decoder}
            </span>
          </header>
          <div className="table-scroll">
            <table>
              <thead><tr><th>Column</th><th>Type</th><th>Nullable</th></tr></thead>
              <tbody>
                {discovery.fields.map((f) => (
                  <tr key={f.name}>
                    <td className="mono">{f.name}</td>
                    <td className="mono">{f.type}</td>
                    <td>{f.nullable ? "" : <span className="status-text muted">NOT NULL</span>}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          {discovery.warnings.map((w) => (
            <p className="inline-notice" style={{ margin: 0, padding: "12px 18px" }} key={w}>{w}</p>
          ))}
        </div>
      )}
    </div>
  );
}

const credClass = (c?: string) =>
  c === "resolved" ? "agree"
    : c === "env-missing" || c === "missing" ? "disagree"
    : c === "runtime" ? "names-only" : "none";
