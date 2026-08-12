import { useEffect, useState } from "react";
import { api, type Draft, type DiscoveredContract } from "./../api";

/** Existing pipelines: saved drafts, and contracts found on disk.
 *
 * Without this the tool could only author. A contract outlives the session that
 * wrote it — committed to git, hand-edited, produced by an older version — and a
 * generator you cannot read back into is used once and then abandoned for a text
 * editor. */
export function PipelinesPage({
  drafts,
  current,
  onOpen,
  onDelete,
  onImported,
  onRefresh,
}: {
  drafts: Draft[];
  current: string;
  onOpen: (d: Draft) => void;
  onDelete: (name: string) => void;
  onImported: (d: Draft, notes: string[]) => void;
  onRefresh: () => void;
}) {
  const [found, setFound] = useState<DiscoveredContract[]>([]);
  const [path, setPath] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notes, setNotes] = useState<string[]>([]);

  useEffect(() => {
    api.discoverContracts().then(setFound).catch(() => {});
  }, []);

  async function load(p: string) {
    setBusy(true);
    setError(null);
    setNotes([]);
    try {
      const r = await api.importContract(p);
      onImported(r.draft, r.notes);
      setNotes(r.notes);
      onRefresh();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="page-stack">
      <div className="intro-row">
        <div>
          <h2>Pipelines</h2>
          <p>Saved drafts, and contract files found on disk.</p>
        </div>
        <button className="secondary-button" onClick={onRefresh}>Refresh</button>
      </div>

      {error && <p className="form-error" style={{ marginTop: 0 }}>{error}</p>}
      {notes.map((n) => <p className="inline-notice" style={{ margin: 0 }} key={n}>{n}</p>)}

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">Drafts</span>
            <h3>{drafts.length} saved</h3>
          </div>
        </header>
        {drafts.length === 0 ? (
          <div className="empty"><span>⎘</span><p>No drafts yet.</p></div>
        ) : (
          <div className="table-scroll">
            <table>
              <thead>
                <tr>
                  <th>Name</th><th>Source</th><th>Flow</th><th>Target</th>
                  <th>Tokenized</th><th>Updated</th><th />
                </tr>
              </thead>
              <tbody>
                {drafts.map((d) => (
                  <tr key={d.name}>
                    <td>
                      <strong>{d.name}</strong>
                      {d.name === current && <small>open</small>}
                    </td>
                    <td className="mono">{d.connection ?? "—"}</td>
                    <td className="mono">{d.flow}</td>
                    <td className="mono">{d.dest_table ?? "—"}</td>
                    <td>
                      {d.tokenization_columns.length}
                      {d.tokenization_columns.length > 0 && !d.accepted_by && (
                        <small className="status-text warning">unaccepted</small>
                      )}
                    </td>
                    <td><small>{d.updated_at ?? "—"}</small></td>
                    <td>
                      <div className="table-actions">
                        <button className="link-button" onClick={() => onOpen(d)}
                                disabled={d.name === current}>
                          {d.name === current ? "Open" : "Open"}
                        </button>
                        <button className="link-button" style={{ color: "var(--error)" }}
                                onClick={() => onDelete(d.name)}>
                          Delete
                        </button>
                      </div>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">On disk</span>
            <h3>{found.length} contract file{found.length === 1 ? "" : "s"}</h3>
          </div>
        </header>
        <div className="panel-body">
          <div className="inline-actions">
            <input
              className="text"
              style={{ minWidth: 420 }}
              placeholder="or a path to a contract YAML"
              value={path}
              onChange={(e) => setPath(e.target.value)}
            />
            <button className="secondary-button" onClick={() => load(path)}
                    disabled={!path.trim() || busy}>
              {busy ? "Loading…" : "Load"}
            </button>
          </div>
        </div>
        {found.length > 0 && (
          <div className="table-scroll">
            <table>
              <thead>
                <tr><th>Name</th><th>Source</th><th>Flow</th><th>Target</th><th>Tokenized</th><th>Path</th><th /></tr>
              </thead>
              <tbody>
                {found.map((f) => (
                  <tr key={f.path}>
                    <td><strong>{f.name}</strong></td>
                    <td className="mono">{f.source_kind ?? "—"}</td>
                    <td className="mono">{f.flow ?? "—"}</td>
                    <td className="mono">{f.table ?? "—"}</td>
                    <td>{f.tokenized_columns}</td>
                    <td><small className="mono">{f.path}</small></td>
                    <td>
                      <button className="link-button" onClick={() => load(f.path)} disabled={busy}>
                        Load
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>
    </div>
  );
}
