import { useState } from "react";
import { api, type Connection, type Discovery } from "./api";

/** Registering a source, and reading its schema back.
 *
 * A sample is fetched from the source, never pasted. The distinction is not
 * convenience: pasted text is somebody's idea of the data, and it arrives
 * already decoded by whatever produced it. A copybook read as text yields values
 * that are wrong but plausible, so the classifier would return confident
 * nonsense instead of an error. Sampling through the source — and through
 * snook-decode for mainframe files — means the classifier sees what the pipeline
 * will see. */
const KINDS = ["postgres", "sqlite", "csv", "jsonl", "copybook", "mysql"] as const;

export function Sources({
  connections,
  selected,
  onSelect,
  onCreated,
  discovery,
  onDiscover,
  busy,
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
  const [draft, setDraft] = useState<Partial<Connection>>({
    kind: "postgres",
    environment: "dev",
  });
  const [error, setError] = useState<string | null>(null);

  const field = (k: keyof Connection, placeholder: string) => (
    <input
      className="text"
      placeholder={placeholder}
      value={(draft[k] as string) ?? ""}
      onChange={(e) => setDraft({ ...draft, [k]: e.target.value })}
    />
  );

  async function save() {
    setError(null);
    try {
      await api.createConnection(draft);
      setAdding(false);
      setDraft({ kind: "postgres", environment: "dev" });
      onCreated();
    } catch (e) {
      setError(String(e instanceof Error ? e.message : e));
    }
  }

  const relational = ["postgres", "mysql", "sqlite"].includes(draft.kind ?? "");
  const fileish = ["csv", "jsonl", "copybook"].includes(draft.kind ?? "");

  return (
    <section className="panel">
      <h2>3 · Source</h2>
      <p className="hint">
        The sample is <strong>fetched from the source and decoded the way the pipeline
        will decode it</strong> — relational sources through their own driver with the
        row cap applied in the database, mainframe files through{" "}
        <code>snook-decode</code>. Reading a copybook as text would produce values that
        are wrong but plausible, and the classifier would confidently classify nonsense.
      </p>

      {error && <div className="err">{error}</div>}

      <div className="row">
        <select value={selected} onChange={(e) => onSelect(e.target.value)}>
          <option value="">Select a connection…</option>
          {connections.map((c) => (
            <option key={c.name} value={c.name}>
              {c.name} — {c.kind}
              {c.environment !== "dev" ? ` (${c.environment})` : ""}
              {c.credential === "env-missing" ? "  ⚠ env var not set" : ""}
              {c.credential === "missing" ? "  ⚠ credential needed" : ""}
            </option>
          ))}
        </select>
        <button className="ghost" onClick={() => setAdding((a) => !a)}>
          {adding ? "Cancel" : "Add connection"}
        </button>
        <button className="ghost" onClick={onDiscover} disabled={!selected || busy}>
          {busy ? "Reading…" : "Read schema"}
        </button>
      </div>

      {adding && (
        <div className="subpanel">
          <div className="row">
            {field("name", "name, e.g. crm-dev")}
            <select
              value={draft.kind}
              onChange={(e) => setDraft({ ...draft, kind: e.target.value })}
            >
              {KINDS.map((k) => (
                <option key={k} value={k}>{k}</option>
              ))}
            </select>
            <select
              value={draft.environment}
              onChange={(e) => setDraft({ ...draft, environment: e.target.value })}
            >
              <option value="dev">dev</option>
              <option value="prod">prod</option>
            </select>
          </div>
          <div className="row">
            {relational && field("dsn_env", "env var holding the DSN, e.g. SNOOK_DSN_CRM")}
            {relational && field("dsn", "or a literal DSN (this session only)")}
            {relational && field("table", "table (or leave blank and use a query)")}
            {fileish && field("path", "path to the data file")}
            {draft.kind === "copybook" && field("copybook", "path to the copybook")}
          </div>
          {relational && (
            <p className="warnline">
              Prefer <code>dsn_env</code>. Credentials are never written to disk — the
              store keeps the variable <em>name</em>, mirroring <code>dsn_ref</code> in
              the job contract. A literal DSN is held in memory for this process only,
              so the connection survives a restart but its credential does not.
            </p>
          )}
          {draft.environment === "prod" && (
            <p className="warnline">
              Production source. §5.2: development with mocked data is the preferred
              posture — a team pointing classification at production is assuming that
              risk itself. The choice is recorded on the connection.
            </p>
          )}
          <div className="row">
            <button className="primary" onClick={save} disabled={!draft.name || !draft.kind}>
              Save connection
            </button>
          </div>
        </div>
      )}

      {discovery && (
        <div className="subpanel">
          <div className="row" style={{ marginTop: 0 }}>
            <span className="muted">
              {discovery.row_count} rows · {discovery.columns.length} columns · decoded by{" "}
              <code>{discovery.decoder}</code>
            </span>
          </div>
          <div className="chips" style={{ marginTop: 8 }}>
            {discovery.columns.map((c) => (
              <span key={c} className="chip" data-locked="true">{c}</span>
            ))}
          </div>
          {discovery.warnings.map((w) => (
            <p className="warnline" key={w}>{w}</p>
          ))}
        </div>
      )}
    </section>
  );
}
